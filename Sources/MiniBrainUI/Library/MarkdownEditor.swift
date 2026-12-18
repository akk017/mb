import AppKit
import MiniBrainCore
import SwiftUI

// MARK: - Formatting (pure, so it can be tested)

/// Markdown edits on a text + selection (UTF-16 ranges, as NSTextView uses).
enum MarkdownFormatting {
    /// Wraps the selection in `marker` (e.g. ** for bold); with nothing
    /// selected, inserts the pair and puts the cursor between them.
    static func wrap(_ text: String, _ selection: NSRange, _ marker: String, closing: String? = nil) -> (String, NSRange) {
        let ns = text as NSString
        let close = closing ?? marker
        let selected = ns.substring(with: selection)
        let replaced = ns.replacingCharacters(in: selection, with: marker + selected + close)
        let open = (marker as NSString).length
        return (replaced, NSRange(location: selection.location + open, length: selection.length))
    }

    /// A link around the selection: [text](https://) with the URL part selected.
    static func link(_ text: String, _ selection: NSRange) -> (String, NSRange) {
        let ns = text as NSString
        let label = selection.length > 0 ? ns.substring(with: selection) : "link"
        let inserted = "[\(label)](https://)"
        let replaced = ns.replacingCharacters(in: selection, with: inserted)
        let urlStart = selection.location + ("[\(label)](" as NSString).length
        return (replaced, NSRange(location: urlStart, length: ("https://" as NSString).length))
    }

    /// Adds `prefix` (e.g. "# ", "- ", "> ") to every line the selection
    /// touches, or removes it when they all already have it.
    static func toggleLinePrefix(_ text: String, _ selection: NSRange, _ prefix: String) -> (String, NSRange) {
        let ns = text as NSString
        let lines = ns.lineRange(for: selection)
        let block = ns.substring(with: lines)
        let parts = block.components(separatedBy: "\n")
        let trailingNewline = block.hasSuffix("\n")
        let body = trailingNewline ? Array(parts.dropLast()) : parts
        let allHave = body.allSatisfy { $0.hasPrefix(prefix) || $0.isEmpty }
        let changed = body.map { line -> String in
            if allHave { return line.hasPrefix(prefix) ? String(line.dropFirst(prefix.count)) : line }
            return line.isEmpty && body.count > 1 ? line : prefix + line
        }
        let newBlock = changed.joined(separator: "\n") + (trailingNewline ? "\n" : "")
        let replaced = ns.replacingCharacters(in: lines, with: newBlock)
        let delta = (newBlock as NSString).length - lines.length
        return (replaced, NSRange(location: lines.location, length: max(0, lines.length + delta - (trailingNewline ? 1 : 0))))
    }

    /// 1-based line number of the UTF-16 `offset`.
    static func lineNumber(at offset: Int, in text: String) -> Int {
        let ns = text as NSString
        var line = 1
        var i = 0
        let end = min(offset, ns.length)
        while i < end {
            if ns.character(at: i) == 10 { line += 1 }
            i += 1
        }
        return line
    }

    static func stats(_ text: String) -> String {
        let words = MarkdownBlock.plainText(text).split { $0.isWhitespace || $0.isNewline }.count // words you read, not # or **
        let lines = text.isEmpty ? 0 : text.components(separatedBy: "\n").count
        return "\(words) word\(words == 1 ? "" : "s") · \(lines) line\(lines == 1 ? "" : "s")"
    }
}

// MARK: - Text view with line numbers

