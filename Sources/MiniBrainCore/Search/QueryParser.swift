import Foundation

/// Parses the search syntax. Everything old still works:
///
///     words "quoted phrases" kind:image tag:work tag:"two words"
///     after:2024-01-01 before:2024-12-31 color:red meta.price<100
///
/// plus field conditions and boolean logic:
///
///     title contains "walnut"        url startswith "https://github"
///     note endswith "todo"           tag == design      kind != pdf
///     kind == "Images"               kind in (images, pdfs)
///     after >= 2-Nov-2026            before <= 2 Nov 2026
///     created == today               created >= "3 days ago"
///     Price > 300                    "Buy Link" contains amazon
///     (title contains a and tag == b) or not kind == link
///
/// - `and` / `&&` (or nothing) joins; `or` / `||`; `not` / `!`; parentheses group.
/// - Fields: title, note, content, text (all text), url, tag, kind, color,
///   created, updated, after, before, meta.<key>, or any field of your kinds.
/// - Dates: see `DateParser` (2026-11-02, 2-Nov-2026, Nov 2 2026, 02/11/2026,
///   Nov 2026, today, yesterday, 3 days ago, last week, …).
/// - Unknown `key:value` filters are treated as plain words.
/// - Invalid dates / kinds / fields throw `MiniBrainError.invalidQuery`.
public struct QueryParser: Sendable {
    public var calendar: Calendar
    /// Resolves `kind:<name>` against user-defined custom kinds.
    public var customTypeExists: @Sendable (String) -> Bool
    /// Resolves field names (e.g. "Price") against custom kinds' fields.
    public var customFieldExists: @Sendable (String) -> Bool
    public var dates: DateParser

    public init(timeZone: TimeZone = .current,
                customTypeExists: @escaping @Sendable (String) -> Bool = { _ in false },
                customFieldExists: @escaping @Sendable (String) -> Bool = { _ in false },
                dayFirst: Bool = DateParser.localeIsDayFirst(),
                now: @escaping @Sendable () -> Date = { Date() }) {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        self.calendar = cal
        self.customTypeExists = customTypeExists
        self.customFieldExists = customFieldExists
        self.dates = DateParser(calendar: cal, dayFirst: dayFirst, now: now)
    }

    static let filterKeys: Set<String> = ["kind", "type", "tag", "after", "before", "color"]

    public func parse(_ input: String) throws -> SearchQuery {
        var reader = Reader(tokens: Self.tokenize(input), parser: self)
        let expr = try reader.parseOr()
        // Top-level AND of plain words/filters keeps the classic shape
        // (ranked full-text terms + filters); anything richer is an expression.
        var query = SearchQuery()
        let parts: [QueryExpr] = if case .and(let items) = expr { items } else { [expr] }
        for part in parts {
            switch part {
            case .term(let t): query.terms.append(t)
            case .filter(let f): query.filters.append(f)
            case .and(let inner) where inner.isEmpty: break
            default: query.filters.append(.expression(part))
            }
        }
        return query
    }

    func filter(key rawKey: String, value: String) throws -> SearchFilter? {
        let key = rawKey.lowercased()
        guard Self.filterKeys.contains(key), !value.isEmpty else { return nil }
        switch key {
        case "kind", "type": // `kind:` is the name now; `type:` still works
            return try kindFilter(value)
        case "tag":
            return .tag(value)
        case "color":
            return .color(value.lowercased())
        case "after":
            return .after(try date(value))
        case "before":
            return .before(try date(value))
        default:
            return nil
        }
    }

    func kindFilter(_ value: String) throws -> SearchFilter {
        // A custom kind with this exact name wins over built-in aliases.
        if customTypeExists(value) { return .customType(value) }
        guard let type = Self.itemType(value) else {
            throw MiniBrainError.invalidQuery("unknown kind '\(value)' (text, link, image, pdf, markdown, file, or one of your kinds)")
        }
        return .type(type)
    }

    static func itemType(_ raw: String) -> ItemType? {
        var v = raw.lowercased()
        if let t = ItemType(rawValue: v) { return t }
        if v.hasSuffix("s") { v.removeLast() }
        switch v {
        case "text", "note": return .text
        case "link", "url", "bookmark": return .link
        case "image", "img", "photo", "picture", "screenshot": return .image
        case "pdf", "document", "doc": return .pdf
        case "md", "markdown", "mdown": return .markdown
        case "file", "attachment": return .file
        default: return nil
        }
    }

