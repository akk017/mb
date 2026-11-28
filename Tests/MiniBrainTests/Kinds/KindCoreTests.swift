import Foundation
import GRDB
import Testing
@testable import MiniBrainCore

/// Custom types are shown as Kinds; a type's Link/URL/Website field is the
/// item's URL (one value). Merging existing data must not lose anything
/// except a Link that duplicates a URL the item already has.
@Suite struct URLFieldTests {
    func type(_ fields: [FieldDefinition]) -> CustomType {
        CustomType(name: "Products", fields: fields, createdAt: Date())
    }

    @Test(arguments: ["Link", "link", " URL ", "Website"])
    func urlFieldIsAWebLinkNamedLinkURLOrWebsite(_ name: String) {
        #expect(type([FieldDefinition(name: name, kind: .webLink)]).urlField?.name == name)
    }

    @Test func otherLinkFieldsAndNonLinkKindsAreNotTheURLField() {
        #expect(type([FieldDefinition(name: "Buy Link", kind: .webLink)]).urlField == nil)
        #expect(type([FieldDefinition(name: "Link", kind: .text)]).urlField == nil)
    }

    @Test func newItemsDoNotCopyTheURLIntoTheURLField() {
        let t = type([FieldDefinition(name: "Link", kind: .webLink), FieldDefinition(name: "Buy Link", kind: .webLink)])
        let item = Item(type: .link, title: "x", url: "https://example.com", createdAt: Date())
        #expect(t.prefilledValues(for: item).isEmpty)
    }
}

@Suite struct URLFieldStorageTests {
    func setup() throws -> (TestEnv, CustomTypeRepository, CustomType, FieldDefinition, FieldDefinition) {
        let env = try TestEnv()
        let types = CustomTypeRepository(database: env.db, clock: env.clock)
        let link = FieldDefinition(name: "Link", kind: .webLink)
        let source = FieldDefinition(name: "Source", kind: .text)
        let t = try types.create(name: "Products", fields: [link, source])
        return (env, types, t, link, source)
    }

    @Test func settingTheLinkFieldSetsTheItemURL() throws {
        let (env, types, t, link, source) = try setup()
        let item = try env.makeItem(.image, title: "shot")
        _ = try types.assign(item.id, to: t.id)
        let saved = try types.setFieldValues([link.id: "amazon.com/dp/B09", source.id: "store"], for: item.id)
        #expect(saved.url == "https://amazon.com/dp/B09")
        #expect(saved.fieldValues[link.id] == nil) // stored once, on the item
        #expect(saved.fieldValues[source.id] == "store")
    }

    @Test func invalidLinkIsRejectedAndNothingChanges() throws {
        let (env, types, t, link, _) = try setup()
        let item = try env.makeItem(.image, title: "shot")
        _ = try types.assign(item.id, to: t.id)
        #expect(throws: ItemEditError.self) { try types.setFieldValues([link.id: "hello world"], for: item.id) }
        #expect(try env.repo.fetch(item.id)?.url == nil)
    }
}

@Suite struct URLFieldMergeTests {
    func setup() throws -> (TestEnv, CustomTypeRepository, CustomType, FieldDefinition) {
        let env = try TestEnv()
        let types = CustomTypeRepository(database: env.db, clock: env.clock)
        let link = FieldDefinition(name: "Link", kind: .webLink)
        let t = try types.create(name: "Products", fields: [link, FieldDefinition(name: "Source", kind: .text)])
        return (env, types, t, link)
    }

    /// Writes field values the old way (bypassing the new URL handling).
    func legacy(_ env: TestEnv, _ item: Item, typeID: String, values: [String: String], url: String? = nil) throws {
        try env.write { db in
            var row = try Item.fetchOne(db, key: item.id)!
            row.customTypeID = typeID
            row.fieldValues = values
            row.url = url
            try row.update(db)
        }
    }

    @Test func linkOnlyMovesIntoURL() throws {
        let (env, types, t, link) = try setup()
        let item = try env.makeItem(.image, title: "a")
        try legacy(env, item, typeID: t.id, values: [link.id: "example.com/a"])
        #expect(try types.needsURLFieldMerge())
        let report = try types.mergeURLFields()
        let after = try #require(try env.repo.fetch(item.id))
        #expect(after.url == "https://example.com/a")
        #expect(after.fieldValues[link.id] == nil)
        #expect(report.moved == 1 && report.droppedDuplicates.isEmpty)
        #expect(try !types.needsURLFieldMerge())
    }

    @Test func urlOnlyIsKept() throws {
        let (env, types, t, _) = try setup()
        let item = try env.makeItem(.link, title: "b", url: "https://kept.com")
        try legacy(env, item, typeID: t.id, values: [:], url: "https://kept.com")
        let report = try types.mergeURLFields()
        #expect(try env.repo.fetch(item.id)?.url == "https://kept.com")
        #expect(report.moved == 0)
    }

    @Test func bothPresentKeepsURLAndDeletesLinkButReportsIt() throws {
        let (env, types, t, link) = try setup()
        let item = try env.makeItem(.link, title: "c", url: "https://url.com")
        try legacy(env, item, typeID: t.id, values: [link.id: "https://link.com"], url: "https://url.com")
        let report = try types.mergeURLFields()
        let after = try #require(try env.repo.fetch(item.id))
        #expect(after.url == "https://url.com")
        #expect(after.fieldValues[link.id] == nil)
        #expect(report.droppedDuplicates.count == 1)
        #expect(report.droppedDuplicates.first?.value == "https://link.com")
    }

