import Foundation
import GRDB

/// One line of the sync log. `old` is the version that lost, in full.
public struct SyncLogEntry: Codable, Sendable, Equatable {
    public enum Action: String, Codable, Sendable {
        case create, update, delete
        /// This Mac's version won over a different one in the bucket.
        case keepLocal = "keep_local"
        case combineTags = "combine_tags"
        case kind
    }
    public var time: Date
    public var action: Action
    public var id: String
    public var title: String
    public var reason: String
    public var old: Item?
    public var oldTags: [String]?
}

public struct MergeReport: Sendable, Equatable {
    public var entries: [SyncLogEntry] = []
    public var unchanged = 0
    /// Items the bucket doesn't have yet.
    public var localOnly = 0
    /// This Mac's database was changed by the merge.
    public var localChanged = false
    /// This Mac has something the bucket lacks → upload.
    public var remoteOutdated = false
    /// Files referenced by items taken from the bucket.
    public var neededFiles: Set<String> = []
    /// Files of items deleted here (removed if nothing else uses them).
    public var releasedFiles: Set<String> = []

    public func count(_ action: SyncLogEntry.Action) -> Int { entries.count { $0.action == action } }
}

/// Merges a downloaded library into the local one, item by item (by UUID).
/// The later of `updated_at` / `trashed_at` wins; a permanent delete wins
/// unless the other side was edited after it.
public enum LibraryMerger {
    static func time(_ item: Item) -> Date { max(item.updatedAt, item.trashedAt ?? .distantPast) }

    static func files(of item: Item) -> [String] {
        [item.blobHash, item.meta[LinkPreviewProcessor.previewBlobKey]?.stringValue].compactMap { $0 }
    }

    /// Runs inside the caller's transaction on `db`. `combineTags`: also keep
    /// user tags from the losing side (first sync only: tag changes made
    /// before schema v4 left no date).
    public static func merge(remote: Database, into db: Database, combineTags: Bool, now: Date) throws -> MergeReport {
        var report = MergeReport()
        let localDeleted = try deletions(db), remoteDeleted = try deletions(remote)
        try mergeKinds(remote: remote, into: db, localDeleted: localDeleted, remoteDeleted: remoteDeleted, now: now, report: &report)
        let kindIDs = Set(try String.fetchAll(db, sql: "SELECT id FROM custom_types"))

        // Read after the kinds: merging them can rewrite items.
        let locals = Dictionary(uniqueKeysWithValues: try Item.fetchAll(db).map { ($0.id, $0) })
        let remotes = Dictionary(uniqueKeysWithValues: try Item.fetchAll(remote).map { ($0.id, $0) })

        func log(_ action: SyncLogEntry.Action, _ item: Item, _ reason: String, old: Item? = nil, oldTags: [ItemTag]? = nil) {
            report.entries.append(SyncLogEntry(time: now, action: action, id: item.id, title: item.title, reason: reason,
                                               old: old, oldTags: oldTags?.map(\.name)))
        }

        for (id, theirs) in remotes.sorted(by: { $0.value.createdAt < $1.value.createdAt }) {
            guard let ours = locals[id] else {
                if let deleted = localDeleted[id], deleted >= time(theirs) {
                    report.remoteOutdated = true // our delete still has to reach the bucket
                    continue
                }
                log(.create, theirs, localDeleted[id] == nil ? "missing on this Mac" : "edited on the other Mac after it was deleted here")
                try take(theirs, from: remote, into: db, exists: false, kindIDs: kindIDs, now: now, report: &report)
                continue
            }
            let ourTags = try ItemRepository.tags(for: id, in: db)
            let theirTags = try ItemRepository.tags(for: id, in: remote)
            let ourTime = time(ours), theirTime = time(theirs)
            let winner: Item, losingTags: [ItemTag]
            if theirTime > ourTime {
                log(.update, theirs, "bucket is newer (\(stamp(theirTime)) > \(stamp(ourTime)))", old: ours, oldTags: ourTags)
                try take(theirs, from: remote, into: db, exists: true, kindIDs: kindIDs, now: now, report: &report)
                (winner, losingTags) = (theirs, ourTags)
            } else {
                if ourTime > theirTime {
                    log(.keepLocal, ours, "this Mac is newer (\(stamp(ourTime)) > \(stamp(theirTime)))", old: theirs, oldTags: theirTags)
                    report.remoteOutdated = true
                } else {
                    report.unchanged += 1
                }
                (winner, losingTags) = (ours, theirTags)
            }
            guard combineTags else { continue }
            let skip = Set(TagMerger.suppressedTags(of: winner)
                + (try ItemRepository.tags(for: id, in: db)).map { $0.name.lowercased() })
            let added = losingTags.filter { $0.source == .user && !skip.contains($0.name.lowercased()) }
            guard !added.isEmpty else { continue }
            for tag in added { try ItemRepository.attachTag(tag.name, to: id, source: .user, in: db) }
            log(.combineTags, winner, "added " + added.map(\.name).joined(separator: ", "))
            report.localChanged = true
            report.remoteOutdated = true
        }

        for (id, ours) in locals where remotes[id] == nil {
            guard let deleted = remoteDeleted[id], deleted >= time(ours) else {
                report.localOnly += 1
                report.remoteOutdated = true
                continue
            }
            log(.delete, ours, "deleted on the other Mac at \(stamp(deleted))", old: ours, oldTags: try ItemRepository.tags(for: id, in: db))
            try ours.delete(db)
            report.releasedFiles.formUnion(files(of: ours))
            report.localChanged = true
        }

        try mergeDeletions(localDeleted, remoteDeleted, in: db, report: &report)
        return report
    }

