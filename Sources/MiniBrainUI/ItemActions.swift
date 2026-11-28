import AppKit
import MiniBrainCore

/// The slice of NSWorkspace the app uses.
@MainActor
public protocol Workspace: AnyObject {
    @discardableResult func open(_ url: URL) -> Bool
    func activateFileViewerSelecting(_ fileURLs: [URL])
}

extension NSWorkspace: Workspace {}

/// The slice of NSPasteboard the app writes to.
@MainActor
public protocol PasteboardWriting: AnyObject {
    @discardableResult func clearContents() -> Int
    @discardableResult func setString(_ string: String, forType dataType: NSPasteboard.PasteboardType) -> Bool
    @discardableResult func setData(_ data: Data?, forType dataType: NSPasteboard.PasteboardType) -> Bool
}

extension NSPasteboard: PasteboardWriting {}

extension NSPasteboard: PasteboardReading {
    public var availableTypes: [String] { types?.map(\.rawValue) ?? [] }
    public func data(forType type: String) -> Data? { data(forType: NSPasteboard.PasteboardType(type)) }
    public func string(forType type: String) -> String? { string(forType: NSPasteboard.PasteboardType(type)) }
    public var fileURLs: [URL] {
        (readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
    }
}

/// Open, reveal in Finder, copy, trash.
@MainActor
public struct ItemActions {
    let workspace: any Workspace
    let pasteboard: any PasteboardWriting
    let blobs: BlobStore
    let repository: ItemRepository

    public init(workspace: any Workspace, pasteboard: any PasteboardWriting, blobs: BlobStore, repository: ItemRepository) {
        self.workspace = workspace
        self.pasteboard = pasteboard
        self.blobs = blobs
        self.repository = repository
    }

    public func fileURL(for item: Item) -> URL? {
        item.blobHash.flatMap(blobs.url(for:))
    }

    /// Fetched link-preview image (links have no blob of their own).
    public func previewURL(for item: Item) -> URL? {
        item.meta[LinkPreviewProcessor.previewBlobKey]?.stringValue.flatMap(blobs.url(for:))
    }

    /// Picture for cards: a custom cover wins, then the item's own file
    /// (image / PDF), then a fetched link preview. `isPreview` = plain image file.
    public func thumbnail(for item: Item) -> (url: URL, isPreview: Bool)? {
        if item.meta[ItemEditor.customPreviewKey]?.boolValue == true, let cover = previewURL(for: item) {
            return (cover, true)
        }
        if let file = fileURL(for: item) { return (file, false) }
        return previewURL(for: item).map { ($0, true) }
    }

    /// Opens the picture shown in the panel (cover, fetched link preview, the
    /// image itself, or the PDF) in the default viewer — never the web page.
    @discardableResult
    public func openPicture(_ item: Item) -> Bool {
        guard let picture = thumbnail(for: item)?.url else { return false }
        return workspace.open(picture)
    }

    /// File of the picture shown for the item (cover, the image itself, the
    /// PDF, or a fetched link preview). nil when no picture.
    public func imageURL(for item: Item) -> URL? { thumbnail(for: item)?.url }

    /// Right-click › Show in Finder on the picture.
    @discardableResult
    public func showImageInFinder(_ item: Item) -> Bool {
        guard let file = imageURL(for: item) else { return false }
        workspace.activateFileViewerSelecting([file])
        return true
    }

    /// Right-click › Copy Path: the picture's file path as plain text.
    @discardableResult
    public func copyImagePath(_ item: Item) -> Bool {
        guard let file = imageURL(for: item) else { return false }
        pasteboard.clearContents()
        return pasteboard.setString(file.path, forType: .string)
    }

    public func canOpen(_ item: Item) -> Bool {
        switch item.type {
        case .link: item.url != nil
        case .markdown: true
        case .file: fileLocation(for: item) != nil
        default: fileURL(for: item) != nil
        }
    }

    /// Original location of a dropped file, when it still exists there.
    public func originalFileURL(for item: Item) -> URL? {
        guard let path = item.meta[Item.originalPathKey]?.stringValue,
              FileManager.default.fileExists(atPath: path) else { return nil }
        return URL(fileURLWithPath: path)
    }