/// NSTextView that handles ⌘B / ⌘I / ⌘K itself.
final class MarkdownTextView: NSTextView {
    var onFormat: ((MarkdownCommand) -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function])
        if mods == .command, let key = event.charactersIgnoringModifiers?.lowercased() {
            switch key {
            case "b": onFormat?(.bold); return true
            case "i": onFormat?(.italic); return true
            case "k": onFormat?(.link); return true
            default: break
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}

enum MarkdownCommand: CaseIterable {
    case heading, bold, italic, strike, code, link, bullet, numbered, task, quote, codeBlock

    var help: String {
        switch self {
        case .heading: "Heading"
        case .bold: "Bold (⌘B)"
        case .italic: "Italic (⌘I)"
        case .strike: "Strikethrough"
        case .code: "Inline code"
        case .link: "Link (⌘K)"
        case .bullet: "Bulleted list"
        case .numbered: "Numbered list"
        case .task: "Checklist"
        case .quote: "Quote"
        case .codeBlock: "Code block"
        }
    }

    var symbol: String {
        switch self {
        case .heading: "number"
        case .bold: "bold"
        case .italic: "italic"
        case .strike: "strikethrough"
        case .code: "chevron.left.forwardslash.chevron.right"
        case .link: "link"
        case .bullet: "list.bullet"
        case .numbered: "list.number"
        case .task: "checklist"
        case .quote: "text.quote"
        case .codeBlock: "curlybraces"
        }
    }

    func apply(_ text: String, _ selection: NSRange) -> (String, NSRange) {
        switch self {
        case .heading: MarkdownFormatting.toggleLinePrefix(text, selection, "## ")
        case .bold: MarkdownFormatting.wrap(text, selection, "**")
        case .italic: MarkdownFormatting.wrap(text, selection, "*")
        case .strike: MarkdownFormatting.wrap(text, selection, "~~")
        case .code: MarkdownFormatting.wrap(text, selection, "`")
        case .link: MarkdownFormatting.link(text, selection)
        case .bullet: MarkdownFormatting.toggleLinePrefix(text, selection, "- ")
        case .numbered: MarkdownFormatting.toggleLinePrefix(text, selection, "1. ")
        case .task: MarkdownFormatting.toggleLinePrefix(text, selection, "- [ ] ")
        case .quote: MarkdownFormatting.toggleLinePrefix(text, selection, "> ")
        case .codeBlock: MarkdownFormatting.wrap(text, selection, "```\n", closing: "\n```")
        }
    }
}

/// Gutter with line numbers for a text view.
final class LineNumberRuler: NSRulerView {
    private weak var textView: NSTextView?

    init(textView: NSTextView) {
        self.textView = textView
        super.init(scrollView: textView.enclosingScrollView, orientation: .verticalRuler)
        clientView = textView
        ruleThickness = 44
        NotificationCenter.default.addObserver(self, selector: #selector(refresh), name: NSText.didChangeNotification, object: textView)
        NotificationCenter.default.addObserver(self, selector: #selector(refresh), name: NSView.boundsDidChangeNotification,
                                               object: textView.enclosingScrollView?.contentView)
    }

    required init(coder: NSCoder) { fatalError("init(coder:) is not used") }

    @objc private func refresh() { needsDisplay = true }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        guard let textView, let layout = textView.layoutManager, let container = textView.textContainer else { return }
        NSColor.textBackgroundColor.withAlphaComponent(0).setFill()
        let text = textView.string as NSString
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular),
            .foregroundColor: NSColor.tertiaryLabelColor,
        ]
        let visible = textView.visibleRect
        let glyphs = layout.glyphRange(forBoundingRect: visible, in: container)
        let chars = layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        var line = MarkdownFormatting.lineNumber(at: chars.location, in: textView.string)
        var index = chars.location
        let inset = textView.textContainerInset.height
        func draw(_ number: Int, glyphRange: NSRange) {
            let lineRect = layout.lineFragmentRect(forGlyphAt: glyphRange.location, effectiveRange: nil)
            let y = lineRect.minY + inset - visible.minY + convert(NSPoint.zero, from: textView).y
            let label = "\(number)" as NSString
            let size = label.size(withAttributes: attrs)
            label.draw(at: NSPoint(x: ruleThickness - size.width - 8, y: y + (lineRect.height - size.height) / 2), withAttributes: attrs)
        }
        // Lines end at "\n" only (same as the footer count); wrapped rows get no number.
        if index > 0, text.character(at: index - 1) != 10 {
            let nl = text.range(of: "\n", range: NSRange(location: index, length: text.length - index))
            index = nl.location == NSNotFound ? text.length : NSMaxRange(nl)
            line += 1
        }
        while index < NSMaxRange(chars) {
            draw(line, glyphRange: layout.glyphRange(forCharacterRange: NSRange(location: index, length: 0), actualCharacterRange: nil))
            let nl = text.range(of: "\n", range: NSRange(location: index, length: text.length - index))
            index = nl.location == NSNotFound ? text.length : NSMaxRange(nl)
            line += 1
        }
        // The empty last line after a trailing newline (or an empty document).
        if text.length == 0 || text.hasSuffix("\n"), NSMaxRange(chars) >= text.length {
            let extra = layout.extraLineFragmentRect
            if extra.height > 0 {
                let y = extra.minY + inset - visible.minY + convert(NSPoint.zero, from: textView).y
                let label = "\(line)" as NSString
                let size = label.size(withAttributes: attrs)
                label.draw(at: NSPoint(x: ruleThickness - size.width - 8, y: y + (extra.height - size.height) / 2), withAttributes: attrs)
            }
        }
    }
}

