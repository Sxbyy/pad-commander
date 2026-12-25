import XCTest
@testable import PadCommander

/// Dateioperationen duerfen nie etwas verlieren: Ueberschreiben, Abbruch, Fehler mittendrin.
final class FileOpsTests: XCTestCase {
    private let fm = FileManager.default
    private var root: URL!
    private var a: URL!
    private var b: URL!

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("pc-test-" + UUID().uuidString)
        a = root.appendingPathComponent("a")
        b = root.appendingPathComponent("b")
        try fm.createDirectory(at: a, withIntermediateDirectories: true)
        try fm.createDirectory(at: b, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try fm.removeItem(at: root)
    }

    private func put(_ url: URL, _ text: String) throws {
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func read(_ url: URL) -> String? {
        (try? Data(contentsOf: url)).map { String(decoding: $0, as: UTF8.self) }
    }

    private func names(_ dir: URL) throws -> [String] {
        try fm.contentsOfDirectory(atPath: dir.path).sorted()
    }

    private func job(_ op: TransferJob.Op, _ sources: [URL], to dir: URL, as name: String? = nil, _ policy: ConflictPolicy = .overwrite) -> TransferJob {
        TransferJob(op: op, sources: sources, targetDir: dir, renameTo: name, policy: policy)
    }

    private func assertFails(_ job: TransferJob, line: UInt = #line) async {
        do {
            try await job.run()
            XCTFail("hätte scheitern müssen", line: line)
        } catch {}
    }

    func testUeberschreiben() async throws {
        for op in [TransferJob.Op.copy, .move] {
            try put(a.appendingPathComponent("x.txt"), "neu")
            try put(b.appendingPathComponent("x.txt"), "alt")
            try await job(op, [a.appendingPathComponent("x.txt")], to: b).run()
            XCTAssertEqual(read(b.appendingPathComponent("x.txt")), "neu")
            XCTAssertEqual(try names(b), ["x.txt"])
            XCTAssertEqual(try names(a), op == .copy ? ["x.txt"] : [])
        }
    }

    func testAbbruchLaesstAltesStehen() async throws {
        let src = a.appendingPathComponent("gross.bin")
        try Data(count: 12 << 20).write(to: src)
        try put(b.appendingPathComponent("gross.bin"), "alt")
        let j = job(.copy, [src], to: b)
        j.report = { p in if p.fraction != nil { j.cancel() } }
        await assertFails(j)
        XCTAssertEqual(read(b.appendingPathComponent("gross.bin")), "alt")
        XCTAssertEqual(try names(b), ["gross.bin"])
        XCTAssertTrue(FileOps.exists(src))
    }

    func testAbbruchNachDerNachfrage() async throws {
        try put(a.appendingPathComponent("x.txt"), "neu")
        try put(b.appendingPathComponent("x.txt"), "alt")
        let j = job(.move, [a.appendingPathComponent("x.txt")], to: b, .ask)
        j.ask = { _, _ in j.cancel(); return .overwrite }
        await assertFails(j)
        XCTAssertEqual(read(a.appendingPathComponent("x.txt")), "neu")
        XCTAssertEqual(read(b.appendingPathComponent("x.txt")), "alt")
    }

    func testNichtLesbareQuelle() async throws {
        let src = a.appendingPathComponent("x.txt")
        try put(src, "neu")
        try put(b.appendingPathComponent("x.txt"), "alt")
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: src.path)
        await assertFails(job(.copy, [src], to: b))
        XCTAssertEqual(read(b.appendingPathComponent("x.txt")), "alt")
        XCTAssertEqual(try names(b), ["x.txt"])
    }

    /// a/x/x nach a: Das Ziel „x“ ist der Ordner, in dem die Quelle liegt.
    func testDateiErsetztKeinenOrdner() async throws {
        let src = a.appendingPathComponent("x/x")
        try put(src, "inhalt")
        await assertFails(job(.move, [src], to: a))
        XCTAssertEqual(read(src), "inhalt")
    }

    func testOrdnerErsetztDatei() async throws {
        try put(a.appendingPathComponent("x/innen.txt"), "neu")
        try put(b.appendingPathComponent("x"), "alt")
        try await job(.copy, [a.appendingPathComponent("x")], to: b).run()
        XCTAssertEqual(read(b.appendingPathComponent("x/innen.txt")), "neu")
        XCTAssertEqual(try names(b), ["x"])
    }

