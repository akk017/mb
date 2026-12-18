import Foundation

/// Autocomplete for the search syntax. Completes the word being typed (after
/// the last space), following the grammar:
///
///     ti│            → title, tag:, …            (fields and classic keywords)
///     title │        → contains, startswith, …   (operators for that field)
///     tag == │       → design, "living room", …  (tags / kinds / colors / dates)
///     title contains walnut │ → and, or
///     tag:cl│        → Clothing, cloudy           (classic key:value)
public enum SearchCompletion {
    public enum Kind: String, Sendable { case keyword, tag, type, color, field, op, value, logic }

    public struct Suggestion: Equatable, Sendable, Identifiable {
        /// Shown in the list (e.g. the tag name).
        public var title: String
        /// What replaces the word being typed (e.g. `tag:"blue sky" `).
        public var replacement: String
        public var kind: Kind
        public var id: String { "\(kind.rawValue):\(replacement)" }
    }

    public struct Context: Sendable {
        public var tags: [String]
        public var customTypes: [String]
        public var colors: [String]
        /// Field names of the user's kinds (e.g. "Price").
        public var customFields: [String]

        public init(tags: [String], customTypes: [String], colors: [String] = SearchCompletion.colors, customFields: [String] = []) {
            self.tags = tags
            self.customTypes = customTypes
            self.colors = colors
            self.customFields = customFields
        }
    }

    public static let colors = ["red", "orange", "yellow", "green", "blue", "purple", "pink", "brown", "black", "white", "gray"]
    public static let builtInTypes = ["image", "link", "text", "pdf"]
    static let keywords = ["tag:", "kind:", "type:", "color:", "after:", "before:", "meta."]
    public static let maxSuggestions = 8

    /// Start of the word being typed (after the last space outside quotes).
    static func currentWordStart(in text: String) -> String.Index {
        var start = text.startIndex
        var inQuotes = false
        var i = text.startIndex
        while i < text.endIndex {
            let c = text[i]
            if c == "\"" { inQuotes.toggle() }
            if c.isWhitespace && !inQuotes { start = text.index(after: i) }
            i = text.index(after: i)
        }
        return start
    }

    static let fields = ["title", "note", "content", "text", "url", "tag", "kind", "color", "created", "updated", "after", "before"]
    static let kindValues = ["images", "links", "text", "pdfs", "markdown", "files"]
    static let dateValues = ["today", "yesterday", "this week", "last week", "this month", "last month"]
    static let logic = ["and", "or", "and not"]

    /// Operators that make sense for `field` (nil = not a field).
    static func operators(for field: String, context: Context) -> [String]? {
        switch field.lowercased() {
        case "title", "note", "content", "text", "url": ["contains", "startswith", "endswith", "==", "!=", "not contains"]
        case "tag": ["==", "!=", "contains", "startswith"]
        case "kind": ["==", "!=", "in"]
        case "color": ["==", "!="]
        case "created", "updated", "after", "before": [">=", "<=", "==", ">", "<"]
        default:
            context.customFields.contains { $0.caseInsensitiveCompare(field) == .orderedSame }
                ? ["contains", "==", "!=", ">", "<", "startswith"] : nil
        }
    }

    static let operatorWords: Set<String> = ["contains", "startswith", "endswith", "==", "!=", "=", ">", ">=", "<", "<=", "in", "is"]

    /// Words before the one being typed (quotes kept together).
    static func previousWords(_ text: String) -> [String] {
        var words: [String] = []
        var current = ""
        var inQuotes = false
        for c in text {
            if c == "\"" { inQuotes.toggle() }
            if c.isWhitespace && !inQuotes {
                if !current.isEmpty { words.append(current); current = "" }
            } else {
                current.append(c)
            }
        }
        if !current.isEmpty { words.append(current) }
        return words
    }