/// Plain-text Markdown editor: monospaced, roomy, line numbers, no smart quotes.
struct LineNumberedTextEditor: NSViewRepresentable {
    @Binding var text: String
    let controller: MarkdownEditorController

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = MarkdownTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        // Overlay scrollers even with "Show scroll bars: Always" (no gutter by the divider).
        scroll.scrollerStyle = .overlay
        scroll.autohidesScrollers = true
        let old = scroll.documentView as! NSTextView
        let textView = MarkdownTextView(frame: old.frame, textContainer: old.textContainer)
        textView.autoresizingMask = old.autoresizingMask
        textView.isVerticallyResizable = true
        textView.minSize = old.minSize
        textView.maxSize = old.maxSize
        scroll.documentView = textView

        textView.isRichText = false
        textView.allowsUndo = true
        textView.font = .monospacedSystemFont(ofSize: 14, weight: .regular)
        textView.textColor = .labelColor
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 14, height: 18)
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 4
        textView.defaultParagraphStyle = paragraph
        textView.typingAttributes[.paragraphStyle] = paragraph
        textView.string = text
        textView.delegate = context.coordinator
        textView.onFormat = { [weak controller] in controller?.apply($0) }
        controller.textView = textView

        scroll.verticalRulerView = LineNumberRuler(textView: textView)
        scroll.hasVerticalRuler = true
        scroll.rulersVisible = true
        DispatchQueue.main.async { textView.window?.makeFirstResponder(textView) }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let textView = scroll.documentView as? NSTextView, textView.string != text else { return }
        let selection = textView.selectedRange()
        textView.string = text
        textView.setSelectedRange(NSRange(location: min(selection.location, (text as NSString).length), length: 0))
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>
        init(text: Binding<String>) { self.text = text }
        func textDidChange(_ notification: Notification) {
            guard let tv = notification.object as? NSTextView else { return }
            text.wrappedValue = tv.string
        }
    }
}

/// Toolbar ↔ text view bridge.
@MainActor
final class MarkdownEditorController: ObservableObject {
    weak var textView: NSTextView?

    func apply(_ command: MarkdownCommand) {
        guard let tv = textView else { return }
        let (newText, selection) = command.apply(tv.string, tv.selectedRange())
        // Through the text system so ⌘Z undoes it.
        let whole = NSRange(location: 0, length: (tv.string as NSString).length)
        if tv.shouldChangeText(in: whole, replacementString: newText) {
            tv.replaceCharacters(in: whole, with: newText)
            tv.didChangeText()
        }
        tv.setSelectedRange(selection)
        tv.window?.makeFirstResponder(tv)
    }
}

// MARK: - Window

