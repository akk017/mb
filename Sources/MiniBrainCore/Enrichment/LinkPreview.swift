import Foundation
import ImageIO
import LinkPresentation
import UniformTypeIdentifiers

/// What a web page offers as its preview.
public struct LinkPreview: Sendable, Equatable {
    public var title: String?
    /// Encoded image (PNG/JPEG) — the page's preview image, or its icon.
    public var imageData: Data?

    public init(title: String? = nil, imageData: Data? = nil) {
        self.title = title
        self.imageData = imageData
    }
}

public protocol LinkPreviewFetching: Sendable {
    func preview(for url: URL) async throws -> LinkPreview
}

/// `link_preview` job: fetches the page's preview image + title (needs the
/// internet; failures retry with backoff like any job).
public struct LinkPreviewProcessor: EnrichmentProcessor {
    public static let previewBlobKey = "preview_blob"
    public let kind = EnrichmentKind.linkPreview
    public let fetcher: any LinkPreviewFetching
    /// Checked at run time (Settings › General › Fetch link previews).
    public let isEnabled: @Sendable () -> Bool

    /// Store previews as WebP (Settings › Optimize images).
    public let optimizeImages: @Sendable () -> Bool

    public init(fetcher: any LinkPreviewFetching, isEnabled: @escaping @Sendable () -> Bool = { true },
                optimizeImages: @escaping @Sendable () -> Bool = { true }) {
        self.fetcher = fetcher
        self.isEnabled = isEnabled
        self.optimizeImages = optimizeImages
    }

    public func process(_ item: Item, context: EnrichmentContext) async throws -> EnrichmentResult {
        guard isEnabled(), item.type == .link, let urlString = item.url, let url = URL(string: urlString) else {
            return .empty
        }
        let host = url.host ?? "?"
        let preview: LinkPreview
        do {
            preview = try await fetcher.preview(for: url)
        } catch {
            Log.shared.error("fetch failed host=\(host): \(error)", "link-preview")
            throw error
        }
        Log.shared.info("fetched host=\(host) title=\(preview.title?.isEmpty == false) image=\(preview.imageData?.count ?? 0)B", "link-preview")
        var meta: Meta = [:]
        // A cover the user picked wins over the page's preview image.
        // …and a picture the user removed stays removed.
        let hasCustomCover = item.meta[ItemEditor.customPreviewKey]?.boolValue == true
            || item.meta[ItemEditor.previewRemovedKey]?.boolValue == true
        if !hasCustomCover, let fetched = preview.imageData, !fetched.isEmpty {
            let webp = optimizeImages() ? ImageOptimizer.webp(from: fetched) : nil
            let data = webp ?? fetched
            let ext = webp != nil ? "webp" : (DataSniffer.imageExtension(fetched) ?? "png")
            meta[Self.previewBlobKey] = .string(try context.blobs.store(data, fileExtension: ext).hash)
            if webp != nil { meta[ImageOptimizeProcessor.optimizedKey] = true }
        }
        let title = preview.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let title, !title.isEmpty { meta["page_title"] = .string(title) }
        // Replace the automatic host/path title, never one the user typed.
        let autoTitle = TypeDetector.link(url, title: nil).title
        let newTitle = (item.title == autoTitle && title?.isEmpty == false) ? title : nil
        return EnrichmentResult(title: newTitle, meta: meta)
    }
}

/// LinkPresentation-backed fetcher (same previews as Messages/Safari).
public struct LinkPresentationFetcher: LinkPreviewFetching {
    public var timeout: TimeInterval
    public var maxPixel: CGFloat

    public init(timeout: TimeInterval = 15, maxPixel: CGFloat = 1200) {
        self.timeout = timeout
        self.maxPixel = maxPixel
    }

    public func preview(for url: URL) async throws -> LinkPreview {
        let provider = LPMetadataProvider()
        provider.timeout = timeout
        let metadata = try await provider.startFetchingMetadata(for: url)
        let title = metadata.title
        let imageProvider = metadata.imageProvider ?? metadata.iconProvider
        var data: Data?
        if let imageProvider {
            do {
                data = try await Self.loadImageData(imageProvider, maxPixel: maxPixel)
            } catch {
                Log.shared.warning("image load failed host=\(url.host ?? "?"): \(error)", "link-preview")
            }
        } else {
            Log.shared.info("no image or icon in metadata host=\(url.host ?? "?")", "link-preview")
        }
        return LinkPreview(title: title, imageData: data)
    }

    /// Image bytes from the provider, scaled to `maxPixel` and re-encoded as
    /// PNG. ImageIO only, so it works on macOS and iOS.
    static func loadImageData(_ provider: NSItemProvider, maxPixel: CGFloat) async throws -> Data? {
        let raw: Data? = try await withCheckedThrowingContinuation { cont in
            _ = provider.loadDataRepresentation(for: .image) { data, error in
                if let error { cont.resume(throwing: error) } else { cont.resume(returning: data) }
            }
        }
        guard let raw, let source = CGImageSourceCreateWithData(raw as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: Int(maxPixel),
        ]
        guard let scaled = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, scaled, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }
}
