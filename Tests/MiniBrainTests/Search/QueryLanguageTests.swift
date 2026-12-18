import Foundation
import Testing
@testable import MiniBrainCore

/// Search page query language: field conditions, and/or/not, parentheses,
/// dates in many formats, kinds, tags, custom fields.
@Suite struct DateParserTests {
    // Fixed "now": 2026-11-15 10:00 UTC.
    let now = Date(timeIntervalSince1970: 1_794_736_800)
    func parser(dayFirst: Bool = true) -> DateParser {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        return DateParser(calendar: cal, dayFirst: dayFirst, now: { [now] in now })
    }
    func day(_ s: String) -> String { ISO8601DateFormatter().string(from: parser().range(s)!.start).prefix(10).description }

    @Test(arguments: ["2026-11-02", "2026/11/02", "2026.11.02", "2-Nov-2026", "2 Nov 2026", "02 nov 2026",
                      "2 November 2026", "2 November, 2026", "Nov 2 2026", "November 2, 2026", "nov-2-2026",
                      "02/11/2026", "2.11.2026", "2-11-26", "2026 Nov 2", "20261102"])
    func everyFormatIsTheSameDay(_ text: String) {
        #expect(day(text) == "2026-11-02", "\(text)")
    }

    @Test func numericOrderFollowsLocaleUnlessObvious() {
        let us = parser(dayFirst: false)
        #expect(ISO8601DateFormatter().string(from: us.range("02/11/2026")!.start).hasPrefix("2026-02-11"))
        #expect(ISO8601DateFormatter().string(from: us.range("25/11/2026")!.start).hasPrefix("2026-11-25")) // 25 can't be a month
    }

    @Test func rangesAndRelativeDates() {
        let p = parser()
        let f = ISO8601DateFormatter()
        func span(_ s: String) -> String { let r = p.range(s)!; return f.string(from: r.start).prefix(10) + ".." + f.string(from: r.end).prefix(10) }
        #expect(span("Nov 2026") == "2026-11-01..2026-12-01")
        #expect(span("2026-11") == "2026-11-01..2026-12-01")
        #expect(span("2026") == "2026-01-01..2027-01-01")
        #expect(span("2 Nov") == "2026-11-02..2026-11-03")       // this year
        #expect(span("today") == "2026-11-15..2026-11-16")
        #expect(span("yesterday") == "2026-11-14..2026-11-15")
        #expect(span("3 days ago") == "2026-11-12..2026-11-13")
        #expect(span("last month") == "2026-10-01..2026-11-01")
        #expect(span("this year") == "2026-01-01..2027-01-01")
    }

    @Test(arguments: ["2026-13-01", "2026-02-30", "31/02/2026", "hello", "Nov 32 2026", ""])
    func nonsenseIsRejected(_ text: String) {
        #expect(parser().range(text) == nil, "\(text)")
    }
}

@Suite struct QueryLanguageTests {
    let utcParser: QueryParser
    init() {
        utcParser = QueryParser(timeZone: TimeZone(identifier: "UTC")!, customTypeExists: { $0.lowercased() == "products" },
                                customFieldExists: { ["price", "buy link"].contains($0.lowercased()) }, dayFirst: true)
    }
    func parse(_ s: String) throws -> SearchQuery { try utcParser.parse(s) }
    func expr(_ s: String) throws -> QueryExpr {
        let q = try parse(s)
        guard q.terms.isEmpty, q.filters.count == 1, case .expression(let e) = q.filters[0] else {
            Issue.record("not a single expression: \(q)"); return .and([])
        }
        return e
    }

