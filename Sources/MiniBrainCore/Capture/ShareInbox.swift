import Foundation
import UniformTypeIdentifiers

/// Hand-off folder between the iOS Share extension and the app. The
/// extension only copies what was shared into `<inbox>/<entry>/`; the app
/// imports each entry through `CaptureService`, the same path as its own
/// saves, then removes it. The extension never opens the database.
public struct ShareInbox: Sendable {
    public let directory: URL

    public init(directory: URL) { self.directory = directory }

    /// App Group shared by the iOS app and its Share extension.
    public static let appGroup = "group.app.minibrain.ios"
    /// Posted (Darwin notification) by the extension after writing, so a
    /// running app imports at once.
    public static let didShareNotification = "app.minibrain.ios.shared"

    /// The inbox in the App Group container (nil when the group is missing).
    public static func shared() -> ShareInbox? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup)
            .map { ShareInbox(directory: $0.appendingPathComponent("Inbox", isDirectory: true)) }
    }

    /// One shared thing. Exactly one of `url` / `text` / `file` drives it;
    /// `title` is the page title or text that came with a link.
    struct Entry: Codable, Equatable {
        var url: String?
        var text: String?
        var title: String?
        /// File name inside the entry folder.
        var file: String?
    }

    static let entryFile = "entry.json"

    // MARK: - Writing (extension)

    public func add(url: URL, title: String? = nil) throws {
        try write(Entry(url: url.absoluteString, title: title?.nilIfBlank))
    }

    public func add(text: String) throws {
        guard let text = text.nilIfBlank else { return }
        try write(Entry(text: text))
    }

    /// Copies (not moves) `source`; `name` is the file name to keep.
    public func add(fileAt source: URL, name: String) throws {
        let safe = Self.safeFileName(name)
        try write(Entry(file: safe)) { folder in
            try FileManager.default.copyItem(at: source, to: folder.appendingPathComponent(safe))
        }
    }

    /// Builds the entry in a hidden folder, then renames it into place, so
    /// the app never imports a half-written one.
    private func write(_ entry: Entry, extra: (URL) throws -> Void = { _ in }) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let id = "\(Int(Date().timeIntervalSince1970 * 1000))-\(UUID().uuidString)"
        let temp = directory.appendingPathComponent(".tmp-\(id)", isDirectory: true)
        try fm.createDirectory(at: temp, withIntermediateDirectories: true)
        do {
            try extra(temp)
            try JSONEncoder().encode(entry).write(to: temp.appendingPathComponent(Self.entryFile))
            try fm.moveItem(at: temp, to: directory.appendingPathComponent(id, isDirectory: true))
        } catch {
            try? fm.removeItem(at: temp)
            throw error
        }
    }

    // MARK: - Importing (app)

    /// Finished entries, oldest first.
    public func pending() -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter { !$0.hasPrefix(".") }.sorted().map { directory.appendingPathComponent($0, isDirectory: true) }
    }

    public struct DrainResult: Sendable, Equatable {
        public var saved: [String] = []
        public var failed = 0
    }

    /// Saves every pending entry. Entries that can't be saved move to
    /// `<inbox>/.failed/` (kept, never retried in a loop).
    @discardableResult
    public func drain(into capture: CaptureService) -> DrainResult {
        var result = DrainResult()
        for folder in pending() {
            do {
                let item = try capture.capture(try payload(for: folder))
                result.saved.append(item.id)
                try? FileManager.default.removeItem(at: folder)
                Log.shared.info("share import item=\(item.id) type=\(item.type.rawValue) title=\(item.title)", "capture")
            } catch {
                result.failed += 1
                let failed = directory.appendingPathComponent(".failed", isDirectory: true)
                try? FileManager.default.createDirectory(at: failed, withIntermediateDirectories: true)
                try? FileManager.default.moveItem(at: folder, to: failed.appendingPathComponent(folder.lastPathComponent))
                Log.shared.error("share import failed \(folder.lastPathComponent): \(error)", "capture")
            }
        }
        return result
    }

    func payload(for folder: URL) throws -> CapturePayload {
        let entry = try JSONDecoder().decode(Entry.self, from: Data(contentsOf: folder.appendingPathComponent(Self.entryFile)))
        if let name = entry.file {
            // Same rules as a file dropped on the Mac: image, PDF, Markdown,
            // text or any other file (Files kind).
            return try FilePayloadReader.payload(forFile: folder.appendingPathComponent(name), originalPath: false)
        }
        if let link = entry.url, let url = URL(string: link) {
            return CapturePayload(url: url, plainText: entry.title)
        }
        if let text = entry.text { return .plainText(text) }
        throw MiniBrainError.emptyPayload
    }

    static func safeFileName(_ name: String) -> String {
        let cleaned = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty || cleaned.hasPrefix(".") ? "shared\(cleaned)" : cleaned
    }
}

