import Foundation
import GRDB

/// Parameterized SQL produced from a `SearchQuery`. User input only ever
/// travels in `arguments`; FTS terms are quoted so operators are inert.
public struct SQLQuery: Equatable, Sendable {
    public var sql: String
    public var arguments: [DatabaseValue]

    public var statementArguments: StatementArguments { StatementArguments(arguments) }
}

public enum SearchSQLBuilder {
    public static let highlightStart = "<mark>"
    public static let highlightEnd = "</mark>"

    /// Column weights: item_id, title, note, content, tags, url.
    static let bm25 = "bm25(items_fts, 0.0, 10.0, 5.0, 1.0, 8.0, 2.0)"
    static let snippet = "snippet(items_fts, -1, '<mark>', '</mark>', '…', 12)"

    /// FTS5 MATCH expression: each word becomes a quoted prefix term, each
    /// phrase a quoted phrase; terms are ANDed. Returns nil without text.
    public static func matchExpression(_ terms: [SearchTerm]) -> String? {
        let parts: [String] = terms.compactMap { term in
            guard !term.isInert else { return nil }
            let quoted = "\"" + term.text.replacingOccurrences(of: "\"", with: "\"\"") + "\""
            switch term {
            case .word: return quoted + "*"
            case .phrase: return quoted
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    /// WHERE fragments (always including the trash filter), ANDed by callers.
    public static func filterClauses(_ filters: [SearchFilter]) -> (clauses: [String], arguments: [DatabaseValue]) {
        var clauses = ["items.trashed_at IS NULL"]
        var args: [DatabaseValue] = []
        for filter in filters {
            let (sql, a) = clause(filter)
            clauses.append(sql)
            args += a
        }
        return (clauses, args)
    }

    static func clause(_ filter: SearchFilter) -> (String, [DatabaseValue]) {
        switch filter {
        case .type(let type):
            // Built-in kinds list only items without a custom kind
            // (Products items show under Products, not Images).
            return ("items.type = ? AND items.custom_type_id IS NULL", [type.rawValue.databaseValue])
        case .customType(let name):
            return ("items.custom_type_id IN (SELECT id FROM custom_types WHERE name = ? COLLATE NOCASE)", [name.databaseValue])
        case .tag(let tag):
            return ("""
                EXISTS (SELECT 1 FROM item_tags it JOIN tags t ON t.id = it.tag_id \
                WHERE it.item_id = items.id AND t.name = ? COLLATE NOCASE)
                """, [tag.databaseValue])
        case .after(let date):
            return ("items.created_at >= ?", [date.databaseValue])
        case .before(let date):
            return ("items.created_at < ?", [date.databaseValue])
        case .color(let color):
            return ("""
                EXISTS (SELECT 1 FROM json_each(items.meta, '$.colors') \
                WHERE json_each.value = ? COLLATE NOCASE)
                """, [color.databaseValue])
        case .meta(let key, let op, let value):
            // Key is validated by the parser; still passed as an argument.
            switch value {
            case .number(let n):
                return ("json_extract(items.meta, ?) \(op.rawValue) ?", [("$." + key).databaseValue, n.databaseValue])
            case .string(let str):
                let collate = (op == .eq || op == .ne) ? " COLLATE NOCASE" : ""
                return ("json_extract(items.meta, ?) \(op.rawValue) ?\(collate)", [("$." + key).databaseValue, str.databaseValue])
            }
        case .expression(let expr):
            return compile(expr)
        }
    }

    // MARK: - Expressions

    static func compile(_ expr: QueryExpr) -> (String, [DatabaseValue]) {
        switch expr {
        case .and(let items), .or(let items):
            guard !items.isEmpty else { return ("1", []) }
            let parts = items.map(compile)
            let joiner = if case .and = expr { " AND " } else { " OR " }
            return ("(" + parts.map(\.0).joined(separator: joiner) + ")", parts.flatMap(\.1))
        case .not(let inner):
            let (sql, args) = compile(inner)
            return ("NOT (\(sql))", args)
        case .term(let term):
            guard let match = matchExpression([term]) else { return ("1", []) }
            return ("items.rowid IN (SELECT rowid FROM items_fts WHERE items_fts MATCH ?)", [match.databaseValue])
        case .filter(let filter):
            let (sql, args) = clause(filter)
            return ("(\(sql))", args)
        case .field(let p):
            return predicate(p)
        }
    }

    /// `%` / `_` / `\` are literal in LIKE patterns built from user text.
    static func likeEscaped(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_")
    }

    /// Text comparison on a column expression.
    static func textCondition(_ column: String, _ op: FieldOperator, _ value: FieldValue) -> (String, [DatabaseValue]) {
        switch (op, value) {
        case (.lt, .number(let n)), (.le, .number(let n)), (.gt, .number(let n)), (.ge, .number(let n)),
             (.eq, .number(let n)), (.ne, .number(let n)):
            let sqlOp = op == .eq ? "=" : op == .ne ? "<>" : op.rawValue
            return ("(\(column) IS NOT NULL AND CAST(\(column) AS REAL) \(sqlOp) ?)", [n.databaseValue])
        default: break
        }
        let text: String = switch value {
        case .text(let t): t
        case .number(let n): n == n.rounded() ? String(Int(n)) : String(n)
        default: ""
        }
        let col = "coalesce(\(column), '')"
        switch op {
        case .contains: return ("instr(lower(\(col)), lower(?)) > 0", [text.databaseValue])
        case .notContains: return ("instr(lower(\(col)), lower(?)) = 0", [text.databaseValue])
        case .startsWith: return ("\(col) LIKE ? ESCAPE '\\'", [(likeEscaped(text) + "%").databaseValue])
        case .endsWith: return ("\(col) LIKE ? ESCAPE '\\'", [("%" + likeEscaped(text)).databaseValue])
        case .eq: return ("\(col) = ? COLLATE NOCASE", [text.databaseValue])
        case .ne: return ("\(col) <> ? COLLATE NOCASE", [text.databaseValue])
        case .lt, .le, .gt, .ge: return ("\(col) \(op.rawValue) ? COLLATE NOCASE", [text.databaseValue])
        }
    }

    static func predicate(_ p: FieldPredicate) -> (String, [DatabaseValue]) {
        switch p.field {
        case .title: return textCondition("items.title", p.op, p.value)
        case .note: return textCondition("items.note", p.op, p.value)
        case .content: return textCondition("items.content", p.op, p.value)
        case .url: return textCondition("coalesce(items.url, json_extract(items.meta, '$.source_url'))", p.op, p.value)
        case .text:
            let columns = ["items.title", "items.note", "items.content", "coalesce(items.url, json_extract(items.meta, '$.source_url'))"]
            let parts = columns.map { textCondition($0, p.op, p.value) }
            // Negative operators must hold for every column; positive ones for any.
            let joiner = (p.op == .notContains || p.op == .ne) ? " AND " : " OR "
            return ("(" + parts.map(\.0).joined(separator: joiner) + ")", parts.flatMap(\.1))
        case .tag:
            let negative = p.op == .ne || p.op == .notContains
            let positiveOp: FieldOperator = p.op == .ne ? .eq : p.op == .notContains ? .contains : p.op
            let (cond, args) = textCondition("t.name", positiveOp, p.value)
            let sql = "EXISTS (SELECT 1 FROM item_tags it JOIN tags t ON t.id = it.tag_id WHERE it.item_id = items.id AND \(cond))"
            return (negative ? "NOT \(sql)" : sql, args)
        case .kind:
            let (sql, args): (String, [DatabaseValue]) = switch p.value {
            case .kind(let t): clause(.type(t))
            case .customKind(let name): clause(.customType(name))
            default: ("0", [])
            }
            return (p.op == .ne ? "NOT (\(sql))" : "(\(sql))", args)
        case .color:
            guard case .text(let c) = p.value else { return ("0", []) }
            let (sql, args) = clause(.color(c))
            return (p.op == .ne ? "NOT \(sql)" : sql, args)
        case .created, .updated:
            guard case .dates(let r) = p.value else { return ("0", []) }
            let col = p.field == .created ? "items.created_at" : "items.updated_at"
            switch p.op {
            case .eq: return ("(\(col) >= ? AND \(col) < ?)", [r.start.databaseValue, r.end.databaseValue])
            case .ne: return ("(\(col) < ? OR \(col) >= ?)", [r.start.databaseValue, r.end.databaseValue])
            case .gt: return ("\(col) >= ?", [r.end.databaseValue])
            case .ge: return ("\(col) >= ?", [r.start.databaseValue])
            case .lt: return ("\(col) < ?", [r.start.databaseValue])
            case .le: return ("\(col) < ?", [r.end.databaseValue])
            default: return ("0", [])
            }
        case .meta(let key):
            // The parser only lets [A-Za-z0-9_] keys through, so the path is safe inline.
            return textCondition("json_extract(items.meta, '$.\(key)')", p.op, p.value)
        case .custom(let name):
            // Value of the field called `name` in the item's own kind.
            let value = "json_extract(items.meta, '$.fields.\"' || json_extract(f.value, '$.id') || '\"')"
            let (cond, args) = textCondition(value, p.op, p.value)
            let sql = """
                EXISTS (SELECT 1 FROM custom_types ct, json_each(ct.fields) f \
                WHERE ct.id = items.custom_type_id AND json_extract(f.value, '$.name') = ? COLLATE NOCASE AND \(cond))
                """
            return (sql, [name.databaseValue] + args)
        }
    }

    /// Full search statement. Columns: `items.*`, `snippet`, `score`
    /// (lower is better for text queries).
    public static func build(_ query: SearchQuery, limit: Int = 100, offset: Int = 0) -> SQLQuery {
        let (clauses, filterArgs) = filterClauses(query.filters)
        if let match = matchExpression(query.terms) {
            let sql = """
                SELECT items.*, \(snippet) AS snippet, \(bm25) AS score \
                FROM items_fts JOIN items ON items.rowid = items_fts.rowid \
                WHERE items_fts MATCH ? AND \(clauses.joined(separator: " AND ")) \
                ORDER BY score, items.created_at DESC LIMIT ? OFFSET ?
                """
            return SQLQuery(sql: sql, arguments: [match.databaseValue] + filterArgs + [limit.databaseValue, offset.databaseValue])
        }
        let sql = """
            SELECT items.*, NULL AS snippet, 0.0 AS score FROM items \
            WHERE \(clauses.joined(separator: " AND ")) \
            ORDER BY items.created_at DESC LIMIT ? OFFSET ?
            """
        return SQLQuery(sql: sql, arguments: filterArgs + [limit.databaseValue, offset.databaseValue])
    }

    /// `SELECT items.id` restricted to `ids` that pass the filters (used by
    /// hybrid / related search to filter vector hits).
    public static func filterIDs(_ ids: [String], filters: [SearchFilter]) -> SQLQuery {
        let (clauses, args) = filterClauses(filters)
        let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ", ")
        let sql = "SELECT items.id FROM items WHERE items.id IN (\(placeholders)) AND \(clauses.joined(separator: " AND "))"
        return SQLQuery(sql: sql, arguments: ids.map(\.databaseValue) + args)
    }
}