    @Test func classicSyntaxIsUnchanged() throws {
        let q = try parse(#"walnut "mid century" kind:image tag:"living room" meta.price<500"#)
        #expect(q.terms == [.word("walnut"), .phrase("mid century")])
        #expect(q.filters == [.type(.image), .tag("living room"), .meta(key: "price", op: .lt, value: .number(500))])
    }

    @Test func fieldConditions() throws {
        #expect(try expr(#"title contains "walnut desk""#) == .field(.init(.title, .contains, .text("walnut desk"))))
        #expect(try expr(#"url startswith "https://github""#) == .field(.init(.url, .startsWith, .text("https://github"))))
        #expect(try expr("note starts with todo") == .field(.init(.note, .startsWith, .text("todo"))))
        #expect(try expr("title endswith draft") == .field(.init(.title, .endsWith, .text("draft"))))
        #expect(try expr("title not contains draft") == .field(.init(.title, .notContains, .text("draft"))))
        #expect(try expr("tag == design") == .field(.init(.tag, .eq, .text("design"))))
        #expect(try expr("tag is not design") == .field(.init(.tag, .ne, .text("design"))))
        #expect(try expr(#"kind == "Images""#) == .field(.init(.kind, .eq, .kind(.image))))
        #expect(try expr("kind != pdf") == .field(.init(.kind, .ne, .kind(.pdf))))
        #expect(try expr("kind == products") == .field(.init(.kind, .eq, .customKind("products"))))
        #expect(try expr("Price > 300") == .field(.init(.custom("Price"), .gt, .number(300))))
        #expect(try expr(#""Buy Link" contains amazon"#) == .field(.init(.custom("Buy Link"), .contains, .text("amazon"))))
        #expect(try parse("meta.host == github.com").filters == [.meta(key: "host", op: .eq, value: .string("github.com"))])
        #expect(try expr("meta.host contains github") == .field(.init(.meta("host"), .contains, .text("github"))))
    }

    @Test func booleanLogicAndGrouping() throws {
        let a = QueryExpr.field(.init(.title, .contains, .text("a")))
        let b = QueryExpr.field(.init(.tag, .eq, .text("b")))
        let c = QueryExpr.field(.init(.kind, .eq, .kind(.link)))
        #expect(try parse("title contains a and tag == b").filters == [.expression(a), .expression(b)])
        #expect(try expr("(title contains a and tag == b) or kind == link") == .or([.and([a, b]), c]))
        #expect(try expr("title contains a or tag == b or kind == link") == .or([a, b, c]))
        #expect(try expr("not kind == link") == .not(c))
        #expect(try parse("title contains a && !(tag == b || kind == link)").filters == [.expression(a), .expression(.not(.or([b, c])))])
        #expect(try expr("kind in (images, pdfs)") == .or([.field(.init(.kind, .eq, .kind(.image))), .field(.init(.kind, .eq, .kind(.pdf)))]))
        #expect(try expr("kind not in (link)") == .not(.field(.init(.kind, .eq, .kind(.link)))))
    }

    @Test func datesWithOperatorsAndBareWords() throws {
        func range(_ e: QueryExpr) -> (FieldOperator, String)? {
            guard case .field(let p) = e, case .dates(let r) = p.value else { return nil }
            return (p.op, ISO8601DateFormatter().string(from: r.start).prefix(10).description)
        }
        #expect(range(try expr("after >= 2-Nov-2026"))! == (.ge, "2026-11-02"))
        #expect(range(try expr("before <= 2 Nov 2026"))! == (.le, "2026-11-02"))
        #expect(range(try expr("created == November 2, 2026"))! == (.eq, "2026-11-02"))
        #expect(range(try expr("after 2 Nov 2026"))! == (.ge, "2026-11-02"))
        #expect(range(try expr(#"created >= "Nov 2026""#))! == (.ge, "2026-11-01"))
        // A date followed by more conditions.
        let q = try parse("after >= 2 Nov 2026 and kind == pdf")
        #expect(q.filters.count == 2)
    }

    @Test func helpfulErrors() {
        #expect(throws: MiniBrainError.invalidQuery("unknown field 'titel' — did you mean title? Fields: \(QueryParser.fieldNames), or a field of your kinds.")) {
            try parse("titel contains x")
        }
        #expect(throws: MiniBrainError.self) { try parse("kind == gadgets") }       // unknown kind
        #expect(throws: MiniBrainError.self) { try parse("created >= someday") }    // bad date
        #expect(throws: MiniBrainError.self) { try parse("kind contains x") }       // wrong operator
        #expect(throws: MiniBrainError.self) { try parse("created contains 2026") }
    }

    @Test func plainTextStaysPlainText() throws {
        #expect(try parse("what it contains").terms.map(\.text) == ["what", "it", "contains"])
        #expect(try parse("e=mc2").terms == [.word("e=mc2")])  // glued "=" is text, not a condition
        #expect(try parse("salt and pepper").terms.map(\.text) == ["salt", "pepper"])
        #expect(try parse("https://example.com/a?b=c").filters.isEmpty)
    }
}