    func testZusammenfuehrenMitUeberspringen() async throws {
        try put(a.appendingPathComponent("o/1.txt"), "neu")
        try put(a.appendingPathComponent("o/2.txt"), "neu")
        try put(b.appendingPathComponent("o/1.txt"), "alt")
        let j = job(.move, [a.appendingPathComponent("o")], to: b, .skip)
        try await j.run()
        XCTAssertEqual(j.skippedCount, 1)
        XCTAssertEqual(read(b.appendingPathComponent("o/1.txt")), "alt")
        XCTAssertEqual(read(b.appendingPathComponent("o/2.txt")), "neu")
        XCTAssertEqual(try names(a.appendingPathComponent("o")), ["1.txt"])
    }

    func testNichtInSichSelbst() async throws {
        try put(a.appendingPathComponent("o/1.txt"), "x")
        await assertFails(job(.copy, [a.appendingPathComponent("o")], to: a.appendingPathComponent("o/unter")))
        XCTAssertEqual(try names(a.appendingPathComponent("o")), ["1.txt"])
    }

    func testKopieImSelbenOrdner() async throws {
        try put(a.appendingPathComponent("x.txt"), "x")
        try await job(.copy, [a.appendingPathComponent("x.txt")], to: a).run()
        XCTAssertEqual(try names(a), ["x (2).txt", "x.txt"])
    }

    /// Nicht geladene iCloud-Datei: Laesst sie sich nicht laden, bleibt die Quelle samt Platzhalter stehen.
    func testICloudPlatzhalterBleibt() async throws {
        try put(a.appendingPathComponent("o/.foto.jpg.icloud"), "platzhalter")
        XCTAssertTrue(FileOps.exists(a.appendingPathComponent("o/foto.jpg")))
        await assertFails(job(.move, [a.appendingPathComponent("o")], to: b))
        XCTAssertEqual(try names(a.appendingPathComponent("o")), [".foto.jpg.icloud"])
    }

    /// "....icloud" und "...icloud" duerfen nie als ".." oder "." gelesen werden.
    func testPunktnamenTreffenNieDenOrdner() async throws {
        let o = a.appendingPathComponent("o")
        for raw in ["....icloud", "...icloud"] {
            try put(a.appendingPathComponent("eltern.txt"), "eltern")
            try put(o.appendingPathComponent("nachbar.txt"), "nachbar")
            try put(o.appendingPathComponent(raw), "punkte")
            let both = [raw, "nachbar.txt"].sorted()
            func listed() throws -> [URL] {
                try Lister.list(o, showHidden: true).filter { $0.name != "nachbar.txt" }.map { $0.url }
            }
            func assertUntouched(_ inside: [String], line: UInt = #line) throws {
                XCTAssertEqual(try names(o), inside, raw, line: line)
                XCTAssertEqual(try names(a), ["eltern.txt", "o"], raw, line: line)
                XCTAssertEqual(read(o.appendingPathComponent("nachbar.txt")), "nachbar", raw, line: line)
                XCTAssertEqual(read(a.appendingPathComponent("eltern.txt")), "eltern", raw, line: line)
            }
            XCTAssertEqual(try listed().map { $0.lastPathComponent }, [raw])

            // Kopieren: einzeln und als Ordner
            try await job(.copy, try listed(), to: b).run()
            try await job(.copy, [o], to: b).run()
            XCTAssertEqual(try names(b), [raw, "o"].sorted())
            XCTAssertEqual(try names(b.appendingPathComponent("o")), both)
            try assertUntouched(both)

            // ZIP hin und zurueck
            let zip = b.appendingPathComponent("o.zip")
            try ZipJob(sources: [o], output: zip).run()
            try UnzipJob(archive: zip, target: b.appendingPathComponent("aus")).run()
            XCTAssertEqual(try names(b.appendingPathComponent("aus")), ["o"])
            XCTAssertEqual(try names(b.appendingPathComponent("aus/o")), both)
            try assertUntouched(both)

            // Loeschen
            try DeleteJob(urls: try listed()).run()
            try assertUntouched(["nachbar.txt"])

            // Verschieben: einzeln, dann durch Zusammenfuehren mit einem vorhandenen Ordner
            try put(o.appendingPathComponent(raw), "punkte")
            try await job(.move, try listed(), to: b).run()
            XCTAssertEqual(read(b.appendingPathComponent(raw)), "punkte")
            try assertUntouched(["nachbar.txt"])
            try put(o.appendingPathComponent(raw), "punkte")
            try await job(.move, [o], to: b).run()
            XCTAssertEqual(try names(b.appendingPathComponent("o")), both)
            XCTAssertEqual(try names(a), ["eltern.txt"])

            for u in try names(b) { try fm.removeItem(at: b.appendingPathComponent(u)) }
        }
    }

