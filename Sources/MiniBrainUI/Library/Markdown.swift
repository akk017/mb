import MiniBrainCore
import SwiftUI

/// A small CommonMark-ish block parser for previews: headings, paragraphs,
/// bullet / numbered / task lists, quotes, fenced code, rules and pipe
/// tables. Inline styling (bold, italic, `code`, links) is left to
/// `AttributedString(markdown:)`.
enum MarkdownBlock: Equatable {
    case heading(level: Int, text: String)
    case paragraph(String)
    case listItem(ordered: Int?, checked: Bool?, indent: Int, text: String)
    case quote(String)
    case code(language: String?, text: String)
    case rule
    case table([[String]])

    static func parse(_ source: String) -> [MarkdownBlock] {
        var blocks: [MarkdownBlock] = []
        var paragraph: [String] = []
        var quote: [String] = []
        var table: [[String]] = []
        var fence: (marker: String, language: String?, lines: [String])?

        func flush() {
            if !paragraph.isEmpty { blocks.append(.paragraph(paragraph.joined(separator: " "))); paragraph = [] }
            if !quote.isEmpty { blocks.append(.quote(quote.joined(separator: " "))); quote = [] }
            if !table.isEmpty { blocks.append(.table(table)); table = [] }
        }

        for rawLine in source.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if var open = fence {
                if line.hasPrefix(open.marker) {
                    blocks.append(.code(language: open.language, text: open.lines.joined(separator: "\n")))
                    fence = nil
                } else {
                    open.lines.append(rawLine)
                    fence = open
                }
                continue
            }
            if line.hasPrefix("```") || line.hasPrefix("~~~") {
                flush()
                let marker = String(line.prefix(3))
                let lang = line.dropFirst(3).trimmingCharacters(in: .whitespaces)
                fence = (marker, lang.isEmpty ? nil : lang, [])
                continue
            }
            if line.isEmpty { flush(); continue }
            if let level = headingLevel(line) {
                flush()
                blocks.append(.heading(level: level, text: line.dropFirst(level).trimmingCharacters(in: .whitespaces)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "#")).trimmingCharacters(in: .whitespaces)))
                continue
            }
            if isRule(line) { flush(); blocks.append(.rule); continue }
            if line.hasPrefix(">") {
                if !paragraph.isEmpty || !table.isEmpty { let q = quote; quote = []; flush(); quote = q }
                quote.append(line.dropFirst().trimmingCharacters(in: .whitespaces))
                continue
            }
            if line.hasPrefix("|") {
                if !paragraph.isEmpty || !quote.isEmpty { let t = table; table = []; flush(); table = t }
                let cells = line.trimmingCharacters(in: CharacterSet(charactersIn: "|"))
                    .components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
                if !cells.allSatisfy({ !$0.isEmpty && $0.allSatisfy { "-:".contains($0) } }) { table.append(cells) }
                continue
            }
            if let item = listItem(rawLine) {
                flush()
                blocks.append(item)
                continue
            }
            if !quote.isEmpty || !table.isEmpty { flush() }
            paragraph.append(line)
        }
        if let open = fence { blocks.append(.code(language: open.language, text: open.lines.joined(separator: "\n"))) }
        flush()
        return blocks
    }

    private static func headingLevel(_ line: String) -> Int? {
        let hashes = line.prefix { $0 == "#" }.count
        guard (1...6).contains(hashes) else { return nil }
        let rest = line.dropFirst(hashes)
        return rest.isEmpty || rest.first == " " ? hashes : nil
    }

    private static func isRule(_ line: String) -> Bool {
        let compact = line.replacingOccurrences(of: " ", with: "")
        guard compact.count >= 3, let first = compact.first, "-*_".contains(first) else { return false }
        return compact.allSatisfy { $0 == first }
    }

    private static func listItem(_ rawLine: String) -> MarkdownBlock? {
        let indent = rawLine.prefix { $0 == " " || $0 == "\t" }
            .reduce(0) { $0 + ($1 == "\t" ? 4 : 1) } / 2
        let line = rawLine.trimmingCharacters(in: .whitespaces)
        var ordered: Int?
        var rest: Substring
        if let marker = line.first, "-*+".contains(marker), line.dropFirst().first == " " {
            rest = line.dropFirst(2)
        } else {
            let digits = line.prefix { $0.isNumber }
            guard !digits.isEmpty, digits.count <= 9 else { return nil }
            let after = line.dropFirst(digits.count)
            guard let dot = after.first, ".)".contains(dot), after.dropFirst().first == " " else { return nil }
            ordered = Int(digits)
            rest = after.dropFirst(2)
        }
        var checked: Bool?
        if rest.hasPrefix("[ ] ") { checked = false; rest = rest.dropFirst(4) }
        else if rest.lowercased().hasPrefix("[x] ") { checked = true; rest = rest.dropFirst(4) }
        return .listItem(ordered: ordered, checked: checked, indent: min(indent, 6),
                         text: rest.trimmingCharacters(in: .whitespaces))
    }

    /// Readable plain text (markup removed), for cards.
    static func plainText(_ source: String) -> String {
        parse(source).map { block in
            switch block {
            case .heading(_, let t), .paragraph(let t), .quote(let t): inlinePlain(t)
            case .listItem(_, let checked, _, let t): (checked == true ? "☑ " : checked == false ? "☐ " : "• ") + inlinePlain(t)
            case .code(_, let t): t
            case .rule: ""
            case .table(let rows): rows.map { $0.joined(separator: "  ") }.joined(separator: "\n")
            }
        }
        .filter { !$0.isEmpty }
        .joined(separator: "\n")
    }

    static func inline(_ text: String) -> AttributedString {
        guard var attributed = try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
        else { return AttributedString(text) }
        // `code` spans: monospaced on a light background.
        for run in attributed.runs where run.inlinePresentationIntent?.contains(.code) == true {
            attributed[run.range].font = .system(.body, design: .monospaced)
            attributed[run.range].backgroundColor = Theme.field
        }
        return attributed
    }

    static func inlinePlain(_ text: String) -> String { String(inline(text).characters) }
}