    /// The file to open/copy/reveal: the library's stored copy; the original
    /// only for big files that weren't copied.
    public func fileLocation(for item: Item) -> URL? {
        fileURL(for: item) ?? originalFileURL(for: item)
    }

    /// File Path property: where the file is stored (the library copy), or
    /// the original path for big files that weren't copied.
    public func filePath(for item: Item) -> String? {
        fileURL(for: item)?.path ?? item.meta[Item.originalPathKey]?.stringValue
    }

    /// Click on File Path: shows the stored file in Finder.
    @discardableResult
    public func revealFilePath(_ item: Item) -> Bool {
        guard let file = fileLocation(for: item) else { return false }
        workspace.activateFileViewerSelecting([file])
        Log.shared.info("file path revealed item=\(item.id) path=\(file.path)", "library")
        return true
    }

    /// A Markdown item written to a temporary `.md` file (to open in another
    /// app). The library copy stays the source of truth.
    public func markdownFile(for item: Item) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("MiniBrain-md", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let safe = item.title.components(separatedBy: CharacterSet(charactersIn: "/:\\?%*|\"<>")).joined(separator: "-")
            .trimmingCharacters(in: .whitespaces)
        let url = folder.appendingPathComponent((safe.isEmpty ? "Untitled" : String(safe.prefix(80))) + ".md")
        try item.content.write(to: url, atomically: true, encoding: .utf8)
        return url
    }
    public func canReveal(_ item: Item) -> Bool { fileURL(for: item) ?? originalFileURL(for: item) != nil }

    /// Links open in the browser; files in their default app.
    @discardableResult
    public func open(_ item: Item) -> Bool {
        if item.type == .markdown {
            guard let file = try? markdownFile(for: item) else { return false }
            return workspace.open(file)
        }
        if item.type == .file {
            guard let file = fileLocation(for: item) else { return false }
            return workspace.open(file)
        }
        if item.type == .link || item.blobHash == nil, let s = item.url, let url = URL(string: s) {
            return workspace.open(url)
        }
        guard let file = fileURL(for: item) else { return false }
        return workspace.open(file)
    }

    @discardableResult
    public func revealInFinder(_ item: Item) -> Bool {
        guard let file = fileURL(for: item) ?? originalFileURL(for: item) else { return false }
        workspace.activateFileViewerSelecting([file])
        return true
    }

    @discardableResult
    public func copy(_ item: Item) throws -> Bool {
        pasteboard.clearContents()
        switch item.type {
        case .markdown:
            return pasteboard.setString(item.content, forType: .string)
        case .file:
            // The file itself (paste into Finder / Mail), plus its path as text.
            guard let file = fileLocation(for: item) else { return false }
            pasteboard.setString(file.absoluteString, forType: .fileURL)
            return pasteboard.setString(file.path, forType: .string)
        case .text:
            var text = item.content.isEmpty ? item.title : item.content
            if let url = item.url, text.isEmpty { text = url }
            return pasteboard.setString(text, forType: .string)
        case .link:
            guard let url = item.url else { return false }
            pasteboard.setString(url, forType: .URL)
            return pasteboard.setString(url, forType: .string)
        case .image:
            guard let hash = item.blobHash else { return false }
            let data = try blobs.read(hash)
            switch DataSniffer.imageExtension(data) {
            case "png": return pasteboard.setData(data, forType: .png)
            case "tiff": return pasteboard.setData(data, forType: .tiff)
            default:
                // WebP/JPEG/HEIC: give other apps PNG + TIFF, which everything accepts.
                guard let image = NSImage(data: data), let tiff = image.tiffRepresentation,
                      let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:])
                else { return false }
                pasteboard.setData(tiff, forType: .tiff)
                return pasteboard.setData(png, forType: .png)
            }
        case .pdf:
            guard let hash = item.blobHash else { return false }
            return pasteboard.setData(try blobs.read(hash), forType: .pdf)
        }
    }

    public func trash(_ item: Item) throws {
        try repository.trash(item.id)
    }

    /// Deletes the item and its files permanently.
    public func delete(_ item: Item) throws {
        try repository.deletePermanently([item.id], blobs: blobs)
    }
}
