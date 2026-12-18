import Foundation

/// Parsed search query (AST). Produced by `QueryParser` and by the natural
/// language translator; consumed by `SearchSQLBuilder`.
public struct SearchQuery: Equatable, Sendable {
    public var terms: [SearchTerm]
    public var filters: [SearchFilter]

    public init(terms: [SearchTerm] = [], filters: [SearchFilter] = []) {
        self.terms = terms
        self.filters = filters
    }

    public var isEmpty: Bool { terms.isEmpty && filters.isEmpty }
    public var hasText: Bool { terms.contains { !$0.isInert } }
}

public enum SearchTerm: Equatable, Sendable {
    case word(String)
    case phrase(String)

    public var text: String {
        switch self { case .word(let s), .phrase(let s): s }
    }

    /// Terms with no letters/digits can't match anything in FTS.
    var isInert: Bool { !text.contains { $0.isLetter || $0.isNumber } }
}

public enum SearchFilter: Equatable, Sendable {
    case type(ItemType)
    /// User-defined custom type by name (schema v3).
    case customType(String)
    case tag(String)
    case after(Date)
    case before(Date)
    case color(String)
    case meta(key: String, op: MetaOperator, value: MetaValue)
    /// A boolean group / field condition (`title contains "x" or kind == pdf`).
    case expression(QueryExpr)
}

/// Boolean query tree built by the parser. Top-level plain words/filters
/// stay in `SearchQuery.terms/filters`; anything richer lands here.
public indirect enum QueryExpr: Equatable, Sendable {
    case and([QueryExpr])
    case or([QueryExpr])
    case not(QueryExpr)
    case term(SearchTerm)
    case filter(SearchFilter)
    case field(FieldPredicate)
}

public struct FieldPredicate: Equatable, Sendable {
    public var field: QueryField
    public var op: FieldOperator
    public var value: FieldValue

    public init(_ field: QueryField, _ op: FieldOperator, _ value: FieldValue) {
        self.field = field
        self.op = op
        self.value = value
    }
}

public enum QueryField: Equatable, Sendable {
    case title, note, content, url, tag, kind, color, created, updated
    /// title + note + content + url
    case text
    /// A custom kind's field, by name (e.g. "Price").
    case custom(String)
    /// `meta.<key>` (e.g. meta.price, meta.host).
    case meta(String)
}

public enum FieldOperator: String, Equatable, Sendable {
    case contains, notContains = "not contains", startsWith = "startswith", endsWith = "endswith"
    case eq = "==", ne = "!=", lt = "<", le = "<=", gt = ">", ge = ">="
}

public enum FieldValue: Equatable, Sendable {
    case text(String)
    case number(Double)
    case dates(DateRange)
    case kind(ItemType)
    case customKind(String)
}

public enum MetaOperator: String, CaseIterable, Sendable {
    case eq = "="
    case ne = "!="
    case lt = "<"
    case le = "<="
    case gt = ">"
    case ge = ">="
}

public enum MetaValue: Equatable, Sendable {
    case number(Double)
    case string(String)
}