/// Caps text before it reaches SwiftUI layout: laying out millions of
/// characters overflowed the stack (crash) or froze the app.
enum DisplayText {
    static let card = 2_000
    static let panel = 50_000

    /// The first `limit` characters and roughly how much (UTF-8 bytes) was
    /// left out. O(limit): never walks a huge string.
    static func capped(_ text: String, limit: Int) -> (text: String, hidden: Int) {
        guard text.utf8.count > limit else { return (text, 0) } // chars ≤ bytes
        let shown = String(text.prefix(limit))
        let hidden = text.utf8.count - shown.utf8.count
        return hidden > 0 ? (shown, hidden) : (text, 0)
    }

    static func hiddenNote(_ hidden: Int) -> String {
        "… \(ByteCountFormatter.string(fromByteCount: Int64(hidden), countStyle: .file)) more not shown — use Open or Copy for all of it."
    }
}

/// Renders Markdown blocks natively (no web view; links open in the browser).
struct MarkdownView: View {
    let source: String
    var compact = false

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 4 : 10) {
            let (shown, hidden) = DisplayText.capped(source, limit: compact ? DisplayText.card : DisplayText.panel)
            ForEach(Array(MarkdownBlock.parse(shown).enumerated()), id: \.offset) { _, block in
                view(for: block)
            }
            if hidden > 0, !compact {
                Text(DisplayText.hiddenNote(hidden)).font(.caption).foregroundStyle(Theme.tertiary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.enabled)
    }

    @ViewBuilder
    private func view(for block: MarkdownBlock) -> some View {
        switch block {
        case .heading(let level, let text):
            Text(MarkdownBlock.inline(text))
                .font(.system(size: compact ? 13 : [26, 21, 18, 16, 15, 14][level - 1], weight: level <= 2 ? .bold : .semibold))
                .padding(.top, compact || level > 2 ? 0 : 6)
        case .paragraph(let text):
            Text(MarkdownBlock.inline(text)).font(.system(size: compact ? 11.5 : 14)).lineSpacing(3)
        case .listItem(let ordered, let checked, let indent, let text):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if let checked {
                    Image(systemName: checked ? "checkmark.square.fill" : "square")
                        .foregroundStyle(checked ? Theme.accent : Theme.secondary)
                } else {
                    Text(ordered.map { "\($0)." } ?? "•").foregroundStyle(Theme.secondary).monospacedDigit()
                }
                Text(MarkdownBlock.inline(text))
                    .strikethrough(checked == true, color: Theme.tertiary)
                    .foregroundStyle(checked == true ? Theme.secondary : Theme.primary)
            }
            .font(.system(size: compact ? 11.5 : 14))
            .padding(.leading, CGFloat(indent) * 16)
        case .quote(let text):
            HStack(spacing: 10) {
                RoundedRectangle(cornerRadius: 1.5).fill(Theme.divider).frame(width: 3)
                Text(MarkdownBlock.inline(text)).foregroundStyle(Theme.secondary).font(.system(size: compact ? 11.5 : 14))
            }
            .fixedSize(horizontal: false, vertical: true)
        case .code(_, let text):
            if compact {
                Text(text)
                    .font(.system(size: 10.5, design: .monospaced))
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.field, in: RoundedRectangle(cornerRadius: 6))
            } else {
                CodeBlockView(code: text)
            }
        case .rule:
            Theme.divider.frame(height: 1).padding(.vertical, 4)
        case .table(let rows):
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 6) {
                ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                    GridRow {
                        ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                            Text(MarkdownBlock.inline(cell)).fontWeight(index == 0 ? .semibold : .regular)
                        }
                    }
                    if index == 0 { Divider() }
                }
            }
            .font(.system(size: compact ? 11 : 13))
        }
    }
}

