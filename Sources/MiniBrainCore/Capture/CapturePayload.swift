import Foundation

/// Abstract capture input, independent of AppKit. A single drop or paste can
/// carry several representations at once (e.g. a URL *and* its text); the
/// TypeDetector decides which one wins.
public struct CapturePayload: Equatable, Sendable {
    public var url: URL?
    public var plainText: String?
    public var html: String?
    public var imageData: Data?
    public var pdfData: Data?
    /// Markdown source (a dropped .md file, or API/CSV `markdown`).
    public var markdown: String?
    /// Any other file (Files kind).
    public var file: FileAttachment?
    /// Where the dropped file lives on disk (shown as File Path).
    public var originalPath: String?
    /// File name hint (e.g. from a dragged file) used for the title.
    public var suggestedName: String?

    public init(
        url: URL? = nil, plainText: String? = nil, html: String? = nil,
        imageData: Data? = nil, pdfData: Data? = nil, markdown: String? = nil, file: FileAttachment? = nil,
        suggestedName: String? = nil, originalPath: String? = nil
    ) {
        self.markdown = markdown
        self.file = file
        self.originalPath = originalPath
        self.url = url
        self.plainText = plainText
        self.html = html
        self.imageData = imageData
        self.pdfData = pdfData
        self.suggestedName = suggestedName
    }

    public static func url(_ url: URL) -> CapturePayload { CapturePayload(url: url) }
    public static func plainText(_ s: String) -> CapturePayload { CapturePayload(plainText: s) }
    public static func html(_ s: String) -> CapturePayload { CapturePayload(html: s) }
    public static func imageData(_ d: Data) -> CapturePayload { CapturePayload(imageData: d) }
    public static func pdfData(_ d: Data) -> CapturePayload { CapturePayload(pdfData: d) }

    public var isEmpty: Bool {
        url == nil && (plainText ?? "").isEmpty && (html ?? "").isEmpty
            && (imageData ?? Data()).isEmpty && (pdfData ?? Data()).isEmpty && (markdown ?? "").isEmpty && file == nil
    }
}

/// A file for the Files kind. `data` is nil when it's too big to copy
/// (then only its path is kept).
public struct FileAttachment: Equatable, Sendable {
    public var name: String
    public var data: Data?
    public var byteSize: Int
    /// UTF-8 text inside (for search), when small and readable.
    public var text: String?

    public init(name: String, data: Data?, byteSize: Int, text: String? = nil) {
        self.name = name
        self.data = data
        self.byteSize = byteSize
        self.text = text
    }
}

/// What the detector decided to store.
public struct DetectedCapture: Equatable, Sendable {
    public var type: ItemType
    public var title: String
    public var content: String
    public var url: String?
    public var data: Data?
    public var fileExtension: String?
    public var meta: Meta
}
