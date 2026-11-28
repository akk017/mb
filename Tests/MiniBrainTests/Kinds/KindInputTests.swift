import Foundation
import Testing
@testable import MiniBrainCore

/// API / CSV: `kind` is the name (old `type` still works); a kind's Link
/// field is the item URL.
@Suite struct KindInputTests {
    func setup() throws -> (TestEnv, ItemInputService, CustomTypeRepository, CustomType) {
        let env = try TestEnv()
        let types = CustomTypeRepository(database: env.db, clock: env.clock)
        let products = try types.create(name: "Products", fields: [
            FieldDefinition(name: "Link", kind: .webLink),
            FieldDefinition(name: "Source", kind: .text),
            FieldDefinition(name: "Buy Link", kind: .webLink),
        ])
        let capture = CaptureService(database: env.db, blobs: env.blobs, clock: env.clock)
        return (env, ItemInputService(capture: capture, repository: env.repo, customTypes: types), types, products)
    }

    @Test func kindKeyAndOldTypeKeyBothWork() throws {
        let (_, service, _, products) = try setup()
        let a = try service.save(service.prepare(["kind": "Products", "title": "A"]))
        let b = try service.save(service.prepare(["type": "products", "title": "B"]))
        #expect(a.customTypeID == products.id && b.customTypeID == products.id)
    }

    @Test func builtInKindNameMeansNoCustomKind() throws {
        let (_, service, _, _) = try setup()
        let item = try service.save(service.prepare(["kind": "text", "text": "hello"]))
        #expect(item.customTypeID == nil)
        #expect(throws: ItemInputError.self) { try service.prepare(["kind": "Gadgets", "title": "x"]) }
    }

    @Test func linkFieldBecomesTheURL() throws {
        let (_, service, _, products) = try setup()
        let item = try service.save(service.prepare([
            "kind": "Products", "title": "Kindle", "fields": ["Link": "amazon.com/dp/X", "Buy Link": "shop.com/x", "Source": "ad"],
        ]))
        #expect(item.url == "https://amazon.com/dp/X")
        #expect(item.fieldValues[products.urlField!.id] == nil)
        #expect(item.fieldValues.count == 2) // Buy Link + Source stay fields
    }

    @Test func urlAndLinkMustAgree() throws {
        let (_, service, _, _) = try setup()
        _ = try service.prepare(["kind": "Products", "url": "https://a.com", "fields": ["Link": "a.com"]]) // same
        #expect(throws: ItemInputError.self) {
            try service.prepare(["kind": "Products", "url": "https://a.com", "fields": ["Link": "b.com"]])
        }
    }

    @Test func csvKindColumnAndLinkColumn() throws {
        let (env, service, types, products) = try setup()
        let csv = """
        title,kind,Link,Source
        Kindle,Products,amazon.com/dp/X,ad
        Note,text,,
        """
        let report = try CSVImporter(items: service).importCSV(csv, options: .init())
        #expect(report.errors.isEmpty)
        #expect(report.imported.count == 2)
        let kindle = try #require(try env.repo.fetchAll().first { $0.title == "Kindle" })
        #expect(kindle.customTypeID == products.id)
        #expect(kindle.url == "https://amazon.com/dp/X")
        let note = try #require(try env.repo.fetchAll().first { $0.title == "Note" })
        #expect(note.customTypeID == nil)
        _ = types
    }

    @Test func exportUsesKindColumnAndNoSeparateLinkColumn() throws {
        let (env, service, types, products) = try setup()
        let item = try service.save(service.prepare(["kind": "Products", "title": "Kindle", "url": "amazon.com/dp/X",
                                                      "fields": ["Source": "ad"]]))
        let plain = try service.save(service.prepare(["text": "plain words"]))
        let csv = try CSVExporter(repository: env.repo, customTypes: types, blobs: env.blobs).export([item, plain], type: products)
        let rows = CSV.parse(csv)
        #expect(rows[0].contains("kind") && !rows[0].contains("type") && !rows[0].contains("Link"))
        #expect(rows[0].contains("Source") && rows[0].contains("Buy Link"))
        let kind = rows[0].firstIndex(of: "kind")!, url = rows[0].firstIndex(of: "url")!
        #expect(rows[1][kind] == "Products" && rows[1][url] == "https://amazon.com/dp/X")
        #expect(rows[2][kind] == "text")
    }

    @Test func oldExportWithTypeColumnStillImports() throws {
        let (env, service, _, products) = try setup()
        let csv = """
        title,kind,url,type
        Kindle,link,https://amazon.com/dp/X,Products
        """
        let report = try CSVImporter(items: service).importCSV(csv, options: .init())
        #expect(report.errors.isEmpty)
        #expect(try env.repo.fetchAll().first?.customTypeID == products.id)
    }
}
