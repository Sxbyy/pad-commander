import Foundation

struct OpError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
    init(_ m: String) { message = m }
}

enum ConflictChoice {
    case overwrite, overwriteAll, skip, skipAll, rename, cancel
}

enum ConflictPolicy: String, CaseIterable, Identifiable {
    case ask, overwrite, skip, rename
    var id: String { rawValue }
    var title: String {
        switch self {
        case .ask: return "Nachfragen"
        case .overwrite: return "Überschreiben"
        case .skip: return "Überspringen"
        case .rename: return "Umbenennen"
        }
    }
}

/// Fortschritt, der an die Oberflaeche gemeldet wird.
struct Progress {
    var title: String
    var detail: String
    var fraction: Double?
}

enum FileOps {
    static func isDir(_ url: URL) -> Bool {
        var d: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &d) && d.boolValue
    }

    /// Auch wahr, wenn die Datei nur in iCloud liegt und hier erst ein Platzhalter steht.
    static func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: onDisk(url).path)
    }

    /// iCloud legt fuer nicht geladene Dateien ".Name.icloud" an. Gibt "Name" zurueck, sonst nil.
    /// "....icloud" ergaebe ".." und damit den uebergeordneten Ordner: solche Dateien behalten ihren rohen Namen,
    /// ebenso, wenn es "Name" daneben wirklich gibt.
    static func cloudName(_ raw: String, in dir: URL) -> String? {
        guard raw.hasPrefix("."), raw.hasSuffix(".icloud"), raw.count > 8 else { return nil }
        let name = String(raw.dropFirst().dropLast(7))
        guard isComponent(name) else { return nil }
        return FileManager.default.fileExists(atPath: dir.appendingPathComponent(name).path) ? nil : name
    }

    /// Der Eintrag, der wirklich im Ordner steht: die Datei selbst oder ihr iCloud-Platzhalter.
    static func onDisk(_ url: URL) -> URL {
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) { return url }
        let placeholder = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).icloud")
        return fm.fileExists(atPath: placeholder.path) ? placeholder : url
    }

    /// Ordnerinhalt mit den echten Namen (Platzhalter erscheinen als die Datei, fuer die sie stehen).
    static func children(_ dir: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(atPath: dir.path).map { dir.appendingPathComponent(cloudName($0, in: dir) ?? $0) }
    }

    static func hasPlaceholder(_ url: URL) -> Bool {
        guard isDir(url) else { return onDisk(url) != url }
        guard let en = FileManager.default.enumerator(atPath: url.path) else { return false }
        while let p = en.nextObject() as? String {
            let u = url.appendingPathComponent(p)
            if cloudName(u.lastPathComponent, in: u.deletingLastPathComponent()) != nil { return true }
        }
        return false
    }

    static func modified(_ url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    /// Derselbe Eintrag, auch wenn der Pfad anders geschrieben ist (Gross/Klein auf USB-Sticks, Verknuepfungen).
    static func same(_ a: URL, _ b: URL) -> Bool {
        if a.standardizedFileURL.path == b.standardizedFileURL.path { return true }
        func ident(_ u: URL) -> (any NSCopying & NSSecureCoding & NSObjectProtocol)? {
            (try? URL(fileURLWithPath: u.path).resourceValues(forKeys: [.fileResourceIdentifierKey]))?.fileResourceIdentifier
        }
        guard let x = ident(a), let y = ident(b) else { return false }
        return x.isEqual(y)
    }

    /// Ist das Ziel die Quelle selbst? Name und Ordner zaehlen mit, weil leere Dateien auf FAT-Sticks alle dieselbe Kennung haben.
    static func isItself(_ src: URL, _ dst: URL) -> Bool {
        src.lastPathComponent.lowercased() == dst.lastPathComponent.lowercased()
            && same(src.deletingLastPathComponent(), dst.deletingLastPathComponent()) && same(src, dst)
    }

    /// Verschieben durch Umbenennen: nur auf demselben Datentraeger, und iCloud-Platzhalter nie aus iCloud heraus
    /// (sonst waere die Datei in iCloud geloescht und hier nur der leere Platzhalter uebrig).
    static func canRename(_ src: URL, into dir: URL) -> Bool {
        func volume(_ u: URL) -> (any NSCopying & NSSecureCoding & NSObjectProtocol)? {
            (try? URL(fileURLWithPath: u.path).resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier
        }
        guard let a = volume(src.deletingLastPathComponent()), let b = volume(dir), a.isEqual(b) else { return false }
        return !hasPlaceholder(src) || FileManager.default.isUbiquitousItem(at: dir)
    }

    /// Versteckter Name im selben Ordner fuer noch unfertige Dateien.
    static func tempSibling(_ url: URL) -> URL {
        url.deletingLastPathComponent().appendingPathComponent(".pc-teil-" + UUID().uuidString.prefix(8))
    }

    /// Setzt einen fertigen Eintrag an seinen Platz. Der alte am Ziel wird erst geloescht, wenn der neue dort liegt.
    static func swapIn(_ new: URL, to dst: URL) throws {
        let fm = FileManager.default
        try coordinatedWrite(dst) { u in
            let old = onDisk(u)
            guard fm.fileExists(atPath: old.path) else { try fm.moveItem(at: new, to: u); return }
            let backup = tempSibling(u)
            try fm.moveItem(at: old, to: backup)
            do { try fm.moveItem(at: new, to: u) } catch {
                try? fm.moveItem(at: backup, to: old)
                throw error
            }
            try? fm.removeItem(at: backup)
        }
    }

    /// Groesse einer Datei oder eines ganzen Ordners.
    static func size(of url: URL, cancelled: () -> Bool = { false }) -> Int64 {
        let fm = FileManager.default
        if !isDir(url) {
            return Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        var total: Int64 = 0
        guard let en = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey, .isDirectoryKey], options: []) else { return 0 }
        for case let u as URL in en {
            if cancelled() { break }
            if let v = try? u.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey]), v.isDirectory != true {
                total += Int64(v.fileSize ?? 0)
            }
        }
        return total
    }

    /// "Name (2).ext", falls "Name.ext" schon existiert.
    static func uniqueURL(_ url: URL) -> URL {
        guard exists(url) else { return url }
        let dir = url.deletingLastPathComponent()
        let name = url.lastPathComponent
        let ext = (name as NSString).pathExtension
        let base = ext.isEmpty ? name : (name as NSString).deletingPathExtension
        var n = 2
        while true {
            let candidate = ext.isEmpty ? "\(base) (\(n))" : "\(base) (\(n)).\(ext)"
            let u = dir.appendingPathComponent(candidate)
            if !exists(u) { return u }
            n += 1
        }
    }

    /// Zerlegt an jedem "/" so, wie es das Dateisystem tut. Swift-Zeichen reichen dafuer nicht:
    /// "/" plus Kombinationszeichen (U+0301) ist dort ein einziges Zeichen ungleich "/".
    static func pathParts(_ path: String) -> [String] {
        path.unicodeScalars.split(separator: "/").map { String($0) }
    }

    /// Genau ein Eintrag in einem Ordner: kein Trenner, kein NUL, nicht "." oder "..".
    static func isComponent(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.unicodeScalars.contains { $0 == "/" || $0.value == 0 }
    }

    /// Liegt der Pfad wirklich unterhalb des Ordners?
    static func isInside(_ url: URL, _ dir: URL) -> Bool {
        let base = pathParts(dir.path), parts = pathParts(url.path)
        return parts.count > base.count && Array(parts.prefix(base.count)) == base && !parts.dropFirst(base.count).contains("..")
    }

    /// Freier Platz fuer eine Datei von aussen. Der vorgeschlagene Name kommt aus einer anderen App.
    static func importTarget(_ suggested: String?, file: URL, in dir: URL) -> URL? {
        var clean = String.UnicodeScalarView()
        for c in (suggested ?? file.lastPathComponent).unicodeScalars { clean.append(c == "/" || c.value == 0 ? "-" : c) }
        var name = String(clean)
        if !isComponent(name) { name = "Datei" }
        if (name as NSString).pathExtension.isEmpty, isComponent(file.pathExtension) { name += "." + file.pathExtension }
        let dst = uniqueURL(dir.appendingPathComponent(name))
        return isInside(dst, dir) ? dst : nil
    }

    static func validName(_ name: String) -> String? {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return isComponent(n) && !n.unicodeScalars.contains(":") ? n : nil
    }

    /// Lesen mit Dateikoordination (laedt iCloud-Dateien bei Bedarf herunter).
    static func coordinatedRead<T>(_ url: URL, _ body: (URL) throws -> T) throws -> T {
        var coordError: NSError?
        var result: Result<T, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [.withoutChanges], error: &coordError) { u in
            result = Result { try body(u) }
        }
        if let e = coordError { throw e }
        guard let r = result else { throw OpError("Zugriff auf „\(url.lastPathComponent)“ nicht möglich.") }
        return try r.get()
    }

    static func coordinatedWrite<T>(_ url: URL, options: NSFileCoordinator.WritingOptions = [.forReplacing], _ body: (URL) throws -> T) throws -> T {
        var coordError: NSError?
        var result: Result<T, Error>?
        NSFileCoordinator().coordinate(writingItemAt: url, options: options, error: &coordError) { u in
            result = Result { try body(u) }
        }
        if let e = coordError { throw e }
        guard let r = result else { throw OpError("Schreiben von „\(url.lastPathComponent)“ nicht möglich.") }
        return try r.get()
    }
}

