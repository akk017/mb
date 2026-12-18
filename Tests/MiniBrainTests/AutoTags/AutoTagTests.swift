import Foundation
import GRDB
import Testing
@testable import MiniBrainCore

/// Records calls; returns fixed probabilities per tag (missing = 0).
final class FakeTagScorer: TagScoring, @unchecked Sendable {
    private let lock = NSLock()
    var probabilities: [String: Double]
    var error: Error?
    private(set) var calls: [(text: String, tags: [String])] = []

    init(_ probabilities: [String: Double] = [:], error: Error? = nil) {
        self.probabilities = probabilities
        self.error = error
    }

    func scores(for text: String, tags: [String]) async throws -> [String: Double] {
        lock.withLock { calls.append((text, tags)) }
        if let error { throw error }
        return Dictionary(uniqueKeysWithValues: tags.map { ($0, probabilities[$0] ?? 0) })
    }
}

private let embedder = FakeEmbedder()

/// Item with tags and a stored embedding.
private func seed(_ env: TestEnv, title: String, content: String = "", tags: [(String, TagSource)] = []) async throws -> Item {
    let item = try env.makeItem(title: title, content: content)
    for (tag, source) in tags { try env.repo.attachTag(tag, to: item.id, source: source) }
    let vector = try await embedder.embed(EmbeddingProcessor.text(for: item, tags: []))
    try env.write { db in try VectorStore.upsert(vector, forItem: item.id, in: db) }
    return item
}

private func processor(_ env: TestEnv, _ scorer: FakeTagScorer, enabled: Bool = true) -> AutoTagProcessor {
    AutoTagProcessor(database: env.db, scorer: scorer, embedder: embedder, isEnabled: { enabled })
}

private func run(_ env: TestEnv, _ p: AutoTagProcessor, _ item: Item) async throws -> EnrichmentResult {
    try await p.process(item, context: EnrichmentContext(blobs: env.blobs, tags: try env.repo.tags(for: item.id)))
}

@Suite("Auto tags")
struct AutoTagTests {
    // MARK: Pass 1 — local candidates

    @Test func candidatesComeFromSimilarItemsTags() async throws {
        let env = try TestEnv()
        _ = try await seed(env, title: "Invoice from Acme", content: "invoice total due payment", tags: [("finance", .user)])
        _ = try await seed(env, title: "Invoice March", content: "invoice payment due", tags: [("finance", .user), ("bills", .user)])
        _ = try await seed(env, title: "Hiking trip", content: "mountain trail boots", tags: [("outdoors", .user)])
        let target = try await seed(env, title: "Invoice April", content: "invoice payment total")

        let candidates = try await AutoTagCandidates(database: env.db, embedder: embedder).candidates(for: target)
        #expect(candidates.first == "finance")
        #expect(candidates.contains("bills"))
    }

    @Test func candidatesSkipTagsAlreadyOnItemSuppressedAndTrashedNeighbours() async throws {
        let env = try TestEnv()
        let trashed = try await seed(env, title: "Invoice old", content: "invoice payment", tags: [("archive", .user)])
        try env.repo.trash(trashed.id)
        _ = try await seed(env, title: "Invoice", content: "invoice payment", tags: [("finance", .user), ("bills", .user)])
        var target = try await seed(env, title: "Invoice new", content: "invoice payment", tags: [("finance", .user)])
        target.meta[TagMerger.suppressedKey] = .array([.string("bills")])
        try env.write { db in try target.update(db) }

        let candidates = try await AutoTagCandidates(database: env.db, embedder: embedder).candidates(for: target)
        #expect(!candidates.contains("finance"))
        #expect(!candidates.contains("bills"))
        #expect(!candidates.contains("archive"))
    }

    @Test func candidatesAreCapped() async throws {
        let env = try TestEnv()
        let many = (0..<30).map { ("tag\($0)", TagSource.user) }
        _ = try await seed(env, title: "Invoice", content: "invoice payment", tags: many)
        let target = try await seed(env, title: "Invoice two", content: "invoice payment")
        let candidates = try await AutoTagCandidates(database: env.db, embedder: embedder).candidates(for: target)
        #expect(candidates.count == AutoTagCandidates.maxCandidates)
    }