    // MARK: - Items

    /// Copies an item with its tags, jobs and embedding.
    private static func take(_ item: Item, from remote: Database, into db: Database, exists: Bool,
                             kindIDs: Set<String>, now: Date, report: inout MergeReport) throws {
        var item = item
        if let kind = item.customTypeID, !kindIDs.contains(kind) { // kind deleted here
            item.customTypeID = nil
            item.fieldValues = [:]
        }
        if exists {
            try item.update(db)
            // `update` leaves out a nil kind.
            if item.customTypeID == nil {
                try db.execute(sql: "UPDATE items SET custom_type_id = NULL WHERE id = ?", arguments: [item.id])
            }
            try db.execute(sql: "DELETE FROM item_tags WHERE item_id = ?", arguments: [item.id])
            try db.execute(sql: "DELETE FROM enrichment_queue WHERE item_id = ?", arguments: [item.id])
        } else {
            try item.insert(db)
        }
        for tag in try ItemRepository.tags(for: item.id, in: remote) {
            try ItemRepository.attachTag(tag.name, to: item.id, source: tag.source, in: db)
        }
        for var job in try EnrichmentQueue.jobs(for: item.id, in: remote) {
            job.id = nil // numbered separately on each Mac
            if job.status == .running { job.status = .pending }
            try job.insert(db)
        }
        if let embedding = try VectorStore.embedding(forItem: item.id, in: remote) {
            try VectorStore.upsert(embedding, forItem: item.id, in: db)
        } else {
            try EnrichmentQueue.enqueue(itemID: item.id, kind: .embedding, now: now, in: db)
        }
        report.neededFiles.formUnion(files(of: item))
        report.localChanged = true
    }

    // MARK: - Delete records

    private static func deletions(_ db: Database) throws -> [String: Date] {
        let rows = try Row.fetchAll(db, sql: "SELECT id, deleted_at FROM deleted_items")
        return Dictionary(uniqueKeysWithValues: rows.map { ($0["id"] as String, $0["deleted_at"] as Date) })
    }