/// Kopieren / Verschieben im Hintergrund.
final class TransferJob: @unchecked Sendable {
    enum Op { case copy, move }

    let op: Op
    let sources: [URL]
    let targetDir: URL
    /// Neuer Name, nur bei genau einer Quelle ("Kopieren als").
    let renameTo: String?
    var policy: ConflictPolicy
    private(set) var cancelled = false
    private let fm = FileManager()
    private var totalBytes: Int64 = 0
    private var doneBytes: Int64 = 0
    private var lastReport = Date.distantPast
    private(set) var finishedCount = 0
    private(set) var skippedCount = 0

    var report: (Progress) -> Void = { _ in }
    var ask: (_ new: URL, _ old: URL) async -> ConflictChoice = { _, _ in .cancel }

    init(op: Op, sources: [URL], targetDir: URL, renameTo: String?, policy: ConflictPolicy) {
        self.op = op
        self.sources = sources
        self.targetDir = targetDir
        self.renameTo = renameTo
        self.policy = policy
    }

    func cancel() { cancelled = true }

    private var title: String { op == .copy ? "Kopieren" : "Verschieben" }

    private func checkCancel() throws {
        if cancelled { throw CancellationError() }
    }

    func run() async throws {
        let target = targetDir.standardizedFileURL
        for s in sources where FileOps.isDir(s) {
            var dir = target
            while dir.path != "/" {
                if FileOps.same(dir, s) {
                    throw OpError("„\(s.lastPathComponent)“ kann nicht in sich selbst \(op == .copy ? "kopiert" : "verschoben") werden.")
                }
                dir.deleteLastPathComponent()
            }
        }
        if !FileOps.exists(targetDir) {
            try fm.createDirectory(at: targetDir, withIntermediateDirectories: true)
        }
        report(Progress(title: title, detail: "Größe wird berechnet …", fraction: nil))
        totalBytes = max(1, sources.reduce(Int64(0)) { $0 + FileOps.size(of: $1, cancelled: { self.cancelled }) })
        for s in sources {
            try checkCancel()
            let name = (sources.count == 1 ? renameTo : nil) ?? s.lastPathComponent
            var dst = targetDir.appendingPathComponent(name)
            if op == .move && dst.standardizedFileURL.path == s.standardizedFileURL.path { continue }
            if op == .copy && FileOps.isItself(s, dst) { dst = FileOps.uniqueURL(dst) }
            try await transfer(s, to: dst)
            finishedCount += 1
        }
        report(Progress(title: title, detail: "Fertig", fraction: 1))
    }

