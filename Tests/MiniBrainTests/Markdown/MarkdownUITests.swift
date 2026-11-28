import AppKit
import Foundation
import SwiftUI
import Testing
import UniformTypeIdentifiers
@testable import MiniBrainCore
@testable import MiniBrainUI

@Suite struct MarkdownParserTests {
    @Test func parsesBlocks() {
        let blocks = MarkdownBlock.parse("""
        # Title
        Intro line one
        continues here.

        ## Sub
        - apple
          - nested
        1. first
        - [ ] todo
        - [x] done

        > quoted
        > more

        ---
        ```swift
        let x = 1
        # not a heading
        ```
        | A | B |
        |---|---|
        | 1 | 2 |
        """)
        #expect(blocks == [
            .heading(level: 1, text: "Title"),
            .paragraph("Intro line one continues here."),
            .heading(level: 2, text: "Sub"),
            .listItem(ordered: nil, checked: nil, indent: 0, text: "apple"),
            .listItem(ordered: nil, checked: nil, indent: 1, text: "nested"),
            .listItem(ordered: 1, checked: nil, indent: 0, text: "first"),
            .listItem(ordered: nil, checked: false, indent: 0, text: "todo"),
            .listItem(ordered: nil, checked: true, indent: 0, text: "done"),
            .quote("quoted more"),
            .rule,
            .code(language: "swift", text: "let x = 1\n# not a heading"),
            .table([["A", "B"], ["1", "2"]]),
        ])
    }

    @Test func hashWithoutSpaceIsNotAHeadingAndUnclosedFenceStillRenders() {
        #expect(MarkdownBlock.parse("#hashtag") == [.paragraph("#hashtag")])
        #expect(MarkdownBlock.parse("```\ncode") == [.code(language: nil, text: "code")])
    }

    @Test func inlineStylingAndPlainText() {
        let attributed = MarkdownBlock.inline("**bold** and [link](https://example.com)")
        #expect(String(attributed.characters) == "bold and link")
        #expect(attributed.runs.contains { $0.link == URL(string: "https://example.com") })
        #expect(MarkdownBlock.plainText("# Hi\n\n- [x] **done**\n\nSome `code`.") == "Hi\n☑ done\nSome code.")
    }
}

@Suite @MainActor struct MarkdownUITests {
    let source = "# Notes\n\nHello **world**.\n"

    @Test func copyPutsMarkdownSourceOnClipboardAndOpenWritesAnMDFile() throws {
        let env = try TestEnv()
        let capture = CaptureService(database: env.db, blobs: env.blobs, clock: env.clock)
        let item = try capture.capture(CapturePayload(markdown: source, suggestedName: "notes.md"))
        let ws = FakeWorkspace(), pb = FakePasteboardWriter()
        let actions = ItemActions(workspace: ws, pasteboard: pb, blobs: env.blobs, repository: env.repo)
        #expect(try actions.copy(item))
        #expect(pb.strings[.string] == source)
        #expect(actions.canOpen(item))
        #expect(actions.open(item))
        let opened = try #require(ws.opened.first)
        #expect(opened.pathExtension == "md")
        #expect(try String(contentsOf: opened, encoding: .utf8) == source)
    }

    @Test func droppedMDFileBecomesMarkdownPayload() async throws {
        let tmp = try TempDir()
        let file = tmp.url.appendingPathComponent("plan.md")
        try source.write(to: file, atomically: true, encoding: .utf8)
        let provider = NSItemProvider(contentsOf: file)!
        let payload = try await ItemProviderMapper.payload(from: [provider])
        #expect(payload.markdown == source)
    }

    @Test func kindNamesAndSidebarRow() {
        #expect(ItemType.markdown.displayName == "Markdown")              // sidebar label
        #expect(ItemType.markdown.singularName == "MD")
        #expect(ItemType.sidebarOrder.prefix(5) == [.text, .link, .image, .markdown, .pdf]) // Markdown above PDFs
        #expect(Set(ItemType.sidebarOrder) == Set(ItemType.allCases))      // no kind missing
    }

