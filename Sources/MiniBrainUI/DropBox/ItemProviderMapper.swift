import AppKit
import MiniBrainCore
import UniformTypeIdentifiers

/// NSItemProvider (drag & drop) → CapturePayload, per UTType.
///
/// Order matters only for which representations get loaded; the
/// TypeDetector decides the final type.
@MainActor
public enum ItemProviderMapper {
    /// `.data` last: any other file (zip, docx, csv, …) is still accepted.
    public static let acceptedTypes: [UTType] = [.fileURL, .pdf, .image, .url, .html, markdownType, .plainText, .data]

    /// Several dragged files → one payload each. Anything else (one file, or
    /// one thing in pieces like a link + its title) → one merged payload.
    public static func payloads(from providers: [NSItemProvider]) async throws -> [CapturePayload] {
        guard providers.count > 1 else { return [try await payload(from: providers)] }
        var files: [(provider: NSItemProvider, url: URL, isOriginal: Bool)] = []
        for provider in providers {
            if let (url, isOriginal) = await droppedFile(provider) { files.append((provider, url, isOriginal)) }
        }
        guard files.count > 1 else { return [try await payload(from: providers)] }
        var payloads: [CapturePayload] = []
        for file in files {
            do {
                payloads.append(try FilePayloadReader.payload(forFile: file.url, originalPath: file.isOriginal))
            } catch {
                Log.shared.warning("drop: couldn't read \(file.url.lastPathComponent): \(error)", "dropbox")
                payloads.append(CapturePayload(suggestedName: file.url.lastPathComponent)) // reported as failed
            }
        }
        Log.shared.info("drop: \(files.count) files → " + payloads.map(describe).joined(separator: "; "), "dropbox")
        return payloads
    }

    public static func payload(from providers: [NSItemProvider]) async throws -> CapturePayload {
        var payload = CapturePayload()
        for provider in providers {
            try await merge(provider, into: &payload)
        }
        let types = providers.map { $0.registeredTypeIdentifiers.joined(separator: ",") }.joined(separator: " | ")
        guard !payload.isEmpty else {
            Log.shared.warning("drop: nothing usable in providers [\(types)]", "dropbox")
            throw MiniBrainError.unsupportedPayload
        }
        Log.shared.info("drop: [\(types)] → \(describe(payload))", "dropbox")
        return payload
    }

    static func merge(_ provider: NSItemProvider, into payload: inout CapturePayload) async throws {
        let has = { (type: UTType) in provider.hasItemConformingToTypeIdentifier(type.identifier) }

        if let (fileURL, isOriginal) = await droppedFile(provider) {
            let filePayload = try FilePayloadReader.payload(forFile: fileURL, originalPath: isOriginal)
            payload.file = payload.file ?? filePayload.file
            payload.originalPath = payload.originalPath ?? filePayload.originalPath
            payload.pdfData = payload.pdfData ?? filePayload.pdfData
            payload.imageData = payload.imageData ?? filePayload.imageData
            payload.markdown = payload.markdown ?? filePayload.markdown
            payload.html = payload.html ?? filePayload.html
            payload.plainText = payload.plainText ?? filePayload.plainText
            payload.suggestedName = payload.suggestedName ?? filePayload.suggestedName
            return
        }
        // Markdown handed over as data (no file URL).
        if payload.markdown == nil, has(Self.markdownType), let data = try await loadData(provider, type: Self.markdownType),
           let text = String(data: data, encoding: .utf8) {
            payload.markdown = text
            payload.suggestedName = payload.suggestedName ?? provider.suggestedName
            return
        }
        if payload.pdfData == nil, has(.pdf) {
            payload.pdfData = try await loadData(provider, type: .pdf)
        }
        if payload.imageData == nil, let imageType = preferredImageType(provider) {
            payload.imageData = try await loadData(provider, type: imageType)
        }
        if payload.url == nil, has(.url), let url = try await loadURL(provider, type: .url), !url.isFileURL {
            payload.url = url
        }
        if payload.html == nil, has(.html), let data = try await loadData(provider, type: .html) {
            payload.html = String(data: data, encoding: .utf8)
        }
        if payload.plainText == nil, has(.plainText) {
            payload.plainText = try await loadString(provider)
        }
        if payload.suggestedName == nil, let name = provider.suggestedName, payload.imageData != nil || payload.pdfData != nil {
            payload.suggestedName = name
        }
    }

    static let markdownType = UTType("net.daringfireball.markdown") ?? .plainText

    /// The dragged file, however it arrives: `public.file-url`, a `public.url`
    /// that points at a file, or (as Finder does on macOS 26) only the file's
    /// own type (e.g. `public.comma-separated-values-text`), which has to be
    /// asked for as a file. `isOriginal` = the real path on disk (not a copy).
    static func droppedFile(_ provider: NSItemProvider) async -> (url: URL, isOriginal: Bool)? {
        for type in [UTType.fileURL, .url] where provider.hasItemConformingToTypeIdentifier(type.identifier) {
            if let url = try? await loadURL(provider, type: type), url.isFileURL { return (url, true) }
        }
        guard let type = fileBackedType(provider) else { return nil }
        return await withCheckedContinuation { cont in
            _ = provider.loadInPlaceFileRepresentation(forTypeIdentifier: type) { url, inPlace, _ in
                guard let url else { cont.resume(returning: nil); return }
                if inPlace { cont.resume(returning: (url, true)); return }
                // A temporary copy disappears after this callback: keep our own.
                let folder = FileManager.default.temporaryDirectory
                    .appendingPathComponent("MiniBrain-drops/\(UUID().uuidString)", isDirectory: true)
                let name = provider.suggestedName.map { ($0 as NSString).pathExtension.isEmpty ? $0 + "." + url.pathExtension : $0 }
                    ?? url.lastPathComponent
                let copy = folder.appendingPathComponent(name)
                do {
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    try FileManager.default.copyItem(at: url, to: copy)
                    cont.resume(returning: (copy, false))
                } catch {
                    cont.resume(returning: nil)
                }
            }
        }
    }