/// Editor window: line-numbered source on the left (⌘B/⌘I/⌘K format), live preview on
/// the right, autosave (and save on close).
struct MarkdownEditorView: View {
    let title: String
    let save: (String) throws -> Void
    @State var text: String
    @State private var status = "Saved"
    @State private var saver: DebouncedSaver?
    @State private var showsPreview = true
    /// Editor share of the width (the rest is the preview); dragged, remembered.
    @AppStorage("markdownEditor.editorFraction") private var editorFraction = 0.5
    @State private var dragStart: CGFloat?
    @StateObject private var controller = MarkdownEditorController()

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { geo in
                let total = geo.size.width
                let editorWidth = showsPreview ? EditorSplit.clamp(editorFraction * total, total: total) : total
                HStack(spacing: 0) {
                    LineNumberedTextEditor(text: $text, controller: controller)
                        .frame(width: editorWidth)
                    if showsPreview {
                        SplitHandle { dx in
                            if dragStart == nil { dragStart = editorWidth }
                            editorFraction = EditorSplit.clamp(dragStart! + dx, total: total) / max(total, 1)
                        } onEnd: { dragStart = nil }
                        ScrollView {
                            // Fills its side: widening the preview widens the text.
                            MarkdownView(source: text)
                                .padding(.horizontal, 28)
                                .padding(.vertical, 22)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .background(Theme.panel)
                    }
                }
            }
            Divider()
            HStack {
                Text(MarkdownFormatting.stats(text))
                Spacer()
                Text(status)
                Button { showsPreview.toggle() } label: {
                    Image(systemName: "sidebar.right").frame(width: 18, height: 18).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(showsPreview ? Theme.accent : Theme.tertiary)
                .help(showsPreview ? "Hide preview" : "Show preview")
            }
            .font(.caption)
            .foregroundStyle(Theme.tertiary)
            .padding(.horizontal, 12)
            .frame(height: 24)
        }
        .background(Theme.content)
        .onAppear {
            saver = DebouncedSaver { [save] value in
                do { try save(value); status = "Saved" } catch { status = "Couldn't save: \(error.localizedDescription)" }
            }
        }
        .onChange(of: text) { _, new in status = "Editing…"; saver?.schedule(new) }
        .onDisappear { saver?.flush() }
    }

}

/// Editor/preview split limits.
enum EditorSplit {
    static let minEditor: CGFloat = 260
    static let minPreview: CGFloat = 240

    /// Editor width kept so both sides stay usable.
    static func clamp(_ editorWidth: CGFloat, total: CGFloat) -> CGFloat {
        let upper = max(minEditor, total - minPreview)
        return min(max(editorWidth, minEditor), upper)
    }
}

/// 1px divider with a wider invisible grab area; drag to resize.
struct SplitHandle: View {
    let onDrag: (CGFloat) -> Void
    let onEnd: () -> Void

    var body: some View {
        Theme.divider.frame(width: 1)
            .frame(maxHeight: .infinity)
            .padding(.horizontal, 3)
            .contentShape(Rectangle())
            .onHover { inside in if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() } }
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { onDrag($0.translation.width) }
                .onEnded { _ in onEnd() })
            .help("Drag to resize")
    }
}

/// One editor window per item; opening again brings it to the front.
@MainActor
enum MarkdownEditorWindows {
    private(set) static var windows: [String: NSWindow] = [:]
    private static var observers: [String: NSObjectProtocol] = [:]

    @discardableResult
    static func open(id: String, title: String, text: String, save: @escaping (String) throws -> Void) -> NSWindow {
        if let existing = windows[id] {
            existing.makeKeyAndOrderFront(nil)
            return existing
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1000, height: 680),
            styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        window.title = title.isEmpty ? "Markdown" : title
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 560, height: 360)
        window.contentViewController = NSHostingController(rootView: MarkdownEditorView(title: title, save: save, text: text))
        window.center()
        window.setFrameAutosaveName("MarkdownEditor")
        windows[id] = window
        observers[id] = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { _ in
            MainActor.assumeIsolated {
                windows[id] = nil
                if let token = observers.removeValue(forKey: id) { NotificationCenter.default.removeObserver(token) }
            }
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        return window
    }
}
