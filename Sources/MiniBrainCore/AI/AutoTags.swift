import Foundation
import GRDB

/// Scores how well each tag describes an item: tag → probability (0…1).
public protocol TagScoring: Sendable {
    func scores(for text: String, tags: [String]) async throws -> [String: Double]
}

/// Pass 1 (on device): picks candidate tags for an item from the tags of
/// similar items (vector neighbours) plus tag names close to the item.
/// Only tags already in the library are candidates: nothing is invented.
public struct AutoTagCandidates: Sendable {
    /// raven-1 accepts at most 10 questions per request.
    public static let maxCandidates = 10
    static let neighbours = 25

    public let database: AppDatabase
    public let embedder: (any Embedder)?
    let names: TagNameEmbeddings

    public init(database: AppDatabase, embedder: (any Embedder)?) {
        self.init(database: database, embedder: embedder, names: TagNameEmbeddings())
    }

    init(database: AppDatabase, embedder: (any Embedder)?, names: TagNameEmbeddings) {
        self.database = database
        self.embedder = embedder
        self.names = names
    }

    public func candidates(for item: Item) async throws -> [String] {
        let itemID = item.id
        let snapshot = try await database.writer.read { db -> Snapshot in
            guard let vector = try VectorStore.embedding(forItem: itemID, in: db) else {
                throw MiniBrainError.enrichmentFailed("auto tags: embedding not ready for \(itemID)")
            }
            let near = try VectorStore.nearest(to: vector, k: Self.neighbours + 1, in: db).filter { $0.itemID != itemID }
            let ids = near.map(\.itemID)
            var tagsByItem: [String: [ItemTag]] = [:]
            var live = Set<String>()
            if !ids.isEmpty {
                let marks = Array(repeating: "?", count: ids.count).joined(separator: ",")
                live = Set(try String.fetchAll(db, sql: "SELECT id FROM items WHERE trashed_at IS NULL AND id IN (\(marks))",
                                               arguments: StatementArguments(ids)))
                for row in try Row.fetchAll(db, sql: """
                    SELECT it.item_id AS item_id, t.name AS name, it.source AS source
                      FROM item_tags it JOIN tags t ON t.id = it.tag_id WHERE it.item_id IN (\(marks))
                    """, arguments: StatementArguments(ids)) {
                    tagsByItem[row["item_id"], default: []].append(ItemTag(name: row["name"], source: row["source"]))
                }
            }
            let library = try String.fetchAll(db, sql: """
                SELECT DISTINCT t.name FROM tags t
                  JOIN item_tags it ON it.tag_id = t.id JOIN items i ON i.id = it.item_id
                 WHERE i.trashed_at IS NULL
                """)
            let fresh = try Item.fetchOne(db, key: itemID) ?? item
            let skip = Set(TagMerger.suppressedTags(of: fresh)
                           + (try ItemRepository.tags(for: itemID, in: db)).map { $0.name.lowercased() })
            return Snapshot(vector: vector, neighbours: near.filter { live.contains($0.itemID) },
                            tagsByItem: tagsByItem, library: library, skip: skip)
        }

        // Neighbour vote (70%): similarity-weighted share of neighbours with the tag.
        // AI-guessed tags count half, so earlier guesses don't snowball.
        var score: [String: Double] = [:]
        let sims = snapshot.neighbours.map { (id: $0.itemID, sim: max(0, 1 - $0.distance)) }
        let total = sims.reduce(0) { $0 + $1.sim }
        if total > 0 {
            for n in sims {
                for tag in snapshot.tagsByItem[n.id] ?? [] {
                    score[tag.name.lowercased(), default: 0] += 0.7 * n.sim * (tag.source == .ai ? 0.5 : 1) / total
                }
            }
        }
        // Name closeness (30%): lets rarely used tags compete.
        if let embedder {
            for name in snapshot.library {
                guard let v = await names.vector(for: name, embedder: embedder), v.count == snapshot.vector.count else { continue }
                score[name.lowercased(), default: 0] += 0.3 * Double(max(0, 1 - VectorMath.cosineDistance(v, snapshot.vector)))
            }
        }
        return score
            .filter { $0.value > 0 && !snapshot.skip.contains($0.key) }
            .sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
            .prefix(Self.maxCandidates)
            .map(\.key)
    }

    private struct Snapshot: Sendable {
        let vector: [Float]
        let neighbours: [VectorStore.Neighbor]
        let tagsByItem: [String: [ItemTag]]
        let library: [String]
        let skip: Set<String>
    }
}

/// Cache of tag-name embeddings (tags are few and rarely change).
actor TagNameEmbeddings {
    private var cache: [String: [Float]] = [:]

    func vector(for name: String, embedder: any Embedder) async -> [Float]? {
        let key = name.lowercased()
        if let v = cache[key] { return v }
        guard let v = try? await embedder.embed(name) else { return nil }
        cache[key] = v
        return v
    }
}

/// `auto_tags` job. Pass 1 picks candidates locally, pass 2 asks the
/// decision model for a probability per candidate; only tags above
/// `threshold` are added (at most `maxTags`). No scores are stored.
/// Runs in the background queue: capture never waits for it.
public struct AutoTagProcessor: EnrichmentProcessor {
    public let kind = EnrichmentKind.autoTags
    public static let threshold = 0.8
    public static let maxTags = 5
    /// Items with less text than this are not sent.
    public static let minTextLength = 20