    public static func suggestions(for text: String, context: Context) -> [Suggestion] {
        let start = currentWordStart(in: text)
        let word = String(text[start...])
        let before = previousWords(String(text[..<start]))
        let prefix = word.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        func matching(_ candidates: [String], _ kind: Kind, quote: Bool = false) -> [Suggestion] {
            rank(candidates, matching: prefix)
                .filter { $0.caseInsensitiveCompare(prefix) != .orderedSame }
                .prefix(maxSuggestions)
                .map { Suggestion(title: $0, replacement: (quote ? quoted($0) : $0) + " ", kind: kind) }
        }

        if !word.contains(":"), let last = before.last {
            // title │  → operators
            if let ops = operators(for: last, context: context) {
                return ops.filter { $0.hasPrefix(prefix) && $0 != prefix }
                    .map { Suggestion(title: $0, replacement: $0 + " ", kind: .op) }
            }
            // tag == │ → values
            if before.count >= 2, operatorWords.contains(last.lowercased()) {
                switch before[before.count - 2].lowercased() {
                case "tag", "tags": return matching(context.tags, .tag, quote: true)
                case "kind", "type": return matching(context.customTypes + kindValues, .type, quote: true)
                case "color", "colour": return matching(context.colors, .color)
                case "created", "updated", "after", "before": return matching(dateValues, .value, quote: true)
                default: break
                }
            }
            // title contains walnut │ → and / or
            if word.isEmpty || logic.contains(where: { $0.hasPrefix(prefix) }), before.count >= 3,
               operatorWords.contains(before[before.count - 2].lowercased()),
               operators(for: before[before.count - 3], context: context) != nil {
                return logic.filter { $0.hasPrefix(prefix) && $0 != prefix }
                    .map { Suggestion(title: $0, replacement: $0 + " ", kind: .logic) }
            }
        }
        guard !word.isEmpty else { return [] }

        if let colon = word.firstIndex(of: ":") {
            let key = word[..<colon].lowercased()
            var value = String(word[word.index(after: colon)...])
            if value.hasPrefix("\"") { value.removeFirst() }
            if value.hasSuffix("\""), value.count > 1 { return [] } // already closed
            let (kind, candidates): (Kind, [String]) = switch key {
            case "tag": (.tag, context.tags)
            case "type", "kind": (.type, context.customTypes + builtInTypes)
            case "color": (.color, context.colors)
            default: (.keyword, [])
            }
            guard kind != .keyword else { return [] }
            return rank(candidates, matching: value).compactMap { name in
                // Nothing to complete if it's already exactly typed.
                guard name.caseInsensitiveCompare(value) != .orderedSame else { return nil }
                return Suggestion(title: name, replacement: "\(key):\(quoted(name)) ", kind: kind)
            }
            .prefix(maxSuggestions).map { $0 }
        }

        // Fields ("ti" → title) and classic keywords ("ta" → tag:).
        let lower = word.lowercased()
        let fieldNames = (fields + context.customFields).filter { $0.lowercased().hasPrefix(lower) && $0.lowercased() != lower }
            .map { Suggestion(title: $0, replacement: quoted($0) + " ", kind: .field) }
        let classic = keywords
            .filter { $0.hasPrefix(lower) && $0 != lower }
            .map { Suggestion(title: $0, replacement: $0, kind: .keyword) }
        return Array((fieldNames + classic).prefix(maxSuggestions))
    }

    /// Prefix matches first (alphabetical), then other substring matches.
    static func rank(_ candidates: [String], matching value: String) -> [String] {
        var seen = Set<String>()
        let unique = candidates.filter { seen.insert($0.lowercased()).inserted }
        guard !value.isEmpty else { return unique.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending } }
        let v = value.lowercased()
        let prefix = unique.filter { $0.lowercased().hasPrefix(v) }
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        let contains = unique.filter { !$0.lowercased().hasPrefix(v) && $0.lowercased().contains(v) }
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        return prefix + contains
    }

    static func quoted(_ name: String) -> String {
        name.contains(where: \.isWhitespace) ? "\"\(name)\"" : name
    }

    /// Text after accepting `suggestion` (replaces the word being typed).
    public static func apply(_ suggestion: Suggestion, to text: String) -> String {
        String(text[..<currentWordStart(in: text)]) + suggestion.replacement
    }
}
