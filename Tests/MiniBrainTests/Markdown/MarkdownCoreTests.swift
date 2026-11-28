import Foundation
import Testing
@testable import MiniBrainCore

/// Built-in kind MD: .md files (and API/CSV markdown) become editable,
/// searchable Markdown items.
@Suite struct MarkdownCoreTests {
    let sample = """
    # Release notes

    Some **bold** text and a [link](https://example.com).

    - one
    - two
    """

    @Test func mdFilesReadAsMarkdown() throws {
        let tmp = try TempDir()
        for name in ["notes.md", "README.markdown", "x.mdown"] {
            let url = tmp.url.appendingPathComponent(name)
            try sample.write(to: url, atomically: true, encoding: .utf8)
            let payload = try FilePayloadReader.payload(forFile: url)
            #expect(payload.markdown == sample)
            #expect(payload.suggestedName == name)
        }
        let txt = tmp.url.appendingPathComponent("plain.txt")
        try "hello".write(to: txt, atomically: true, encoding: .utf8)
        #expect(try FilePayloadReader.payload(forFile: txt).markdown == nil)
    }

    @Test func detectorTitlesFromFirstHeadingElseFileName() throws {
        let d = try TypeDetector.detect(CapturePayload(markdown: sample, suggestedName: "notes.md"))
        #expect(d.type == .markdown)
        #expect(d.title == "Release notes")
        #expect(d.content == sample)
        let noHeading = try TypeDetector.detect(CapturePayload(markdown: "just text", suggestedName: "todo.md"))
        #expect(noHeading.title == "todo")
        #expect(throws: MiniBrainError.self) { try TypeDetector.detect(CapturePayload(markdown: "  \n")) }
    }

    @Test func captureStoresContentAndQueuesTextJobs() throws {
        let env = try TestEnv()
        let capture = CaptureService(database: env.db, blobs: env.blobs, clock: env.clock)
        let item = try capture.capture(CapturePayload(markdown: sample, suggestedName: "notes.md"))
        #expect(item.type == .markdown)
        #expect(item.blobHash == nil)
        #expect(EnrichmentKind.kinds(for: .markdown) == EnrichmentKind.kinds(for: .text))
        let search = SearchService(database: env.db)
        #expect(try search.search("bold").map(\.id) == [item.id])
        #expect(try search.search("kind:md").map(\.id) == [item.id])
        #expect(try search.search("kind:markdown").map(\.id) == [item.id])
        #expect(try search.search("kind:text").isEmpty)
    }

    @Test func editingContentUpdatesSearch() throws {
        let env = try TestEnv()
        let capture = CaptureService(database: env.db, blobs: env.blobs, clock: env.clock)
        let item = try capture.capture(CapturePayload(markdown: sample))
        let editor = ItemEditor(database: env.db, blobs: env.blobs, clock: env.clock)
        let edited = try editor.setMarkdown("# Release notes\n\nNow with **walnut**.", for: item.id)
        #expect(edited.content.contains("walnut"))
        let search = SearchService(database: env.db)
        #expect(try search.search("walnut").map(\.id) == [item.id])
        #expect(try search.search("bold").isEmpty)
        // Only Markdown items take Markdown edits.
        let text = try capture.capture(.plainText("plain"))
        #expect(throws: ItemEditError.self) { try editor.setMarkdown("x", for: text.id) }
    }

    @Test func apiAndCSVCreateMarkdown() throws {
        let env = try TestEnv()
        let capture = CaptureService(database: env.db, blobs: env.blobs, clock: env.clock)
        let types = CustomTypeRepository(database: env.db, clock: env.clock)
        let service = ItemInputService(capture: capture, repository: env.repo, customTypes: types)
        let item = try service.save(service.prepare(["markdown": sample, "tags": ["docs"]]))
        #expect(item.type == .markdown && item.title == "Release notes")

        let csv = try CSVExporter(repository: env.repo, customTypes: types, blobs: env.blobs).export([item], type: nil)
        let fresh = try TestEnv()
        let freshService = ItemInputService(capture: CaptureService(database: fresh.db, blobs: fresh.blobs, clock: fresh.clock),
                                            repository: fresh.repo, customTypes: CustomTypeRepository(database: fresh.db))
        let report = try CSVImporter(items: freshService).importCSV(csv, options: .init())
        #expect(report.errors.isEmpty, "\(report.errors)")
        let back = try #require(try fresh.repo.fetchAll().first)
        #expect(back.type == .markdown)
        #expect(back.content == sample)
    }
}