/// Code block with a copy button (shown on hover; "Copied" for a moment).
struct CodeBlockView: View {
    let code: String
    var pasteboard: any PasteboardWriting = NSPasteboard.general
    @State private var hovering = false
    @State private var copied = false

    var body: some View {
        // Never wrap code (diagrams, stack traces): scroll sideways instead.
        ScrollView(.horizontal) {
            Text(code)
                .font(.system(size: 12.5, design: .monospaced))
                .fixedSize(horizontal: true, vertical: false)
                .padding(10)
                .padding(.trailing, 36) // room for the button
        }
        .overlayScrollers()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.field, in: RoundedRectangle(cornerRadius: 6))
            .overlay(alignment: .topTrailing) {
                Button(action: copy) {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .labelStyle(.iconOnly)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(copied ? Theme.accent : Theme.secondary)
                .help(copied ? "Copied" : "Copy code")
                .padding(6)
                .opacity(hovering || copied ? 1 : 0)
            }
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: 0.12), value: hovering)
    }

    func copy() {
        Self.copy(code, to: pasteboard)
        copied = true
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            copied = false
        }
    }

    @discardableResult
    static func copy(_ code: String, to pasteboard: any PasteboardWriting) -> Bool {
        pasteboard.clearContents()
        return pasteboard.setString(code, forType: .string)
    }
}

/// Panel section for MD items: Preview (rendered) | Edit (source, autosaves).
struct MarkdownSection: View {
    let item: Item
    var openEditor: () -> Void = {}
    let save: (String) throws -> Void
    @State private var mode: Mode = .preview
    @State private var draft = ""
    @State private var error: String?
    @State private var saver: DebouncedSaver?

    enum Mode: String, CaseIterable { case preview = "Preview", edit = "Edit" }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Picker("", selection: $mode) {
                    ForEach(Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 180)
                Spacer()
                Button("Open Editor", systemImage: "arrow.up.forward.app", action: openEditor)
                    .buttonStyle(.borderless)
                    .help("Edit in a window with line numbers and a live preview")
            }
            switch mode {
            case .preview:
                if draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text("Empty — switch to Edit to write Markdown.").foregroundStyle(Theme.tertiary)
                } else {
                    MarkdownView(source: draft)
                }
            case .edit where draft.utf8.count > TypeDetector.maxTextBytes:
                Text("Too large to edit here (\(ByteCountFormatter.string(fromByteCount: Int64(draft.utf8.count), countStyle: .file))). Use Open to edit it in another app.")
                    .foregroundStyle(Theme.secondary)
            case .edit:
                TextEditor(text: $draft)
                    .font(.system(size: 13, design: .monospaced))
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .frame(minHeight: 320)
                    .background(Theme.field, in: RoundedRectangle(cornerRadius: 6))
                    .onChange(of: draft) { _, new in if new != item.content { saver?.schedule(new) } }
            }
            if let error { Text(error).font(.caption).foregroundStyle(.orange) }
        }
        .onAppear {
            draft = item.content
            saver = DebouncedSaver { [save] text in
                do { try save(text); error = nil } catch { self.error = error.localizedDescription }
            }
        }
        .onDisappear { saver?.flush() }
        .onChange(of: mode) { _, _ in saver?.flush() }
    }
}