    @Test func viewModelSavesMarkdown() async throws {
        let env = try TestEnv()
        let capture = CaptureService(database: env.db, blobs: env.blobs, clock: env.clock)
        let item = try capture.capture(CapturePayload(markdown: source))
        let vm = LibraryViewModel(search: SearchService(database: env.db), repository: env.repo, clock: env.clock)
        vm.itemEditor = ItemEditor(database: env.db, blobs: env.blobs, clock: env.clock)
        await vm.performSearch()
        try vm.saveMarkdown("# Notes\n\nEdited.", for: item.id)
        #expect(try env.repo.fetch(item.id)?.content == "# Notes\n\nEdited.")
        #expect(vm.results.first?.item.content == "# Notes\n\nEdited.")
    }

    @Test func previewAndCardRender() {
        let host = NSHostingView(rootView: VStack {
            MarkdownView(source: "# T\n\n- [x] a\n\n```\nb\n```\n| x | y |\n|--|--|\n| 1 | 2 |")
            MarkdownView(source: source, compact: true)
        }.frame(width: 400))
        host.layoutSubtreeIfNeeded()
        #expect(host.fittingSize.height > 50)
    }
}

/// Finder drags don't always arrive as `public.file-url`: the file can come
/// as a `public.url` file URL, or as typed Markdown/plain-text data.
@Suite @MainActor struct MarkdownDropShapesTests {
    let source = "# Dropped\n\nfrom Finder"

    func file() throws -> (TempDir, URL) {
        let tmp = try TempDir()
        let url = tmp.url.appendingPathComponent("finder.md")
        try source.write(to: url, atomically: true, encoding: .utf8)
        return (tmp, url)
    }

    @Test func fileURLDeliveredAsPublicURL() async throws {
        let (tmp, url) = try file()
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: UTType.url.identifier, visibility: .all) { done in
            done(url.dataRepresentation, nil); return nil
        }
        let payload = try await ItemProviderMapper.payload(from: [provider])
        #expect(payload.markdown == source)
        #expect(payload.suggestedName == "finder.md")
        _ = tmp
    }

    @Test func markdownDataWithoutAnyURL() async throws {
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: "net.daringfireball.markdown", visibility: .all) { [source] done in
            done(Data(source.utf8), nil); return nil
        }
        provider.suggestedName = "notes.md"
        let payload = try await ItemProviderMapper.payload(from: [provider])
        #expect(payload.markdown == source)
    }

    @Test func plainTextLoadedAsDataStillWorks() async throws {
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: UTType.plainText.identifier, visibility: .all) { done in
            done(Data("hello there".utf8), nil); return nil
        }
        let payload = try await ItemProviderMapper.payload(from: [provider])
        #expect(payload.plainText == "hello there")
    }

    @Test func csvDeliveredAsPublicURLStillImportsAsCSV() async throws {
        let tmp = try TempDir()
        let csv = tmp.url.appendingPathComponent("rows.csv")
        try "title\nA\n".write(to: csv, atomically: true, encoding: .utf8)
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: UTType.url.identifier, visibility: .all) { done in
            done(csv.dataRepresentation, nil); return nil
        }
        #expect(await ItemProviderMapper.csvFileURL([provider])?.lastPathComponent == "rows.csv")
    }

    @Test func mdFileWithoutExtensionButMarkdownTypeIsMarkdown() throws {
        let tmp = try TempDir()
        let url = tmp.url.appendingPathComponent("README.md")
        try source.write(to: url, atomically: true, encoding: .utf8)
        // A file-reference URL (file:///.file/id=…) has no usable extension.
        let reference = try #require((url as NSURL).fileReferenceURL())
        #expect(try FilePayloadReader.payload(forFile: reference).markdown == source)
    }
}
