import Foundation
import UniformTypeIdentifiers

/// Dateien, die von aussen kommen: "Oeffnen in" / Teilen an die App und Ziehen und Ablegen.
extension AppModel {
    /// Uebernimmt eine Datei aus einer anderen App in den Ordner "Eingang".
    func receive(url: URL) {
        guard url.isFileURL else { return }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let inbox = LocationAccess.documents.appendingPathComponent("Eingang", isDirectory: true)
        let path = url.resolvingSymlinksInPath().path
        let docs = LocationAccess.documents.resolvingSymlinksInPath().path
        // Nur Apples Uebergabeordner wird geleert, nie ein Ordner „Inbox“ in iCloud oder einer anderen App
        let handedOver = path.hasPrefix(docs + "/Inbox/")
        if path.hasPrefix(docs + "/"), !handedOver {
            // liegt schon in unserem Ordner
            left.setLocation(.iPad, components: [])
            _ = left.reveal(url)
            activate(.left)
            return
        }
        do {
            try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
            let dst = FileOps.uniqueURL(inbox.appendingPathComponent(url.lastPathComponent))
            try FileOps.coordinatedRead(url) { u in try FileManager.default.copyItem(at: u, to: dst) }
            if handedOver { try? FileManager.default.removeItem(at: url) }
            active.setLocation(.iPad, components: ["Eingang"])
            active.reload(select: dst.lastPathComponent)
            active.requestScroll()
            flash("„\(dst.lastPathComponent)“ liegt jetzt in iPad:\\Eingang")
        } catch {
            showError(error, title: "Datei übernehmen")
        }
    }

    /// Beginn eines Ziehvorgangs aus einem Fenster.
    func beginDrag(_ item: FileItem, in panel: PanelModel) -> NSItemProvider {
        activate(panel.side)
        guard !item.isParent else {
            dragSources = []
            dragNames = []
            return NSItemProvider()
        }
        if !panel.marked.contains(item.url) { panel.marked = [] }
        panel.cursor = item.url
        let sources = panel.selection.map { $0.url }
        dragSources = sources
        dragNames = Set([item.name] + sources.map { $0.lastPathComponent })
        dragSide = panel.side
        dragTime = Date()
        if item.isDirectory {
            let p = NSItemProvider()
            p.suggestedName = item.name
            p.registerObject(item.url as NSURL, visibility: .all)
            return p
        }
        let provider = NSItemProvider(contentsOf: item.url) ?? NSItemProvider(object: item.url as NSURL)
        provider.suggestedName = item.name
        return provider
    }

    /// Ablegen in einem Fenster.
    func handleDrop(_ providers: [NSItemProvider], on panel: PanelModel) -> Bool {
        guard busy == nil else { return false }
        // Eigener Ziehvorgang? Ein abgebrochener alter darf eine Datei aus einer anderen App nicht kapern.
        let names = dragNames
        let foreign = providers.contains { p in p.suggestedName.map { !names.contains($0) } ?? false }
        let internalDrag = !dragSources.isEmpty && Date().timeIntervalSince(dragTime) < 120 && !foreign
        let sources = dragSources
        dragSources = []
        dragNames = []
        if internalDrag {
            let from = dragSide
            guard from != panel.side else { return false }
            activate(from)
            prepareTransfer(.copy, sources: sources, targetSide: panel.side)
            return true
        }
        guard let dir = panel.dir else { return false }
        activate(panel.side)
        var count = 0
        for provider in providers {
            let type = provider.registeredTypeIdentifiers.first(where: { UTType($0)?.conforms(to: .item) == true }) ?? UTType.item.identifier
            let name = provider.suggestedName
            count += 1
            provider.loadFileRepresentation(forTypeIdentifier: type) { url, error in
                guard let url else {
                    Task { @MainActor in AppModel.shared.flash("Ablegen fehlgeschlagen") }
                    return
                }
                // Der Name kommt aus einer anderen App und darf nicht in andere Ordner zeigen
                var fileName = name.flatMap { FileOps.validName($0.replacingOccurrences(of: "/", with: "-")) } ?? url.lastPathComponent
                if (fileName as NSString).pathExtension.isEmpty, !url.pathExtension.isEmpty {
                    fileName += "." + url.pathExtension
                }
                let dst = FileOps.uniqueURL(dir.appendingPathComponent(fileName))
                let ok = (try? FileManager.default.copyItem(at: url, to: dst)) != nil
                Task { @MainActor in
                    panel.reload(select: ok ? dst.lastPathComponent : nil)
                    AppModel.shared.flash(ok ? "„\(dst.lastPathComponent)“ abgelegt" : "„\(dst.lastPathComponent)“ konnte nicht abgelegt werden")
                }
            }
        }
        return count > 0
    }
}