@Suite struct QueryLanguageSearchTests {
    func setup() throws -> (TestEnv, SearchService, [String: Item]) {
        let env = try TestEnv()
        let types = CustomTypeRepository(database: env.db, clock: env.clock)
        let products = try types.create(name: "Products", fields: [FieldDefinition(name: "Price", kind: .text)])
        let day = 86_400.0
        let base = Date(timeIntervalSince1970: 1_793_577_600) // 2026-11-02 00:00 UTC
        var items: [String: Item] = [:]
        items["desk"] = try env.makeItem(.link, title: "Walnut Desk", url: "https://github.com/desk", createdAt: base)
        items["lamp"] = try env.makeItem(.image, title: "Brass Lamp", note: "todo: buy", createdAt: base.addingTimeInterval(day))
        items["paper"] = try env.makeItem(.pdf, title: "Desk research paper", createdAt: base.addingTimeInterval(-day))
        items["sofa"] = try env.makeItem(.image, title: "Sofa 50% off", createdAt: base.addingTimeInterval(5 * day))
        try env.repo.attachTag("design", to: items["desk"]!.id)
        try env.repo.attachTag("lighting", to: items["lamp"]!.id)
        _ = try types.assign(items["sofa"]!.id, to: products.id)
        _ = try types.setFieldValues([products.fields[0].id: "349"], for: items["sofa"]!.id)
        let parser = QueryParser(timeZone: TimeZone(identifier: "UTC")!, customTypeExists: { types.exists(named: $0) },
                                 customFieldExists: { $0.lowercased() == "price" }, dayFirst: true)
        return (env, SearchService(database: env.db, parser: parser), items)
    }

    func titles(_ s: SearchService, _ q: String) throws -> Set<String> { Set(try s.search(q).map(\.item.title)) }

    @Test func endToEnd() throws {
        let (_, s, _) = try setup()
        #expect(try titles(s, #"title contains "desk""#) == ["Walnut Desk", "Desk research paper"])
        #expect(try titles(s, #"title startswith "desk""#) == ["Desk research paper"])
        #expect(try titles(s, #"url startswith "https://github""#) == ["Walnut Desk"])
        #expect(try titles(s, #"title contains "50%""#) == ["Sofa 50% off"])          // % is literal
        #expect(try titles(s, #"title startswith "_""#).isEmpty)                    // _ is literal
        #expect(try titles(s, "title contains desk and kind == link") == ["Walnut Desk"])
        #expect(try titles(s, "(title contains desk and kind == pdf) or tag == lighting") == ["Desk research paper", "Brass Lamp"])
        #expect(try titles(s, #"kind == "Images""#) == ["Brass Lamp"])               // Products item isn't an Image
        #expect(try titles(s, "kind == products") == ["Sofa 50% off"])
        #expect(try titles(s, "kind in (images, pdfs)") == ["Brass Lamp", "Desk research paper"])
        #expect(try titles(s, "not tag == design and kind == link").isEmpty)
        #expect(try titles(s, "after >= 2-Nov-2026 and before <= 3 Nov 2026") == ["Walnut Desk", "Brass Lamp"])
        #expect(try titles(s, "after > 2 Nov 2026 and before < 7 Nov 2026") == ["Brass Lamp"])
        #expect(try titles(s, "created == 2026-11-01") == ["Desk research paper"])
        #expect(try titles(s, "created == Nov 2026") == ["Walnut Desk", "Brass Lamp", "Desk research paper", "Sofa 50% off"])
        #expect(try titles(s, "Price > 300") == ["Sofa 50% off"])
        #expect(try titles(s, "Price < 300").isEmpty)
        #expect(try titles(s, "note startswith todo") == ["Brass Lamp"])
        #expect(try titles(s, "text contains buy") == ["Brass Lamp"])               // any text field
        #expect(try titles(s, "walnut or brass") == ["Walnut Desk", "Brass Lamp"])  // free words with or
        #expect(try titles(s, "desk kind:pdf") == ["Desk research paper"])          // classic still works
    }
}

@Suite struct ClassicKeyWithSpaceTests {
    @Test func spaceAfterColonStillReadsTheValue() throws {
        let p = QueryParser(timeZone: TimeZone(identifier: "UTC")!, dayFirst: true)
        let q = try p.parse("after:2-Nov-2026 and before: 3-Nov-2026")
        let f = ISO8601DateFormatter()
        guard q.filters.count == 2, case .after(let a) = q.filters[0], case .before(let b) = q.filters[1] else {
            Issue.record("\(q)"); return
        }
        #expect(f.string(from: a).hasPrefix("2026-11-02") && f.string(from: b).hasPrefix("2026-11-03"))
        #expect(q.terms.isEmpty)
        #expect(try p.parse("before: 3 Nov 2026").filters.count == 1)   // multi-word date
        #expect(try p.parse("tag: design").filters == [.tag("design")])
    }
}