    /// Keeps a record for everything that no longer exists, with the original
    /// date (the triggers wrote "now" for deletes applied by this merge).
    private static func mergeDeletions(_ ours: [String: Date], _ theirs: [String: Date], in db: Database, report: inout MergeReport) throws {
        for (id, date) in ours where theirs[id].map({ $0 < date }) ?? true {
            let alive = try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM items WHERE id = ?) OR EXISTS(SELECT 1 FROM custom_types WHERE id = ?)
                """, arguments: [id, id]) ?? false
            if !alive { report.remoteOutdated = true }
        }
        for (id, date) in theirs {
            let final = max(date, ours[id] ?? .distantPast)
            guard ours[id] != final else { continue }
            try db.execute(sql: """
                INSERT OR REPLACE INTO deleted_items(id, entity, deleted_at)
                SELECT ?, CASE WHEN EXISTS(SELECT 1 FROM deleted_items WHERE id = ? AND entity = 'kind') THEN 'kind' ELSE 'item' END, ?
                 WHERE NOT EXISTS(SELECT 1 FROM items WHERE id = ?) AND NOT EXISTS(SELECT 1 FROM custom_types WHERE id = ?)
                """, arguments: [id, id, final, id, id])
            if db.changesCount > 0 { report.localChanged = true }
        }
    }

    // MARK: - Kinds

    private static func mergeKinds(remote: Database, into db: Database, localDeleted: [String: Date], remoteDeleted: [String: Date],
                                   now: Date, report: inout MergeReport) throws {
        func changed(_ kind: CustomType, in db: Database) throws -> Date {
            try Date.fetchOne(db, sql: "SELECT updated_at FROM custom_types WHERE id = ?", arguments: [kind.id]) ?? kind.createdAt
        }
        func log(_ kind: CustomType, _ reason: String) {
            report.entries.append(SyncLogEntry(time: now, action: .kind, id: kind.id, title: kind.name, reason: reason))
        }
        func setDate(_ date: Date, _ id: String) throws {
            try db.execute(sql: "UPDATE custom_types SET updated_at = ? WHERE id = ?", arguments: [date, id])
        }
        func named(_ name: String) throws -> CustomType? {
            try CustomType.filter(sql: "name = ? COLLATE NOCASE", arguments: [name]).fetchOne(db)
        }

        let remoteKinds = try CustomType.fetchAll(remote)
        for theirs in remoteKinds {
            let theirDate = try changed(theirs, in: remote)
            if let ours = try CustomType.fetchOne(db, key: theirs.id) {
                let ourDate = try changed(ours, in: db)
                if ourDate > theirDate { report.remoteOutdated = true }
                guard theirDate > ourDate else { continue }
                var merged = theirs
                if let clash = try named(theirs.name), clash.id != theirs.id { merged.name = ours.name }
                try merged.update(db)
                try setDate(theirDate, theirs.id)
                try dropFields(Set(ours.fields.map(\.id)).subtracting(theirs.fields.map(\.id)), kind: theirs.id, in: db)
                let old = ours.name + " [" + ours.fields.map(\.name).joined(separator: ", ") + "]"
                log(merged, "updated from the bucket; was \(old)")
                report.localChanged = true
            } else if let deleted = localDeleted[theirs.id], deleted >= theirDate {
                report.remoteOutdated = true
            } else if let ours = try named(theirs.name) {
                try unify(ours, with: theirs, date: max(try changed(ours, in: db), theirDate), in: db, report: &report)
                log(theirs, "same name on both Macs: combined into one kind")
                report.localChanged = true
            } else {
                try theirs.insert(db)
                try setDate(theirDate, theirs.id)
                log(theirs, "missing on this Mac")
                report.localChanged = true
            }
        }
        let remoteIDs = Set(remoteKinds.map(\.id))
        for ours in try CustomType.fetchAll(db) where !remoteIDs.contains(ours.id) {
            guard let deleted = remoteDeleted[ours.id], deleted >= (try changed(ours, in: db)) else {
                report.remoteOutdated = true
                continue
            }
            try dropFields(nil, kind: ours.id, in: db)
            try ours.delete(db)
            log(ours, "deleted on the other Mac; its items stay")
            report.localChanged = true
        }
    }

    /// Removes values of `fields` (nil = all) from a kind's items.
    private static func dropFields(_ fields: Set<String>?, kind: String, in db: Database) throws {
        if let fields, fields.isEmpty { return }
        for var item in try Item.filter(Item.Columns.customTypeID == kind).fetchAll(db) {
            item.fieldValues = fields.map { gone in item.fieldValues.filter { !gone.contains($0.key) } } ?? [:]
            try item.update(db)
        }
    }

    /// Same kind created separately on both Macs: ours takes over the bucket's
    /// ids. Fields match by name; ours that the bucket lacks are added.
    private static func unify(_ ours: CustomType, with theirs: CustomType, date: Date, in db: Database, report: inout MergeReport) throws {
        var merged = theirs
        var fieldIDs: [String: String] = [:]
        for field in ours.fields {
            if let match = theirs.fields.first(where: { $0.name.compare(field.name, options: .caseInsensitive) == .orderedSame && $0.kind == field.kind }) {
                fieldIDs[field.id] = match.id
            } else {
                merged.fields.append(field)
                report.remoteOutdated = true
            }
        }
        let items = try Item.filter(Item.Columns.customTypeID == ours.id).fetchAll(db)
        try ours.delete(db)
        try db.execute(sql: "DELETE FROM deleted_items WHERE id = ?", arguments: [ours.id]) // replaced, not deleted
        try merged.insert(db)
        // Later than the bucket's when fields were added, so they reach the other Mac.
        let final = merged.fields.count > theirs.fields.count ? date.addingTimeInterval(0.001) : date
        try db.execute(sql: "UPDATE custom_types SET updated_at = ? WHERE id = ?", arguments: [final, merged.id])
        for var item in items {
            item.customTypeID = merged.id
            item.fieldValues = Dictionary(item.fieldValues.map { (fieldIDs[$0.key] ?? $0.key, $0.value) }, uniquingKeysWith: { a, _ in a })
            try item.update(db)
        }
    }

    private static func stamp(_ date: Date) -> String {
        date.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: true))
    }
}