/// Reads what another app shared (NSItemProviders) into the inbox.
///
/// - A web link becomes one link entry; text shared with it (Safari's
///   page title or selection) becomes its title.
/// - Images, PDFs, movies, documents and typed text files (Markdown, CSV,
///   HTML, code) are copied as files, keeping their names.
/// - Plain text without a link is saved as text (a bare URL in it becomes
///   a link when imported).
public enum SharedItemLoader {
    /// Returns how many entries were written.
    @discardableResult
    /// Runs on the caller's actor (providers aren't Sendable).
    nonisolated(nonsending) public static func collect(_ providers: [NSItemProvider], into inbox: ShareInbox) async -> Int {
        var link: URL?
        var texts: [String] = []
        var written = 0
        for provider in providers {
            if let url = await webURL(provider) {
                if link == nil { link = url } else { if (try? inbox.add(url: url)) != nil { written += 1 } }
            } else if let type = fileType(provider) {
                if await copyFile(provider, type: type, into: inbox) { written += 1 }
            } else if let text = await plainText(provider) {
                texts.append(text)
            }
        }
        let joined = texts.joined(separator: "\n\n").nilIfBlank
        if let link {
            // Text that is just the link again isn't a title.
            let title = joined.flatMap { $0 == link.absoluteString ? nil : $0 }
            if (try? inbox.add(url: link, title: title)) != nil { written += 1 }
        } else if let joined, (try? inbox.add(text: joined)) != nil {
            written += 1
        }
        return written
    }

    /// A shared web page (http/https), not a file URL.
    nonisolated(nonsending) static func webURL(_ provider: NSItemProvider) async -> URL? {
        guard provider.hasItemConformingToTypeIdentifier(UTType.url.identifier),
              !provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) else { return nil }
        let url: URL? = await withCheckedContinuation { cont in
            _ = provider.loadObject(ofClass: URL.self) { url, _ in cont.resume(returning: url) }
        }
        guard let url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
        return url
    }

    /// The type to copy as a file, or nil for plain text / links.
    static func fileType(_ provider: NSItemProvider) -> UTType? {
        let types = provider.registeredContentTypes
        let plain: Set<UTType> = [.plainText, .utf8PlainText, .utf16PlainText, .text, .url, .fileURL]
        // Typed text files (Markdown, CSV, HTML, source) keep their file, unless
        // it's a text selection that also offers plain text and has no file name.
        let hasPlain = types.contains { plain.contains($0) && $0 != .url && $0 != .fileURL }
        let hasFileName = !((provider.suggestedName ?? "") as NSString).pathExtension.isEmpty
        if let typed = types.first(where: { $0.conforms(to: .text) && !plain.contains($0) }), !hasPlain || hasFileName {
            return typed
        }
        for wanted in [UTType.image, .pdf, .movie, .audio] {
            if let t = types.first(where: { $0.conforms(to: wanted) }) { return t }
        }
        return types.first { $0.conforms(to: .data) && !$0.conforms(to: .text) && !plain.contains($0) }
    }

    nonisolated(nonsending) static func copyFile(_ provider: NSItemProvider, type: UTType, into inbox: ShareInbox) async -> Bool {
        // Name: the app's suggestion, else the shared file's own name (the
        // temp copy is called e.g. "PNG image.png").
        var suggested = provider.suggestedName
        if suggested == nil, let original = await fileURL(provider) { suggested = original.lastPathComponent }
        let name = suggested
        return await withCheckedContinuation { cont in
            _ = provider.loadFileRepresentation(for: type, openInPlace: false) { url, _, error in
                guard let url, error == nil else {
                    Log.shared.error("share: no file for \(type.identifier): \(String(describing: error))", "capture")
                    cont.resume(returning: false)
                    return
                }
                // The temp file is only valid inside this callback: copy now.
                cont.resume(returning: (try? inbox.add(fileAt: url, name: fileName(name, type: type, temp: url))) != nil)
            }
        }
    }

    static func fileName(_ suggested: String?, type: UTType, temp: URL) -> String {
        guard let suggested, !suggested.isEmpty else { return temp.lastPathComponent }
        if !(suggested as NSString).pathExtension.isEmpty { return suggested }
        let ext = type.preferredFilenameExtension ?? temp.pathExtension
        return ext.isEmpty ? suggested : "\(suggested).\(ext)"
    }

    nonisolated(nonsending) static func fileURL(_ provider: NSItemProvider) async -> URL? {
        guard provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) else { return nil }
        return await withCheckedContinuation { cont in
            _ = provider.loadObject(ofClass: URL.self) { url, _ in cont.resume(returning: url?.isFileURL == true ? url : nil) }
        }
    }

    nonisolated(nonsending) static func plainText(_ provider: NSItemProvider) async -> String? {
        guard provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) else { return nil }
        return await withCheckedContinuation { cont in
            _ = provider.loadObject(ofClass: String.self) { text, _ in cont.resume(returning: text) }
        }
    }
}

private extension String {
    var nilIfBlank: String? {
        let t = trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : self
    }
}