    @Test func unparseableLinkGoesToNoteInsteadOfBeingLost() throws {
        let (env, types, t, link) = try setup()
        let item = try env.makeItem(.image, title: "d", note: "my note")
        try legacy(env, item, typeID: t.id, values: [link.id: "not a url"])
        let report = try types.mergeURLFields()
        let after = try #require(try env.repo.fetch(item.id))
        #expect(after.url == nil)
        #expect(after.note == "my note\nLink: not a url")
        #expect(after.fieldValues[link.id] == nil)
        #expect(report.movedToNote == 1)
    }

    @Test func otherFieldsAndUntypedItemsAreUntouched() throws {
        let (env, types, t, link) = try setup()
        let source = t.fields[1]
        let item = try env.makeItem(.image, title: "e")
        try legacy(env, item, typeID: t.id, values: [link.id: "example.com", source.id: "kept"])
        let plain = try env.makeItem(.text, title: "plain")
        try types.mergeURLFields()
        #expect(try env.repo.fetch(item.id)?.fieldValues[source.id] == "kept")
        #expect(try env.repo.fetch(plain.id) == plain)
    }

    @Test func backupCopiesTheWholeDatabase() throws {
        let tmp = try TempDir()
        let db = try AppDatabase.openSingleFile(at: tmp.url.appendingPathComponent("brain.db"))
        let item = try ItemRepository(database: db).insert(Item(type: .text, title: "precious", createdAt: Date()))
        let backup = try db.backup(toDirectory: tmp.url.appendingPathComponent("backups"), label: "before-kinds")
        #expect(backup.lastPathComponent.hasPrefix("brain-before-kinds-"))
        let copy = try AppDatabase.openSingleFile(at: backup)
        #expect(try ItemRepository(database: copy).fetch(item.id)?.title == "precious")
    }
}

@Suite struct KindSearchTests {
    @Test func builtInKindExcludesItemsThatHaveACustomKind() throws {
        let env = try TestEnv()
        let types = CustomTypeRepository(database: env.db, clock: env.clock)
        let products = try types.create(name: "Products")
        let plainImage = try env.makeItem(.image, title: "photo")
        let productImage = try env.makeItem(.image, title: "screenshot")
        _ = try types.assign(productImage.id, to: products.id)
        let search = SearchService(database: env.db, parser: QueryParser(customTypeExists: { types.exists(named: $0) }))
        #expect(try search.search("type:image").map(\.id) == [plainImage.id])
        #expect(try search.search("kind:image").map(\.id) == [plainImage.id])
        #expect(try search.search("kind:products").map(\.id) == [productImage.id])
        #expect(try search.search("type:products").map(\.id) == [productImage.id])
    }
}

@Suite struct KindMigrationTests {
    @Test func backsUpThenMergesAndIsANoOpAfterwards() throws {
        let tmp = try TempDir()
        let db = try AppDatabase.openSingleFile(at: tmp.url.appendingPathComponent("brain.db"))
        let types = CustomTypeRepository(database: db)
        let link = FieldDefinition(name: "Link", kind: .webLink)
        let t = try types.create(name: "Products", fields: [link])
        let repo = ItemRepository(database: db)
        var item = try repo.insert(Item(type: .image, title: "shot", createdAt: Date()))
        try db.writer.write { d in
            item.customTypeID = t.id
            item.fieldValues = [link.id: "example.com/p"]
            try item.update(d)
        }
        let backups = tmp.url.appendingPathComponent("backups")
        guard case .merged(let report, let backup) = KindMigration.run(database: db, customTypes: types, backupDirectory: backups) else {
            Issue.record("expected a merge"); return
        }
        #expect(report.moved == 1)
        #expect(try repo.fetch(item.id)?.url == "https://example.com/p")
        // The backup still has the original Link value.
        let old = try AppDatabase.openSingleFile(at: backup)
        #expect(try ItemRepository(database: old).fetch(item.id)?.fieldValues[link.id] == "example.com/p")
        #expect(KindMigration.run(database: db, customTypes: types, backupDirectory: backups) == .notNeeded)
    }

    @Test func noBackupNoMerge() throws {
        let env = try TestEnv()
        let types = CustomTypeRepository(database: env.db, clock: env.clock)
        let link = FieldDefinition(name: "Link", kind: .webLink)
        let t = try types.create(name: "Products", fields: [link])
        let item = try env.makeItem(.image, title: "shot")
        try env.write { d in
            var row = try Item.fetchOne(d, key: item.id)!
            row.customTypeID = t.id
            row.fieldValues = [link.id: "example.com/p"]
            try row.update(d)
        }
        let blocker = env.tmp.url.appendingPathComponent("not-a-dir")
        try Data("x".utf8).write(to: blocker) // a file where the backup folder should go
        let outcome = KindMigration.run(database: env.db, customTypes: types, backupDirectory: blocker)
        guard case .skipped = outcome else { Issue.record("expected skip, got \(outcome)"); return }
        #expect(try env.repo.fetch(item.id)?.fieldValues[link.id] == "example.com/p") // untouched
    }
}
