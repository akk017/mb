import Foundation
import Testing
import UniformTypeIdentifiers
@testable import MiniBrainCore

/// iOS Share extension → inbox → app capture.
@Suite("Share inbox")
struct ShareInboxTests {
    private struct Setup {
        let env: TestEnv
        let inbox: ShareInbox
        let capture: CaptureService
        init() throws {
            env = try TestEnv()
            inbox = ShareInbox(directory: env.tmp.url.appendingPathComponent("Inbox"))
            capture = CaptureService(database: env.db, blobs: env.blobs, clock: env.clock)
        }

        /// Shares `providers`, imports, returns the saved items in order.
        func share(_ providers: [NSItemProvider]) async throws -> [Item] {
            await SharedItemLoader.collect(providers, into: inbox)
            let result = inbox.drain(into: capture)
            #expect(result.failed == 0)
            #expect(inbox.pending().isEmpty)
            return try result.saved.map { try #require(try env.repo.fetch($0)) }
        }
    }

    private func file(_ name: String, _ data: Data, in dir: TempDir) throws -> URL {
        let url = dir.url.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    @Test func safariLinkWithPageTitle() async throws {
        let s = try Setup()
        let items = try await s.share([
            NSItemProvider(object: URL(string: "https://example.com/post")! as NSURL),
            NSItemProvider(object: "A Great Post" as NSString),
        ])
        #expect(items.count == 1)
        #expect(items[0].type == .link)
        #expect(items[0].url == "https://example.com/post")
        #expect(items[0].title == "A Great Post")
    }

    @Test func linkAlone() async throws {
        let s = try Setup()
        let items = try await s.share([NSItemProvider(object: URL(string: "https://example.com")! as NSURL)])
        #expect(items.map(\.type) == [.link])
        #expect(items[0].url == "https://example.com")
    }

    @Test func plainTextIsText() async throws {
        let s = try Setup()
        let items = try await s.share([NSItemProvider(object: "Buy milk\nand eggs" as NSString)])
        #expect(items.map(\.type) == [.text])
        #expect(items[0].content == "Buy milk\nand eggs")
    }

    @Test func textThatIsALinkBecomesALink() async throws {
        let s = try Setup()
        let items = try await s.share([NSItemProvider(object: "https://swift.org" as NSString)])
        #expect(items.map(\.type) == [.link])
        #expect(items[0].url == "https://swift.org")
    }

    @Test func photoIsStoredAsImageWithItsBytes() async throws {
        let s = try Setup()
        let dir = try TempDir()
        let png = try Fixtures.data("red.png")
        let provider = try #require(NSItemProvider(contentsOf: try file("IMG_0001.png", png, in: dir)))
        let items = try await s.share([provider])
        #expect(items.map(\.type) == [.image])
        #expect(items[0].title == "IMG_0001")
        #expect(try s.env.blobs.read(try #require(items[0].blobHash)) == png)
    }

    @Test func imageWithoutFileName() async throws {
        let s = try Setup()
        let png = try Fixtures.data("red.png")
        let provider = NSItemProvider()
        provider.registerDataRepresentation(for: .png) { done in done(png, nil); return nil }
        let items = try await s.share([provider])
        #expect(items.map(\.type) == [.image])
        #expect(try s.env.blobs.read(try #require(items[0].blobHash)) == png)
    }

    @Test func pdfFromFiles() async throws {
        let s = try Setup()
        let dir = try TempDir()
        let pdf = try Fixtures.data("sample.pdf")
        let provider = try #require(NSItemProvider(contentsOf: try file("Report.pdf", pdf, in: dir)))
        let items = try await s.share([provider])
        #expect(items.map(\.type) == [.pdf])
        #expect(items[0].title == "Report")
        #expect(try s.env.blobs.read(try #require(items[0].blobHash)) == pdf)
    }

    @Test func markdownFileKeepsMarkdownKind() async throws {
        let s = try Setup()
        let dir = try TempDir()
        let provider = try #require(NSItemProvider(contentsOf: try file("notes.md", Data("# Plan\n\n- one".utf8), in: dir)))
        let items = try await s.share([provider])
        #expect(items.map(\.type) == [.markdown])
        #expect(items[0].title == "Plan")
    }

    @Test func otherFilesGoToFiles() async throws {
        let s = try Setup()
        let dir = try TempDir()
        let zip = Data([0x50, 0x4B, 0x03, 0x04, 1, 2, 3, 4])
        let provider = try #require(NSItemProvider(contentsOf: try file("archive.zip", zip, in: dir)))
        let items = try await s.share([provider])
        #expect(items.map(\.type) == [.file])
        #expect(try s.env.blobs.read(try #require(items[0].blobHash)) == zip)
    }

    @Test func severalPhotosBecomeSeveralItems() async throws {
        let s = try Setup()
        let dir = try TempDir()
        let a = try #require(NSItemProvider(contentsOf: try file("a.png", try Fixtures.data("red.png"), in: dir)))
        let b = try #require(NSItemProvider(contentsOf: try file("b.png", try Fixtures.data("two-color.png"), in: dir)))
        let items = try await s.share([a, b])
        #expect(items.map(\.type) == [.image, .image])
        #expect(Set(items.map(\.title)) == ["a", "b"])
    }

    @Test func badEntryIsSetAsideNotRetried() throws {
        let s = try Setup()
        try s.inbox.add(text: "   ")          // blank: nothing written
        #expect(s.inbox.pending().isEmpty)
        let bad = s.inbox.directory.appendingPathComponent("123-bad", isDirectory: true)
        try FileManager.default.createDirectory(at: bad, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: bad.appendingPathComponent("entry.json"))
        let result = s.inbox.drain(into: s.capture)
        #expect(result.failed == 1)
        #expect(s.inbox.pending().isEmpty)
        #expect(FileManager.default.fileExists(atPath: s.inbox.directory.appendingPathComponent(".failed/123-bad").path))
    }

    @Test func halfWrittenEntriesAreIgnored() throws {
        let s = try Setup()
        try FileManager.default.createDirectory(at: s.inbox.directory.appendingPathComponent(".tmp-x"), withIntermediateDirectories: true)
        #expect(s.inbox.pending().isEmpty)
    }
}