    // MARK: Pass 2 — decision scores

    @Test func onlyTagsAboveEightyPercentAreAdded() async throws {
        let env = try TestEnv()
        _ = try await seed(env, title: "Invoice", content: "invoice payment due", tags: [("finance", .user), ("bills", .user), ("work", .user)])
        let target = try await seed(env, title: "Invoice April", content: "invoice payment total due")
        let scorer = FakeTagScorer(["finance": 0.95, "bills": 0.80, "work": 0.3])

        let result = try await run(env, processor(env, scorer), target)
        #expect(result.autoTags == ["finance"])
        #expect(scorer.calls.count == 1)
    }

    @Test func atMostFiveTagsBestFirst() async throws {
        let env = try TestEnv()
        let names = (0..<8).map { "t\($0)" }
        _ = try await seed(env, title: "Invoice", content: "invoice payment", tags: names.map { ($0, .user) })
        let target = try await seed(env, title: "Invoice two", content: "invoice payment due")
        let scorer = FakeTagScorer(Dictionary(uniqueKeysWithValues: names.enumerated().map { ($1, 0.81 + Double($0) * 0.02) }))

        let result = try await run(env, processor(env, scorer), target)
        #expect(result.autoTags == ["t7", "t6", "t5", "t4", "t3"])
    }

    @Test func autoTagsAreSavedWithAutoSource() async throws {
        let env = try TestEnv()
        _ = try await seed(env, title: "Invoice", content: "invoice payment", tags: [("finance", .user)])
        let target = try await seed(env, title: "Invoice two", content: "invoice payment due")
        let worker = EnrichmentWorker(database: env.db, blobs: env.blobs, clock: env.clock,
                                      processors: [processor(env, FakeTagScorer(["finance": 0.9]))])
        try env.write { db in try EnrichmentQueue.enqueue(itemID: target.id, kind: .autoTags, now: env.clock.now, in: db) }
        #expect(await worker.runPending() == 1)
        #expect(try env.repo.tags(for: target.id) == [ItemTag(name: "finance", source: .auto)])
    }