    private func resolveConflict(_ src: URL, _ dst: URL) async throws -> ConflictPolicy {
        switch policy {
        case .overwrite, .skip, .rename:
            return policy
        case .ask:
            let choice = await ask(src, dst)
            switch choice {
            case .overwrite: return .overwrite
            case .overwriteAll: policy = .overwrite; return .overwrite
            case .skip: return .skip
            case .skipAll: policy = .skip; return .skip
            case .rename: return .rename
            case .cancel: cancelled = true; throw CancellationError()
            }
        }
    }

    private func transfer(_ src: URL, to dstIn: URL) async throws {
        try checkCancel()
        var dst = dstIn
        let srcIsDir = FileOps.isDir(src)
        var replace = false
        if FileOps.exists(dst) {
            if op == .move && FileOps.isItself(src, dst) {
                // nur Gross-/Kleinschreibung geaendert
                try FileOps.coordinatedWrite(src, options: [.forMoving]) { u in try fm.moveItem(at: u, to: dst) }
                return
            }
            if srcIsDir && FileOps.isDir(dst) {
                // Ordner zusammenfuehren
                for child in try FileOps.children(src) {
                    try await transfer(child, to: dst.appendingPathComponent(child.lastPathComponent))
                }
                if op == .move, (try? fm.contentsOfDirectory(atPath: src.path))?.isEmpty == true {
                    try? fm.removeItem(at: src)
                }
                return
            }
            switch try await resolveConflict(src, dst) {
            case .skip:
                skippedCount += 1
                doneBytes += FileOps.size(of: src)
                return
            case .rename:
                dst = FileOps.uniqueURL(dst)
            case .overwrite, .ask:
                if FileOps.isDir(dst) {
                    throw OpError("„\(dst.lastPathComponent)“ ist im Ziel ein Ordner und wird nicht durch eine Datei ersetzt.")
                }
                replace = true
            }
            try checkCancel()
        }
        if op == .move && FileOps.canRename(src, into: dst.deletingLastPathComponent()) {
            let bytes = FileOps.size(of: src)
            let moved: Bool = (try? FileOps.coordinatedWrite(src, options: [.forMoving]) { u in
                if replace { try FileOps.swapIn(u, to: dst) } else { try fm.moveItem(at: u, to: dst) }
                return true
            }) ?? false
            if moved {
                doneBytes += bytes
                tick(src.lastPathComponent, force: true)
                return
            }
        }
        try FileOps.coordinatedRead(src) { readURL in
            if replace && srcIsDir {
                // Ordner ersetzt eine Datei: erst vollstaendig daneben aufbauen
                let tmp = FileOps.tempSibling(dst)
                defer { try? fm.removeItem(at: tmp) }
                try copyTree(readURL, to: tmp)
                try FileOps.swapIn(tmp, to: dst)
            } else {
                try copyTree(readURL, to: dst, replace: replace)
            }
        }
        if op == .move {
            try FileOps.coordinatedWrite(src, options: [.forDeleting]) { u in try fm.removeItem(at: FileOps.onDisk(u)) }
        }
    }