    /// Start of the day / month / year / range `value` names.
    func date(_ value: String) throws -> Date { try dateRange(value).start }

    func dateRange(_ value: String) throws -> DateRange {
        guard let range = dates.range(value) else {
            throw MiniBrainError.invalidQuery("invalid date '\(value)' (e.g. 2026-11-02, 2 Nov 2026, Nov 2026, today, 3 days ago)")
        }
        return range
    }

    static let metaRegex = try! NSRegularExpression(pattern: #"^meta\.([A-Za-z0-9_]+)(<=|>=|!=|=|<|>|:)(.+)$"#)

    static func metaFilter(_ token: String) -> SearchFilter? {
        let range = NSRange(token.startIndex..., in: token)
        guard let m = metaRegex.firstMatch(in: token, range: range),
              let k = Range(m.range(at: 1), in: token),
              let o = Range(m.range(at: 2), in: token),
              let v = Range(m.range(at: 3), in: token)
        else { return nil }
        let opString = String(token[o])
        let op = opString == ":" ? MetaOperator.eq : MetaOperator(rawValue: opString)!
        var raw = String(token[v])
        if raw.count >= 2, raw.hasPrefix("\""), raw.hasSuffix("\"") { raw = String(raw.dropFirst().dropLast()) }
        let value: MetaValue = Double(raw).map { .number($0) } ?? .string(raw)
        return .meta(key: String(token[k]), op: op, value: value)
    }

    // MARK: - Tokenizer

    enum Token: Equatable {
        case word(String)
        case string(String)
        case keyValue(key: String, value: String)
        /// `glued`: written without spaces around it (e=mc2) — literal text
        /// unless the left side is a real field.
        case op(String, glued: Bool)
        case lparen, rparen, comma
    }

    static let opChars: Set<Character> = ["=", "!", "<", ">", "&", "|"]

    static func tokenize(_ input: String) -> [Token] {
        var tokens: [Token] = []
        let chars = Array(input)
        var i = 0
        func readQuoted(_ start: Int) -> (String, Int) {
            var j = start + 1
            var out = ""
            while j < chars.count, chars[j] != "\"" { out.append(chars[j]); j += 1 }
            return (out, min(j + 1, chars.count))
        }
        while i < chars.count {
            let c = chars[i]
            if c.isWhitespace { i += 1; continue }
            switch c {
            case "(": tokens.append(.lparen); i += 1; continue
            case ")": tokens.append(.rparen); i += 1; continue
            case ",": tokens.append(.comma); i += 1; continue
            case "\"":
                let (text, next) = readQuoted(i)
                tokens.append(.string(text))
                i = next
                continue
            default: break
            }
            if opChars.contains(c) {
                var op = String(c)
                if i + 1 < chars.count, ["==", "!=", "<=", ">=", "<>", "&&", "||"].contains(op + String(chars[i + 1])) {
                    op += String(chars[i + 1])
                }
                let before = i > 0 && !chars[i - 1].isWhitespace
                let afterIndex = i + op.count
                let after = afterIndex < chars.count && !chars[afterIndex].isWhitespace
                tokens.append(.op(op == "<>" ? "!=" : op, glued: before && after))
                i = afterIndex
                continue
            }
            // Bare word; `key:"quoted value"` stays one token.
            var word = ""
            while i < chars.count, !chars[i].isWhitespace, !opChars.contains(chars[i]), !"(),".contains(chars[i]) {
                if chars[i] == "\"" {
                    if word.hasSuffix(":") {
                        let (text, next) = readQuoted(i)
                        word += text
                        i = next
                        continue
                    }
                    break
                }
                word.append(chars[i])
                i += 1
            }
            if word.isEmpty { i += 1; continue }
            if !word.hasPrefix("meta."), let colon = word.firstIndex(of: ":"), colon != word.startIndex,
               filterKeys.contains(String(word[..<colon]).lowercased()) {
                tokens.append(.keyValue(key: String(word[..<colon]), value: String(word[word.index(after: colon)...])))
                continue
            }
            tokens.append(.word(word))
        }
        return tokens
    }

    // MARK: - Fields

    static let fieldNames = "title, note, content, text, url, tag, kind, color, created, updated, after, before, meta.<key>"

    /// Built-in field for a name (nil = not a built-in field).
    static func builtInField(_ raw: String) -> QueryField? {
        let name = raw.lowercased()
        if name.hasPrefix("meta.") {
            let key = String(raw.dropFirst(5))
            guard !key.isEmpty, key.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }) else { return nil }
            return .meta(key)
        }
        switch name {
        case "title", "name": return .title
        case "note", "notes": return .note
        case "content", "body": return .content
        case "text", "any", "all": return .text
        case "url", "link", "website", "host", "domain": return .url
        case "tag", "tags": return .tag
        case "kind", "type": return .kind
        case "color", "colour": return .color
        case "created", "date", "added", "saved", "created_at", "createdat", "after", "before": return .created
        case "updated", "modified", "edited", "updated_at": return .updated
        default: return nil
        }
    }

    func field(_ raw: String) -> QueryField? {
        Self.builtInField(raw) ?? (customFieldExists(raw) ? .custom(raw) : nil)
    }

    /// Closest built-in field within two edits (for "did you mean").
    static func suggestion(for raw: String) -> String? {
        let candidates = ["title", "note", "content", "text", "url", "tag", "kind", "color", "created", "updated", "after", "before"]
        let name = raw.lowercased()
        return candidates.map { ($0, editDistance(name, $0)) }.filter { $0.1 <= 2 }.min { $0.1 < $1.1 }?.0
    }

    static func editDistance(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        var row = Array(0...b.count)
        for i in 1...max(a.count, 1) where !a.isEmpty {
            var prev = row[0]
            row[0] = i
            for j in 1...max(b.count, 1) where !b.isEmpty {
                let cur = row[j]
                row[j] = min(row[j] + 1, row[j - 1] + 1, prev + (a[i - 1] == b[j - 1] ? 0 : 1))
                prev = cur
            }
        }
        return b.isEmpty ? a.count : row[b.count]
    }
}