    /// Eine echte Datei neben einem gleichnamigen Platzhalter darf nicht mit ihm verwechselt werden.
    func testPlatzhalterNebenEchterDatei() throws {
        try put(a.appendingPathComponent("x.txt"), "echt")
        try put(a.appendingPathComponent(".x.txt.icloud"), "platzhalter")
        XCTAssertEqual(try FileOps.children(a).map { $0.lastPathComponent }.sorted(), [".x.txt.icloud", "x.txt"])
    }

    func testUngueltigeNamen() {
        for n in ["", ".", "..", " .. ", "a/b", "../a", "../\u{301}x", "a:\u{301}b", "..\0x"] { XCTAssertNil(FileOps.validName(n), n) }
    }

    /// "/" + U+0301 ist fuer Swift ein eigenes Zeichen, fuer das Dateisystem aber ein Trenner.
    func testTrennerMitKombinationszeichen() throws {
        XCTAssertEqual(FileOps.pathParts("../\u{301}x"), ["..", "\u{301}x"])
        XCTAssertFalse(FileOps.isInside(a.appendingPathComponent("../\u{301}x"), a))
        XCTAssertTrue(FileOps.isInside(a.appendingPathComponent("o/x"), a))

        // Uebernehmen aus einer anderen App
        let file = b.appendingPathComponent("quelle.txt")
        for s in ["../\u{301}x", "../x", "..", ".", "", "/\u{301}", "..\0"] {
            let dst = try XCTUnwrap(FileOps.importTarget(s, file: file, in: a), s)
            XCTAssertEqual(FileOps.pathParts(dst.path).dropLast(), FileOps.pathParts(a.path)[...], s)
            try put(dst, "neu")
        }
        XCTAssertEqual(try names(root), ["a", "b"])
        XCTAssertEqual(try names(a).count, 7)
        XCTAssertEqual(FileOps.importTarget("Foto.jpg", file: file, in: b)?.lastPathComponent, "Foto.jpg")
    }

    func testZipMitAusbruch() throws {
        // gleich lange Namen, damit sie sich im fertigen Archiv austauschen lassen
        for evil in ["../\u{301}x", "../abc", "..\\abc", "/../ab"] {
            try put(a.appendingPathComponent("QQQQQQ"), "boese")
            let zip = b.appendingPathComponent("o.zip")
            try ZipJob(sources: [a.appendingPathComponent("QQQQQQ")], output: zip).run()
            var data = try Data(contentsOf: zip)
            let old = Data("QQQQQQ".utf8), new = Data(evil.utf8)
            XCTAssertEqual(new.count, old.count, evil)
            while let r = data.range(of: old) { data.replaceSubrange(r, with: new) }
            try data.write(to: zip)
            try UnzipJob(archive: zip, target: b.appendingPathComponent("aus")).run()
            XCTAssertEqual(try names(b), ["aus", "o.zip"], evil)
            XCTAssertEqual(try names(b.appendingPathComponent("aus")), [], evil)
        }
    }

    func testZipHinUndZurueck() throws {
        try put(a.appendingPathComponent("o/1.txt"), String(repeating: "Zeile\n", count: 5000))
        try put(a.appendingPathComponent("o/unter/ä.txt"), "Umlaut")
        let zip = b.appendingPathComponent("o.zip")
        try ZipJob(sources: [a.appendingPathComponent("o")], output: zip).run()
        try UnzipJob(archive: zip, target: b.appendingPathComponent("aus")).run()
        XCTAssertEqual(read(b.appendingPathComponent("aus/o/1.txt")), read(a.appendingPathComponent("o/1.txt")))
        XCTAssertEqual(read(b.appendingPathComponent("aus/o/unter/ä.txt")), "Umlaut")
    }

    func testBeschaedigtesZip() throws {
        try put(a.appendingPathComponent("1.txt"), "abcdefgh")
        let zip = b.appendingPathComponent("o.zip")
        try ZipJob(sources: [a.appendingPathComponent("1.txt")], output: zip).run()
        var data = try Data(contentsOf: zip)
        data[14] ^= 0xFF
        // Pruefsumme im Inhaltsverzeichnis verfaelschen
        let central = try XCTUnwrap(data.range(of: Data([0x50, 0x4B, 0x01, 0x02])))
        data[central.lowerBound + 16] ^= 0xFF
        try data.write(to: zip)
        XCTAssertThrowsError(try UnzipJob(archive: zip, target: b.appendingPathComponent("aus")).run())
        XCTAssertEqual(try names(b.appendingPathComponent("aus")), [])
    }
}