    public let candidates: AutoTagCandidates
    public let scorer: any TagScoring
    public let isEnabled: @Sendable () -> Bool
    private let log: Log

    public init(database: AppDatabase, scorer: any TagScoring, embedder: (any Embedder)?,
                isEnabled: @escaping @Sendable () -> Bool = { true }, log: Log = .shared) {
        self.candidates = AutoTagCandidates(database: database, embedder: embedder)
        self.scorer = scorer
        self.isEnabled = isEnabled
        self.log = log
    }

    /// What the decision model reads about the item.
    public static func text(for item: Item) -> String {
        var lines = ["Kind: \(item.type.rawValue)"]
        if !item.title.isEmpty { lines.append("Title: \(item.title)") }
        if let url = item.url, !url.isEmpty { lines.append("URL: \(url)") }
        if !item.note.isEmpty { lines.append("Note: \(item.note.prefix(1000))") }
        for (k, v) in item.fieldValues.sorted(by: { $0.key < $1.key }) where !v.isEmpty { lines.append("\(k): \(v.prefix(200))") }
        if !item.content.isEmpty { lines.append("Content: \(item.content.prefix(3000))") }
        return lines.joined(separator: "\n")
    }

    public func process(_ item: Item, context: EnrichmentContext) async throws -> EnrichmentResult {
        guard isEnabled() else { return .empty }
        let substance = [item.title, item.note, item.content, item.url ?? ""].joined().trimmingCharacters(in: .whitespacesAndNewlines)
        guard substance.count >= Self.minTextLength else { return .empty }
        let tags = try await candidates.candidates(for: item)
        guard !tags.isEmpty else { return .empty }
        let scores = try await scorer.scores(for: Self.text(for: item), tags: tags)
        let picked = scores.filter { $0.value > Self.threshold }
            .sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
            .prefix(Self.maxTags)
            .map(\.key)
        log.info("auto tags item=\(item.id) candidates=\(tags.count) added=\(picked)", "enrichment")
        return EnrichmentResult(autoTags: picked)
    }
}

/// Pass 2: OpenRouter's decisions endpoint (default `langchain/raven-1:free`).
/// One request per item, one yes/no question per candidate tag.
public struct OpenRouterDecisionScorer: TagScoring {
    public static let defaultModel = "langchain/raven-1:free"
    public static let endpoint = URL(string: "https://openrouter.ai/api/v1/decisions")!
    public static var defaultKeyFile: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/openrouter/api-key")
    }

    public let model: String
    public let apiKey: @Sendable () -> String?
    let pacer: RequestPacer

    /// `minInterval` keeps a backfill under the free tier's rate limit.
    public init(model: String = Self.defaultModel, minInterval: TimeInterval = 3,
                apiKey: @escaping @Sendable () -> String? = { Self.loadKey() }) {
        self.model = model
        self.apiKey = apiKey
        self.pacer = RequestPacer(minInterval: minInterval)
    }

    /// `OPENROUTER_API_KEY`, else `~/.config/openrouter/api-key`.
    public static func loadKey(file: URL = defaultKeyFile) -> String? {
        let raw = ProcessInfo.processInfo.environment["OPENROUTER_API_KEY"]
            ?? (try? String(contentsOf: file, encoding: .utf8))
        let key = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return key.isEmpty ? nil : key
    }

    static func requestBody(model: String, text: String, tags: [String]) throws -> Data {
        var questions: [String: [String: String]] = [:]
        for (i, tag) in tags.enumerated() {
            questions["t\(i)"] = [
                "type": "predicate",
                "instructions": "Does the tag \"\(tag)\" accurately describe this saved item? "
                    + "Answer yes only if the item is clearly about \"\(tag)\".",
            ]
        }
        let body: [String: Any] = [
            "model": model,
            "state": [["role": "user", "content": text]],
            "questions": questions,
        ]
        return try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
    }

    static func parse(_ data: Data, tags: [String]) throws -> [String: Double] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw MiniBrainError.invalidModelOutput("decisions: not JSON")
        }
        if let error = json["error"] as? [String: Any] {
            throw MiniBrainError.enrichmentFailed("decisions: \(error["code"] ?? "?") \(error["message"] ?? "")")
        }
        guard let answers = json["answers"] as? [String: Any] else {
            throw MiniBrainError.invalidModelOutput("decisions: no answers")
        }
        var out: [String: Double] = [:]
        for (i, tag) in tags.enumerated() {
            let answer = answers["t\(i)"] as? [String: Any]
            out[tag] = (answer?["noul"] as? NSNumber)?.doubleValue ?? 0
        }
        return out
    }

    public func scores(for text: String, tags: [String]) async throws -> [String: Double] {
        guard let key = apiKey() else { throw MiniBrainError.modelUnavailable("OpenRouter API key missing") }
        await pacer.wait()
        var request = URLRequest(url: Self.endpoint, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try Self.requestBody(model: model, text: text, tags: tags)
        let (data, _) = try await URLSession.shared.data(for: request)
        return try Self.parse(data, tags: tags)
    }
}

/// Spaces requests at least `minInterval` apart.
actor RequestPacer {
    let minInterval: TimeInterval
    private var last: Date?

    init(minInterval: TimeInterval) { self.minInterval = minInterval }

    func wait() async {
        if let last {
            let gap = minInterval - Date().timeIntervalSince(last)
            if gap > 0 { try? await Task.sleep(nanoseconds: UInt64(gap * 1_000_000_000)) }
        }
        last = Date()
    }
}