// MARK: - Recursive-descent reader

/// or  := and ("or" and)*
/// and := unary (["and"] unary)*
/// unary := ("not" | "!") unary | primary
/// primary := "(" or ")" | field op value | key:value | "phrase" | word
struct Reader {
    let tokens: [QueryParser.Token]
    let parser: QueryParser
    var i = 0

    init(tokens: [QueryParser.Token], parser: QueryParser) {
        self.tokens = tokens
        self.parser = parser
    }

    var peek: QueryParser.Token? { i < tokens.count ? tokens[i] : nil }
    func peek(_ offset: Int) -> QueryParser.Token? { i + offset < tokens.count ? tokens[i + offset] : nil }

    static func keyword(_ t: QueryParser.Token?, _ words: String...) -> Bool {
        if case .word(let w)? = t { return words.contains(w.lowercased()) }
        return false
    }
    static func isOp(_ t: QueryParser.Token?, _ ops: String...) -> Bool {
        if case .op(let o, _)? = t { return ops.contains(o) }
        return false
    }
    var atOr: Bool { Self.keyword(peek, "or") || Self.isOp(peek, "||") }

    mutating func parseOr() throws -> QueryExpr {
        var items = [try parseAnd()]
        while atOr {
            i += 1
            items.append(try parseAnd())
        }
        return items.count == 1 ? items[0] : .or(items)
    }

    mutating func parseAnd() throws -> QueryExpr {
        var items: [QueryExpr] = []
        while let t = peek, !atOr {
            if t == .rparen { break }
            if Self.keyword(t, "and") || Self.isOp(t, "&&") || t == .comma { i += 1; continue }
            if let e = try parseUnary() { items.append(e) }
        }
        return items.count == 1 ? items[0] : .and(items)
    }

    mutating func parseUnary() throws -> QueryExpr? {
        if Self.keyword(peek, "not") || Self.isOp(peek, "!") {
            i += 1
            guard peek != nil else { return nil }
            return try parseUnary().map { .not($0) }
        }
        return try parsePrimary()
    }