    @Test func autoNeverDowngradesUserOrAITags() throws {
        let env = try TestEnv()
        let item = try env.makeItem()
        try env.repo.attachTag("finance", to: item.id, source: .user)
        try env.repo.attachTag("bills", to: item.id, source: .ai)
        try env.write { db in try TagMerger.applyAutoTags(["finance", "bills", "new"], to: item.id, in: db) }
        #expect(try env.repo.tags(for: item.id) == [
            ItemTag(name: "bills", source: .ai), ItemTag(name: "finance", source: .user), ItemTag(name: "new", source: .auto),
        ])
    }

    @Test func removedAutoTagNeverComesBack() throws {
        let env = try TestEnv()
        let item = try env.makeItem()
        try env.write { db in try TagMerger.applyAutoTags(["finance"], to: item.id, in: db) }
        try env.repo.userRemoveTag("finance", from: item.id)
        try env.write { db in try TagMerger.applyAutoTags(["finance"], to: item.id, in: db) }
        #expect(try env.repo.tags(for: item.id).isEmpty)
    }

    @Test func keepingAnAutoTagMakesItAUserTag() throws {
        let env = try TestEnv()
        let item = try env.makeItem()
        try env.write { db in try TagMerger.applyAutoTags(["finance"], to: item.id, in: db) }
        try env.repo.userAddTag("finance", to: item.id)
        #expect(try env.repo.tags(for: item.id) == [ItemTag(name: "finance", source: .user)])
    }

    // MARK: Skips and failures

    @Test func disabledDoesNothing() async throws {
        let env = try TestEnv()
        _ = try await seed(env, title: "Invoice", content: "invoice payment", tags: [("finance", .user)])
        let target = try await seed(env, title: "Invoice two", content: "invoice payment due")
        let scorer = FakeTagScorer(["finance": 0.99])
        let result = try await run(env, processor(env, scorer, enabled: false), target)
        #expect(result.autoTags.isEmpty)
        #expect(scorer.calls.isEmpty)
    }

    @Test func shortItemsAreNotSent() async throws {
        let env = try TestEnv()
        _ = try await seed(env, title: "Invoice", content: "invoice payment", tags: [("finance", .user)])
        let target = try await seed(env, title: "hi")
        let scorer = FakeTagScorer(["finance": 0.99])
        let result = try await run(env, processor(env, scorer), target)
        #expect(result.autoTags.isEmpty)
        #expect(scorer.calls.isEmpty)
    }

    @Test func noCandidatesMeansNoRequest() async throws {
        let env = try TestEnv()
        let target = try await seed(env, title: "Invoice April", content: "invoice payment total due")
        let scorer = FakeTagScorer()
        let result = try await run(env, processor(env, scorer), target)
        #expect(result.autoTags.isEmpty)
        #expect(scorer.calls.isEmpty)
    }

    @Test func missingEmbeddingWaitsForRetry() async throws {
        let env = try TestEnv()
        let target = try env.makeItem(title: "Invoice April", content: "invoice payment total due")
        await #expect(throws: MiniBrainError.self) {
            _ = try await run(env, processor(env, FakeTagScorer()), target)
        }
    }

    @Test func scorerFailureAddsNothingAndRetries() async throws {
        let env = try TestEnv()
        _ = try await seed(env, title: "Invoice", content: "invoice payment", tags: [("finance", .user)])
        let target = try await seed(env, title: "Invoice two", content: "invoice payment due")
        let worker = EnrichmentWorker(
            database: env.db, blobs: env.blobs, clock: env.clock,
            processors: [processor(env, FakeTagScorer(error: MiniBrainError.enrichmentFailed("offline")))])
        try env.write { db in try EnrichmentQueue.enqueue(itemID: target.id, kind: .autoTags, now: env.clock.now, in: db) }
        _ = await worker.runPending()
        #expect(try env.repo.tags(for: target.id).isEmpty)
        #expect(try jobs(env, target.id).first?.status == .pending)
    }

    // MARK: Background, every kind

    @Test func everyKindGetsAutoTagsAfterEmbedding() {
        for type in ItemType.allCases {
            let kinds = EnrichmentKind.kinds(for: type)
            let auto = kinds.firstIndex(of: .autoTags), embed = kinds.firstIndex(of: .embedding)
            #expect(auto != nil && embed != nil && auto! > embed!, "\(type)")
        }
    }

    @Test func otherJobsRunBeforeAutoTags() throws {
        let env = try TestEnv()
        let a = try env.makeItem(), b = try env.makeItem()
        try env.write { db in
            try EnrichmentQueue.enqueue(itemID: a.id, kind: .autoTags, now: env.clock.now, in: db)
            try EnrichmentQueue.enqueue(itemID: b.id, kind: .embedding, now: env.clock.now.addingTimeInterval(1), in: db)
        }
        env.clock.advance(by: 2)
        let next = try env.write { db in try EnrichmentQueue.claimNext(now: env.clock.now, in: db) }
        #expect(next?.kind == .embedding)
    }

    // MARK: raven-1 request / response

    @Test func requestAsksOneYesNoQuestionPerTag() throws {
        let body = try OpenRouterDecisionScorer.requestBody(model: "langchain/raven-1:free", text: "Invoice April", tags: ["finance", "bills"])
        let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(json["model"] as? String == "langchain/raven-1:free")
        let state = try #require(json["state"] as? [[String: String]])
        #expect(state == [["role": "user", "content": "Invoice April"]])
        let questions = try #require(json["questions"] as? [String: [String: String]])
        #expect(questions.count == 2)
        #expect(questions["t0"]?["type"] == "predicate")
        #expect(questions["t0"]?["instructions"]?.contains("\"finance\"") == true)
        #expect(questions["t1"]?["instructions"]?.contains("\"bills\"") == true)
    }

    @Test func responseMapsProbabilitiesBackToTags() throws {
        let response = Data("""
            {"model":"langchain/raven-1-20261208","answers":{
              "t0":{"type":"noul","noul":0.97,"evidence":[]},
              "t1":{"type":"noul","noul":0.12,"evidence":[]}}}
            """.utf8)
        let scores = try OpenRouterDecisionScorer.parse(response, tags: ["finance", "bills"])
        #expect(scores == ["finance": 0.97, "bills": 0.12])
    }

    @Test func errorResponseThrows() {
        let response = Data(#"{"error":{"message":"rate limited","code":429}}"#.utf8)
        #expect(throws: MiniBrainError.self) { try OpenRouterDecisionScorer.parse(response, tags: ["finance"]) }
    }

    @Test func itemTextIncludesTitleNoteURLAndContent() throws {
        let env = try TestEnv()
        let item = try env.makeItem(.link, title: "Acme", note: "my note", content: String(repeating: "x", count: 10_000), url: "https://acme.test")
        let text = AutoTagProcessor.text(for: item)
        #expect(text.contains("Title: Acme"))
        #expect(text.contains("Note: my note"))
        #expect(text.contains("URL: https://acme.test"))
        #expect(text.count < 5000)
    }
}