    /// Plain text / HTML / web-link drags (selected text, links) are not files.
    static let nonFileTypes: Set<String> = [
        UTType.utf8PlainText.identifier, UTType.plainText.identifier, UTType.html.identifier, UTType.rtf.identifier,
        UTType.url.identifier, UTType.utf16PlainText.identifier, "public.utf16-external-plain-text",
        "com.apple.webarchive", "com.apple.flat-rtfd", "dyn.ah62d4rv4gu8yc6durvwwaznwmuuha2pxsvw0e55bsmwca7d3sbwu",
    ]

    /// The provider's file type when it looks like a dragged file: it has a
    /// file name, or a known file type that isn't one of the text/link types.
    static func fileBackedType(_ provider: NSItemProvider) -> String? {
        let types = provider.registeredTypeIdentifiers
        guard let first = types.first else { return nil }
        if let name = provider.suggestedName, !(name as NSString).pathExtension.isEmpty { return first }
        // Finder hands over a file as just its own type (e.g. only public.html
        // or com.adobe.pdf). Selected text always carries several text types.
        // Text-like types (HTML) only when backed by a real file (open in
        // place); an HTML snippet dragged from a page stays text.
        if types.count == 1, let type = UTType(first), type.isDeclared,
           ![UTType.utf8PlainText, .plainText, .url, .utf16PlainText].contains(type),
           type.conforms(to: .data) || type.conforms(to: .content),
           !type.conforms(to: .text) || provider.registeredContentTypesForOpenInPlace.contains(type) {
            return first
        }
        // Only real (declared) file types — not app-private data like com.example.x.
        return types.first { id in
            guard !nonFileTypes.contains(id), let type = UTType(id), type.isDeclared else { return false }
            return type.conforms(to: .data) || type.conforms(to: .content)
        }
    }

    static func describe(_ p: CapturePayload) -> String {
        let name = p.file?.name ?? p.suggestedName ?? ""
        let what: String
        if let file = p.file { what = "file \(file.byteSize) bytes\(file.data == nil ? " (reference only)" : "")" }
        else if let d = p.pdfData { what = "pdf \(d.count) bytes" }
        else if let d = p.imageData { what = "image \(d.count) bytes" }
        else if let m = p.markdown { what = "markdown \(m.count) chars" }
        else if p.url != nil { what = "link" }
        else if let h = p.html { what = "html \(h.count) chars" }
        else if let t = p.plainText { what = "text \(t.count) chars" }
        else { what = "?" }
        return what + (name.isEmpty ? "" : " name=\"\(name)\"") + (p.originalPath.map { " path=\($0)" } ?? "")
    }

    /// The dropped file when it's a single .csv / .tsv (imported as rows, not saved as a note).
    static func csvFileURL(_ providers: [NSItemProvider]) async -> URL? {
        guard providers.count == 1, let provider = providers.first,
              let url = await droppedFile(provider)?.url,
              ["csv", "tsv"].contains(url.pathExtension.lowercased())
        else { return nil }
        return url
    }

    static func preferredImageType(_ provider: NSItemProvider) -> UTType? {
        for type in [UTType.png, .jpeg, .heic, .gif, .tiff, .image]
        where provider.hasItemConformingToTypeIdentifier(type.identifier) {
            return type
        }
        return nil
    }

    static func loadData(_ provider: NSItemProvider, type: UTType) async throws -> Data? {
        try await withCheckedThrowingContinuation { cont in
            _ = provider.loadDataRepresentation(forTypeIdentifier: type.identifier) { data, error in
                if let error { cont.resume(throwing: error) } else { cont.resume(returning: data) }
            }
        }
    }

    static func loadURL(_ provider: NSItemProvider, type: UTType) async throws -> URL? {
        let item = try await loadItem(provider, type: type)
        switch item {
        case let url as URL: return url
        case let url as NSURL: return url as URL
        case let data as Data:
            if let url = URL(dataRepresentation: data, relativeTo: nil) { return url }
            if let s = String(data: data, encoding: .utf8) { return URL(string: s.trimmingCharacters(in: .whitespacesAndNewlines)) }
            return nil
        case let s as String: return URL(string: s)
        case let s as NSString: return URL(string: s as String)
        default: return nil
        }
    }

    static func loadString(_ provider: NSItemProvider) async throws -> String? {
        for type in [UTType.utf8PlainText, .plainText] where provider.hasItemConformingToTypeIdentifier(type.identifier) {
            switch try await loadItem(provider, type: type) {
            case let s as String: return s
            case let s as NSString: return s as String
            case let s as NSAttributedString: return s.string
            case let d as Data: if let s = String(data: d, encoding: .utf8) { return s }
            default: continue
            }
        }
        return nil
    }

    static func loadItem(_ provider: NSItemProvider, type: UTType) async throws -> Any? {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<UncheckedBox, Error>) in
            provider.loadItem(forTypeIdentifier: type.identifier, options: nil) { item, error in
                if let error { cont.resume(throwing: error) } else { cont.resume(returning: UncheckedBox(item)) }
            }
        }.value
    }
}

/// Moves a non-Sendable value across the loadItem callback boundary.
struct UncheckedBox: @unchecked Sendable {
    let value: Any?
    init(_ value: Any?) { self.value = value }
}