    mutating func parsePrimary() throws -> QueryExpr? {
        guard let t = peek else { return nil }
        switch t {
        case .lparen:
            i += 1
            let inner = try parseOr()
            if peek == .rparen { i += 1 }
            return inner
        case .rparen, .comma:
            i += 1
            return nil
        case .keyValue(let key, var value):
            i += 1
            // `before: 3-Nov-2026` / `tag: design`: value after a space.
            if value.isEmpty {
                let lower = key.lowercased()
                if lower == "after" || lower == "before", let (range, used) = dateValue(at: 0) {
                    i += used
                    return .filter(lower == "after" ? .after(range.start) : .before(range.start))
                }
                if let next = takeValue() { value = next }
            }
            if let f = try parser.filter(key: key, value: value) { return .filter(f) }
            return .term(.word(key + ":" + value))
        case .op(let o, _):
            i += 1 // stray operator: literal text
            return o.count > 1 ? nil : .term(.word(o))
        case .string(let s):
            if let condition = try condition(fieldName: s, quoted: true) { return condition }
            i += 1
            let phrase = s.trimmingCharacters(in: .whitespaces)
            return phrase.isEmpty ? nil : .term(.phrase(phrase))
        case .word(let w):
            if let condition = try condition(fieldName: w, quoted: false) { return condition }
            i += 1
            // `e=mc2`, `meta.bad-key=1`: glued operators are part of the word.
            var word = w
            while case .op(let o, true)? = peek {
                word += o
                i += 1
                switch peek {
                case .word(let next)?: word += next; i += 1
                case .string(let next)?: word += "\"\(next)\""; i += 1
                default: break
                }
            }
            if let meta = QueryParser.metaFilter(word) { return .filter(meta) }
            return .term(.word(word))
        }
    }

    // MARK: Conditions

    /// Operator after the field name: (FieldOperator or "in", token count).
    func readOperator(at offset: Int) -> (op: String, length: Int, glued: Bool)? {
        switch peek(offset) {
        case .op(let o, let glued)?:
            switch o {
            case "==", "=": return ("==", 1, glued)
            case "!=": return ("!=", 1, glued)
            case "<", "<=", ">", ">=": return (o, 1, glued)
            default: return nil
            }
        case .word(let w)?:
            let next = { () -> String? in if case .word(let n)? = self.peek(offset + 1) { n.lowercased() } else { nil } }
            switch w.lowercased() {
            case "contains", "has", "includes": return ("contains", 1, false)
            case "startswith", "starts_with", "beginswith": return ("startswith", 1, false)
            case "endswith", "ends_with": return ("endswith", 1, false)
            case "starts", "begins": return next() == "with" ? ("startswith", 2, false) : nil
            case "ends": return next() == "with" ? ("endswith", 2, false) : nil
            case "is": return next() == "not" ? ("!=", 2, false) : ("==", 1, false)
            case "in": return ("in", 1, false)
            case "not":
                if next() == "contains" { return ("not contains", 2, false) }
                if next() == "in" { return ("not in", 2, false) }
                return nil
            default: return nil
            }
        default:
            return nil
        }
    }

    mutating func condition(fieldName: String, quoted: Bool) throws -> QueryExpr? {
        guard let (opText, opLength, glued) = readOperator(at: 1) else {
            // `after 2 Nov 2026` / `before yesterday` without an operator.
            let lower = fieldName.lowercased()
            if !quoted, lower == "after" || lower == "before", peek(1) != nil, case .word? = peek(1) {
                if let (range, used) = dateValue(at: 1) {
                    i += 1 + used
                    return .field(FieldPredicate(.created, lower == "after" ? .ge : .lt, .dates(range)))
                }
            }
            return nil
        }
        guard let field = parser.field(fieldName) else {
            // `e=mc2`, `what it contains`: plain text, not a condition…
            let wordOp: Bool = if case .word? = peek(1) { true } else { false }
            if !quoted, glued || (wordOp && QueryParser.suggestion(for: fieldName) == nil) { return nil }
            // …but a near-miss of a real field is a typo worth reporting.
            var message = "unknown field '\(fieldName)'"
            if let s = QueryParser.suggestion(for: fieldName) { message += " — did you mean \(s)?" }
            throw MiniBrainError.invalidQuery(message + " Fields: \(QueryParser.fieldNames), or a field of your kinds.")
        }
        i += 1 + opLength
        let lower = fieldName.lowercased()

        if opText == "in" || opText == "not in" {
            let values = try listValues()
            let alternatives = try values.map { try predicate(field, "==", $0, fieldName: fieldName) }
            let group: QueryExpr = alternatives.count == 1 ? alternatives[0] : .or(alternatives)
            return opText == "not in" ? .not(group) : group
        }
        if field == .created || field == .updated {
            guard let (range, used) = dateValue(at: 0) else {
                throw MiniBrainError.invalidQuery("\(fieldName) needs a date (e.g. 2026-11-02, 2 Nov 2026, today, 3 days ago)")
            }
            i += used
            var op = try Self.fieldOperator(opText, field: fieldName)
            // after = D means "from D"; before = D means "until D".
            if lower == "after", op == .eq { op = .ge }
            if lower == "before", op == .eq { op = .lt }
            guard ![.contains, .notContains, .startsWith, .endsWith].contains(op) else {
                throw MiniBrainError.invalidQuery("\(fieldName) is a date: use ==, !=, <, <=, >, >=")
            }
            return .field(FieldPredicate(field, op, .dates(range)))
        }
        guard let value = takeValue() else {
            throw MiniBrainError.invalidQuery("\(fieldName) \(opText) needs a value")
        }
        // meta.key <op> value keeps the classic meta filter.
        if case .meta(let key) = field, let op = MetaOperator(rawValue: opText == "==" ? "=" : opText) {
            return .filter(.meta(key: key, op: op, value: Double(value).map { .number($0) } ?? .string(value)))
        }
        return try predicate(field, opText, value, fieldName: fieldName)
    }

