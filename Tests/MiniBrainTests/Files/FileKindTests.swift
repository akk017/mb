import Foundation
import Testing
@testable import MiniBrainCore

/// Built-in kind Files: any other dropped file is copied into the library;
/// every dropped file remembers where it came from (File Path).
@Suite struct FileKindCoreTests {
    func write(_ name: String, _ data: Data, in tmp: TempDir) throws -> URL {
        let url = tmp.url.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    @Test func unknownFormatsBecomeFiles() throws {
        let tmp = try TempDir()
        let zip = try write("archive.zip", Data([0x50, 0x4B, 0x03, 0x04, 1, 2, 3]), in: tmp)
        let payload = try FilePayloadReader.payload(forFile: zip)
        let file = try #require(payload.file)
        #expect(file.name == "archive.zip")
        #expect(file.data == Data([0x50, 0x4B, 0x03, 0x04, 1, 2, 3]))
        #expect(file.byteSize == 7)
        #expect(payload.originalPath == zip.path)
        #expect(payload.plainText == nil)
    }

    @Test func codeAndDataFilesAreFilesWithSearchableText() throws {
        let tmp = try TempDir()
        let json = try write("config.json", Data(#"{"walnut": true}"#.utf8), in: tmp)
        let file = try #require(try FilePayloadReader.payload(forFile: json).file)
        #expect(file.text == #"{"walnut": true}"#)
    }

    @Test func plainTextFilesStayText() throws {
        let tmp = try TempDir()
        for name in ["notes.txt", "server.log", "README"] {
            let url = try write(name, Data("hello".utf8), in: tmp)
            let payload = try FilePayloadReader.payload(forFile: url)
            #expect(payload.plainText == "hello", "\(name)")
            #expect(payload.file == nil)
            #expect(payload.originalPath == url.path)
        }
    }

    @Test func hugeFilesAreReferencedNotCopied() throws {
        let tmp = try TempDir()
        let url = try write("movie.mov", Data(repeating: 7, count: 2048), in: tmp)
        let file = try #require(try FilePayloadReader.payload(forFile: url, maxCopyBytes: 1024).file)
        #expect(file.data == nil)
        #expect(file.byteSize == 2048)
    }

    @Test func captureStoresTheFileWithItsExtensionAndPath() throws {
        let env = try TestEnv()
        let tmp = try TempDir()
        let docx = try write("Plan.docx", Data("PK fake docx".utf8), in: tmp)
        let capture = CaptureService(database: env.db, blobs: env.blobs, clock: env.clock)
        let item = try capture.capture(try FilePayloadReader.payload(forFile: docx))
        #expect(item.type == .file)
        #expect(item.title == "Plan.docx")
        let stored = try #require(item.blobHash.flatMap(env.blobs.url(for:)))
        #expect(stored.pathExtension == "docx")
        #expect(try Data(contentsOf: stored) == Data("PK fake docx".utf8))
        #expect(item.meta[Item.originalPathKey]?.stringValue == docx.path)
        #expect(item.meta["byte_size"]?.numberValue == 12)
        let search = SearchService(database: env.db)
        #expect(try search.search("kind:files").map(\.id) == [item.id])
        #expect(try search.search("kind:file").map(\.id) == [item.id])
    }

    @Test func referencedFileHasNoBlobButKeepsPath() throws {
        let env = try TestEnv()
        let tmp = try TempDir()
        let mov = try write("clip.mov", Data(repeating: 1, count: 4096), in: tmp)
        let capture = CaptureService(database: env.db, blobs: env.blobs, clock: env.clock)
        let item = try capture.capture(try FilePayloadReader.payload(forFile: mov, maxCopyBytes: 100))
        #expect(item.type == .file)
        #expect(item.blobHash == nil)
        #expect(item.meta[Item.originalPathKey]?.stringValue == mov.path)
        #expect(item.meta["stored"]?.boolValue == false)
    }

    @Test func droppedPDFsImagesAndMarkdownAlsoRememberTheirPath() throws {
        let env = try TestEnv()
        let tmp = try TempDir()
        let pdf = try write("paper.pdf", try Fixtures.data("sample.pdf"), in: tmp)
        let md = try write("todo.md", Data("# Todo".utf8), in: tmp)
        let capture = CaptureService(database: env.db, blobs: env.blobs, clock: env.clock)
        for url in [pdf, md] {
            let item = try capture.capture(try FilePayloadReader.payload(forFile: url))
            #expect(item.meta[Item.originalPathKey]?.stringValue == url.path)
        }
    }

    @Test func apiFilePathAndBase64() throws {
        let env = try TestEnv()
        let tmp = try TempDir()
        let zip = try write("bundle.zip", Data([1, 2, 3]), in: tmp)
        let capture = CaptureService(database: env.db, blobs: env.blobs, clock: env.clock)
        let service = ItemInputService(capture: capture, repository: env.repo, customTypes: CustomTypeRepository(database: env.db))
        let a = try service.save(service.prepare(["file_path": zip.path]))
        #expect(a.type == .file && a.title == "bundle.zip")
        let b = try service.save(service.prepare(["file_base64": Data([9, 9]).base64EncodedString(), "file_name": "x.bin"]))
        #expect(b.type == .file && b.title == "x.bin")
        #expect(throws: ItemInputError.self) { try service.prepare(["file_base64": "AAAA"]) } // needs file_name
    }
}

import AppKit
import UniformTypeIdentifiers
@testable import MiniBrainUI

/// Finder on macOS 26 hands over only the file's own type (seen in the log:
/// `[public.comma-separated-values-text]`), no file URL.
@Suite @MainActor struct FinderDropShapeTests {
    func provider(for url: URL, type: String, inPlace: Bool = true) -> NSItemProvider {
        let p = NSItemProvider()
        p.registerFileRepresentation(forTypeIdentifier: type, fileOptions: inPlace ? [.openInPlace] : [], visibility: .all) { done in
            done(url, inPlace, nil); return nil
        }
        p.suggestedName = url.lastPathComponent
        return p
    }

    @Test func csvWithOnlyItsOwnTypeIsFoundForImport() async throws {
        let tmp = try TempDir()
        let csv = tmp.url.appendingPathComponent("rows.csv")
        try "title\nA\n".write(to: csv, atomically: true, encoding: .utf8)
        let url = await ItemProviderMapper.csvFileURL([provider(for: csv, type: "public.comma-separated-values-text")])
        #expect(url?.lastPathComponent == "rows.csv")
    }

    @Test func markdownWithOnlyItsOwnTypeBecomesMarkdownWithPath() async throws {
        let tmp = try TempDir()
        let md = tmp.url.appendingPathComponent("plan.md")
        try "# Plan".write(to: md, atomically: true, encoding: .utf8)
        let payload = try await ItemProviderMapper.payload(from: [provider(for: md, type: "net.daringfireball.markdown")])
        #expect(payload.markdown == "# Plan")
        #expect(payload.originalPath == md.path)
    }

    @Test func zipBecomesAFile() async throws {
        let tmp = try TempDir()
        let zip = tmp.url.appendingPathComponent("bundle.zip")
        try Data([0x50, 0x4B, 3, 4]).write(to: zip)
        let payload = try await ItemProviderMapper.payload(from: [provider(for: zip, type: UTType.zip.identifier)])
        #expect(payload.file?.name == "bundle.zip")
        #expect(payload.originalPath == zip.path)
    }

    @Test func temporaryCopyIsReadButItsPathIsNotKept() async throws {
        let tmp = try TempDir()
        let zip = tmp.url.appendingPathComponent("copy.zip")
        try Data([1, 2]).write(to: zip)
        let payload = try await ItemProviderMapper.payload(from: [provider(for: zip, type: UTType.zip.identifier, inPlace: false)])
        #expect(payload.file?.data == Data([1, 2]))
        #expect(payload.originalPath == nil)
    }

    @Test func selectedTextIsNotTreatedAsAFile() {
        let p = NSItemProvider(object: "just words" as NSString)
        #expect(ItemProviderMapper.fileBackedType(p) == nil)
    }

    @Test func filePathIsWhereTheLibraryStoredTheFile() throws {
        let env = try TestEnv()
        let tmp = try TempDir()
        let zip = tmp.url.appendingPathComponent("keep.zip")
        try Data([5, 6, 7]).write(to: zip)
        let capture = CaptureService(database: env.db, blobs: env.blobs, clock: env.clock)
        let item = try capture.capture(try FilePayloadReader.payload(forFile: zip))
        let stored = env.blobs.url(for: item.blobHash!)!
        let ws = FakeWorkspace(), pb = FakePasteboardWriter()
        let actions = ItemActions(workspace: ws, pasteboard: pb, blobs: env.blobs, repository: env.repo)
        #expect(actions.filePath(for: item) == stored.path)    // not the original location
        #expect(actions.revealFilePath(item))
        #expect(ws.revealed.last == [stored])
        try FileManager.default.removeItem(at: zip)              // original gone: no difference
        #expect(actions.revealFilePath(item))
        #expect(ws.revealed.last == [stored])
        #expect(actions.open(item))
        #expect(ws.opened.last == stored)
        #expect(try actions.copy(item))
        #expect(pb.strings[.string] == stored.path)
    }

    @Test func bigUncopiedFileShowsItsOriginalPath() throws {
        let env = try TestEnv()
        let tmp = try TempDir()
        let mov = tmp.url.appendingPathComponent("big.mov")
        try Data(repeating: 1, count: 300).write(to: mov)
        let capture = CaptureService(database: env.db, blobs: env.blobs, clock: env.clock)
        let item = try capture.capture(try FilePayloadReader.payload(forFile: mov, maxCopyBytes: 100))
        let actions = ItemActions(workspace: FakeWorkspace(), pasteboard: FakePasteboardWriter(), blobs: env.blobs, repository: env.repo)
        #expect(actions.filePath(for: item) == mov.path)
    }

    @Test func finderSingleTypeHTMLAndPDFDragsAreFiles() throws {
        let tmp = try TempDir()
        let page = tmp.url.appendingPathComponent("page.html")
        try "<h1>x</h1>".write(to: page, atomically: true, encoding: .utf8)
        let htmlFile = NSItemProvider(), snippet = NSItemProvider(), pdf = NSItemProvider()
        htmlFile.registerFileRepresentation(forTypeIdentifier: UTType.html.identifier, fileOptions: [.openInPlace], visibility: .all) { done in
            done(page, true, nil); return nil
        }
        snippet.registerDataRepresentation(forTypeIdentifier: UTType.html.identifier, visibility: .all) { _ in nil }
        pdf.registerDataRepresentation(forTypeIdentifier: UTType.pdf.identifier, visibility: .all) { _ in nil }
        #expect(ItemProviderMapper.fileBackedType(htmlFile) == UTType.html.identifier) // Finder file
        #expect(ItemProviderMapper.fileBackedType(snippet) == nil)                      // page selection
        #expect(ItemProviderMapper.fileBackedType(pdf) == UTType.pdf.identifier)
    }

    @Test func filesKindInSidebarAfterPDFs() {
        #expect(ItemType.sidebarOrder.last == .file)
        #expect(ItemType.file.displayName == "Files")
        #expect(Set(ItemType.sidebarOrder) == Set(ItemType.allCases))
    }
}

@Suite @MainActor struct CSVSaveAsFileTests {
    @Test func csvDropCanBeKeptAsAFile() async throws {
        let tmp = try TempDir()
        let csv = tmp.url.appendingPathComponent("rows.csv")
        try "title\nA\n".write(to: csv, atomically: true, encoding: .utf8)
        let capturer = GatedCapturer()
        capturer.open()
        let vm = DropBoxViewModel(capturer: capturer, clock: FakeClock())
        vm.csvImport = { _, _ in Issue.record("should not import rows"); throw ItemInputError(500, "x") }
        let provider = NSItemProvider(contentsOf: csv)!
        #expect(await vm.drop([provider]))
        guard case .choosingImportType = vm.state else { Issue.record("expected chooser, got \(vm.state)"); return }
        await vm.saveCSVAsFile()
        let payload = try #require(capturer.payloads.first)
        #expect(payload.file?.name == "rows.csv")
        #expect(payload.originalPath == csv.path)
    }
}

@Suite struct HTMLFileTests {
    @Test func droppedHTMLFileIsAFileWithSearchableText() throws {
        let env = try TestEnv()
        let tmp = try TempDir()
        let page = tmp.url.appendingPathComponent("page.html")
        try "<html><body><h1>Walnut desk</h1></body></html>".write(to: page, atomically: true, encoding: .utf8)
        let payload = try FilePayloadReader.payload(forFile: page)
        #expect(payload.html == nil)
        #expect(payload.file?.name == "page.html")
        let item = try CaptureService(database: env.db, blobs: env.blobs, clock: env.clock).capture(payload)
        #expect(item.type == .file)
        #expect(env.blobs.url(for: item.blobHash!)?.pathExtension == "html")
        #expect(try SearchService(database: env.db).search("walnut").map(\.id) == [item.id])
    }

    @Test func htmlSelectionFromABrowserIsStillText() throws {
        let d = try TypeDetector.detect(.html("<p>Selected words</p>"))
        #expect(d.type == .text)
    }
}