/// Live call to OpenRouter. Runs only with MINIBRAIN_LIVE_DECISIONS=1 and a key.
@Suite("Auto tags live", .tags(.integration),
       .enabled(if: ProcessInfo.processInfo.environment["MINIBRAIN_LIVE_DECISIONS"] == "1"
                && OpenRouterDecisionScorer.loadKey() != nil))
struct AutoTagLiveTests {
    @Test func ravenScoresRelevantTagHigh() async throws {
        let scores = try await OpenRouterDecisionScorer().scores(
            for: "Kind: text\nTitle: Electricity bill March\nContent: Amount due 1,240 INR by 5 April. Pay online.",
            tags: ["finance", "hiking"])
        #expect(scores["finance", default: 0] > 0.8)
        #expect(scores["hiking", default: 1] < 0.2)
    }
}

@Suite("Auto tags queue")
struct AutoTagQueueTests {
    @Test func candidatesFitRavenQuestionLimit() {
        #expect(AutoTagCandidates.maxCandidates <= 10)
    }

    @Test func newestAutoTagJobRunsFirst() throws {
        let env = try TestEnv()
        let old = try env.makeItem(), new = try env.makeItem()
        try env.write { db in
            try EnrichmentQueue.enqueue(itemID: old.id, kind: .autoTags, now: env.clock.now, in: db)
            try EnrichmentQueue.enqueue(itemID: new.id, kind: .autoTags, now: env.clock.now.addingTimeInterval(1), in: db)
        }
        env.clock.advance(by: 2)
        let next = try env.write { db in try EnrichmentQueue.claimNext(now: env.clock.now, in: db) }
        #expect(next?.itemID == new.id)
    }

    @Test func failedAutoTagJobsAreRearmed() throws {
        let env = try TestEnv()
        let item = try env.makeItem()
        try env.write { db in
            try EnrichmentQueue.enqueue(itemID: item.id, kind: .autoTags, now: env.clock.now, in: db)
            try EnrichmentQueue.enqueue(itemID: item.id, kind: .linkPreview, now: env.clock.now, in: db)
            try db.execute(sql: "UPDATE enrichment_queue SET status = 'failed', attempts = 3")
            #expect(try EnrichmentQueue.rearmFailed(.autoTags, now: env.clock.now, in: db) == 1)
        }
        let byKind = Dictionary(uniqueKeysWithValues: try jobs(env, item.id).map { ($0.kind, $0) })
        #expect(byKind[.autoTags]?.status == .pending)
        #expect(byKind[.autoTags]?.attempts == 0)
        #expect(byKind[.linkPreview]?.status == .failed)
    }
}