    static func fieldOperator(_ text: String, field: String) throws -> FieldOperator {
        guard let op = FieldOperator(rawValue: text) else {
            throw MiniBrainError.invalidQuery("unsupported operator '\(text)' for \(field)")
        }
        return op
    }

    func predicate(_ field: QueryField, _ opText: String, _ value: String, fieldName: String) throws -> QueryExpr {
        let op = try Self.fieldOperator(opText, field: fieldName)
        switch field {
        case .kind:
            guard op == .eq || op == .ne else { throw MiniBrainError.invalidQuery("kind supports == and != (or in (…))") }
            let kind: FieldValue = switch try parser.kindFilter(value) {
            case .customType(let name): .customKind(name)
            case .type(let t): .kind(t)
            default: .text(value)
            }
            return .field(FieldPredicate(.kind, op, kind))
        case .color:
            guard op == .eq || op == .ne else { throw MiniBrainError.invalidQuery("color supports == and !=") }
            return .field(FieldPredicate(.color, op, .text(value.lowercased())))
        default:
            let numeric = [.lt, .le, .gt, .ge].contains(op) || (op == .eq || op == .ne) && Double(value) != nil && field.isNumericCandidate
            if numeric, let n = Double(value) { return .field(FieldPredicate(field, op, .number(n))) }
            return .field(FieldPredicate(field, op, .text(value)))
        }
    }

    /// One value token (word or quoted string).
    mutating func takeValue() -> String? {
        switch peek {
        case .word(let w)?: i += 1; return w
        case .string(let s)?: i += 1; return s
        default: return nil
        }
    }

    /// `( a, b, "c d" )` or a single value.
    mutating func listValues() throws -> [String] {
        guard peek == .lparen else {
            guard let v = takeValue() else { throw MiniBrainError.invalidQuery("in needs values, e.g. kind in (images, pdfs)") }
            return [v]
        }
        i += 1
        var values: [String] = []
        while let t = peek, t != .rparen {
            if t == .comma { i += 1; continue }
            guard let v = takeValue() else { i += 1; continue }
            values.append(v)
        }
        if peek == .rparen { i += 1 }
        guard !values.isEmpty else { throw MiniBrainError.invalidQuery("in (…) is empty") }
        return values
    }

    /// The longest run of tokens from `offset` that reads as a date
    /// (`2 Nov 2026`, `November 2, 2026`, `"3 days ago"`).
    func dateValue(at offset: Int) -> (DateRange, Int)? {
        if case .string(let s)? = peek(offset) {
            return parser.dates.range(s).map { ($0, 1) }
        }
        var words: [String] = []
        var count = 0
        var best: (DateRange, Int)?
        while count < 6, let t = peek(offset + count) {
            switch t {
            case .word(let w):
                if words.count > 0, ["and", "or", "not"].contains(w.lowercased()) { return best }
                words.append(w)
            case .comma: words.append(",")
            default: return best
            }
            count += 1
            if let r = parser.dates.range(words.joined(separator: " ")) { best = (r, count) }
        }
        return best
    }
}

extension QueryField {
    /// Fields where `== 5` compares numbers (custom fields, meta).
    var isNumericCandidate: Bool {
        switch self {
        case .custom, .meta: true
        default: false
        }
    }
}