    private func copyTree(_ src: URL, to dst: URL, replace: Bool = false) throws {
        try checkCancel()
        if FileOps.isDir(src) {
            try fm.createDirectory(at: dst, withIntermediateDirectories: true)
            for child in try FileOps.children(src) {
                try copyTree(child, to: dst.appendingPathComponent(child.lastPathComponent))
            }
        } else if FileOps.onDisk(src) != src {
            // nur in iCloud: der koordinierte Zugriff laedt die Datei erst herunter
            try FileOps.coordinatedRead(src) { u in try copyFile(u, to: dst, replace: replace) }
        } else {
            try copyFile(src, to: dst, replace: replace)
        }
    }

    /// Schreibt unter einem versteckten Namen; erst die vollstaendige Kopie bekommt den richtigen Namen.
    private func copyFile(_ src: URL, to dst: URL, replace: Bool) throws {
        let input = try FileHandle(forReadingFrom: src)
        defer { try? input.close() }
        let attrs = try? fm.attributesOfItem(atPath: src.resolvingSymlinksInPath().path)
        let tmp = FileOps.tempSibling(dst)
        defer { try? fm.removeItem(at: tmp) }
        guard fm.createFile(atPath: tmp.path, contents: nil) else {
            throw OpError("„\(dst.lastPathComponent)“ kann im Ziel nicht angelegt werden.")
        }
        let output = try FileHandle(forWritingTo: tmp)
        defer { try? output.close() }
        var written: Int64 = 0
        let chunk = 4 * 1024 * 1024
        while true {
            try checkCancel()
            let data = try autoreleasepool { try input.read(upToCount: chunk) } ?? Data()
            if data.isEmpty { break }
            try output.write(contentsOf: data)
            written += Int64(data.count)
            doneBytes += Int64(data.count)
            tick(src.lastPathComponent)
        }
        // vor dem Loeschen der Quelle wirklich auf den Datentraeger schreiben (nicht jedes Netzlaufwerk kann das)
        if op == .move { try? output.synchronize() }
        try output.close()
        if let size = (attrs?[.size] as? NSNumber)?.int64Value, written < size {
            throw OpError("„\(src.lastPathComponent)“ konnte nicht vollständig gelesen werden.")
        }
        if let dates = attrs?.filter({ $0.key == .modificationDate || $0.key == .creationDate }) {
            try? fm.setAttributes(dates, ofItemAtPath: tmp.path)
        }
        if replace { try FileOps.swapIn(tmp, to: dst) } else { try fm.moveItem(at: tmp, to: dst) }
    }

    private func tick(_ name: String, force: Bool = false) {
        let now = Date()
        guard force || now.timeIntervalSince(lastReport) > 0.12 else { return }
        lastReport = now
        let f = min(1, Double(doneBytes) / Double(max(totalBytes, 1)))
        report(Progress(title: title, detail: "\(name)  –  \(Format.human(doneBytes)) von \(Format.human(totalBytes))", fraction: f))
    }
}

/// Loeschen im Hintergrund.
final class DeleteJob: @unchecked Sendable {
    let urls: [URL]
    private(set) var cancelled = false
    var report: (Progress) -> Void = { _ in }

    init(urls: [URL]) { self.urls = urls }
    func cancel() { cancelled = true }

    func run() throws {
        let fm = FileManager()
        for (i, u) in urls.enumerated() {
            if cancelled { throw CancellationError() }
            report(Progress(title: "Löschen", detail: u.lastPathComponent, fraction: Double(i) / Double(max(urls.count, 1))))
            try FileOps.coordinatedWrite(u, options: [.forDeleting]) { url in try fm.removeItem(at: FileOps.onDisk(url)) }
        }
    }
}
