import Foundation
import GRDB

/// One item, kind or delete as it is stored in the live database, under the
/// item's own UUID. The UUID is made once, by the device that saved the item.
public struct LiveRecord: Codable, Sendable, Equatable {
    /// Time of the last edit (or of the delete), in ms. Newest wins.
    public var version: Int64
    public var deleted: Bool
    /// `LivePayload` as JSON text: Firebase drops empty lists and forbids
    /// some characters in keys, so it never sees the structure.
    public var payload: String
    /// Server time of the write; nil until written.
    public var at: Int64?

    enum CodingKeys: String, CodingKey { case version = "v", deleted = "d", payload = "p", at }

    public init(version: Int64, deleted: Bool = false, payload: String, at: Int64? = nil) {
        self.version = version
        self.deleted = deleted
        self.payload = payload
        self.at = at
    }

    static func ms(_ date: Date) -> Int64 { Int64((date.timeIntervalSince1970 * 1000).rounded()) }

    var stamp: LiveStamp { LiveStamp(version: version, deleted: deleted) }
}

/// Which state of an item a device has. A delete wins over an edit made at
/// the same moment, as in `LibraryMerger`.
struct LiveStamp: Codable, Sendable, Equatable, Comparable {
    var version: Int64
    var deleted = false
    /// Only to tell a restore from an edit in the log; not compared.
    var trashed = false

    static func == (a: Self, b: Self) -> Bool { a.version == b.version && a.deleted == b.deleted }
    static func < (a: Self, b: Self) -> Bool { a.version != b.version ? a.version < b.version : !a.deleted && b.deleted }
}

struct LivePayload: Codable, Sendable {
    var item: Item?
    var tags: [ItemTag] = []
    /// Unfinished work travels too, so every device ends up with OCR, tags…
    var jobs: [EnrichmentJob] = []
    /// Names in the bucket (`<hash>.<ext>`) of the item's files.
    var files: [String] = []
    /// The kind itself, or the kind of `item` (never arrives after its item).
    var kind: CustomType?
    var kindUpdatedAt: Date?
    /// `item` or `kind`, for a delete.
    var deletedEntity: String?
    var deletedAt: Date?
    /// Set on arrival from the record's key; not sent.
    var deletedID: String?

    // Dates travel as the text SQLite holds, so they compare equal there.
    func json() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var c = encoder.singleValueContainer()
            try c.encode(String.fromDatabaseValue(date.databaseValue) ?? "")
        }
        return String(decoding: try encoder.encode(self), as: UTF8.self)
    }

    init() {}

    init(json: String) throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let c = try decoder.singleValueContainer()
            guard let date = Date.fromDatabaseValue(try c.decode(String.self).databaseValue) else {
                throw DecodingError.dataCorruptedError(in: c, debugDescription: "not a date")
            }
            return date
        }
        self = try decoder.decode(LivePayload.self, from: Data(json.utf8))
    }
}

/// One line of the shared change log: who did what, when. No item text.
public struct LiveLogEntry: Codable, Sendable, Equatable {
    public enum Action: String, Codable, Sendable {
        case add, edit, trash, restore, delete
        /// An edit that lost to a newer one; its text is in the device's `sync/log.jsonl`.
        case conflictLost = "conflict_lost"
    }
    public var action: Action
    public var item: String
    public var title: String
    public var device: String
    public var time: Int64

    /// Sorts by time; the same version logged twice is one entry.
    var key: String { "\(time)_\(item)" }
}

/// Everything one push changes, written at once.
public struct LiveWrite: Sendable {
    public var records: [String: LiveRecord] = [:]
    public var log: [String: LiveLogEntry] = [:]
    /// hash → name of files now in the bucket.
    public var files: [String: String] = [:]
    public init(records: [String: LiveRecord] = [:]) { self.records = records }
}

/// The live database.
public protocol LiveStore: Sendable {
    /// First element: every record written since `since` (server ms; may be
    /// empty). Then each change as it happens. Ends by throwing.
    func changes(since: Int64) -> AsyncThrowingStream<[String: LiveRecord], any Error>
    func write(_ write: LiveWrite) async throws
    /// hash → name of the files in the bucket, so nobody has to list it.
    func fileNames() async throws -> [String: String]
    func pruneLog(before ms: Int64) async throws
}
