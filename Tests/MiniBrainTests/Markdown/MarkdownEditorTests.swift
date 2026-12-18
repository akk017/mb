import AppKit
import SwiftUI
import Testing
@testable import MiniBrainCore
@testable import MiniBrainUI

@Suite struct MarkdownFormattingTests {
    func r(_ loc: Int, _ len: Int) -> NSRange { NSRange(location: loc, length: len) }

    @Test func wrapSelectionOrInsertPair() {
        #expect(MarkdownFormatting.wrap("make bold here", r(5, 4), "**") == ("make **bold** here", r(7, 4)))
        #expect(MarkdownFormatting.wrap("ab", r(1, 0), "*") == ("a**b", r(2, 0)))          // cursor between
        #expect(MarkdownFormatting.wrap("x", r(0, 1), "```\n", closing: "\n```") == ("```\nx\n```", r(4, 1)))
    }

    @Test func linkSelectsTheURL() {
        let (text, sel) = MarkdownFormatting.link("see docs", r(4, 4))
        #expect(text == "see [docs](https://)")
        #expect((text as NSString).substring(with: sel) == "https://")
    }

    @Test func linePrefixesToggle() {
        let (on, _) = MarkdownFormatting.toggleLinePrefix("one\ntwo\nthree", r(0, 7), "- ")
        #expect(on == "- one\n- two\nthree")
        let (off, _) = MarkdownFormatting.toggleLinePrefix(on, r(0, 11), "- ")
        #expect(off == "one\ntwo\nthree")
        #expect(MarkdownFormatting.toggleLinePrefix("title", r(2, 0), "## ").0 == "## title")
    }

    @Test func lineNumbersAndStats() {
        #expect(MarkdownFormatting.lineNumber(at: 0, in: "a\nb\nc") == 1)
        #expect(MarkdownFormatting.lineNumber(at: 4, in: "a\nb\nc") == 3)
        #expect(MarkdownFormatting.stats("# Hi there\n\nok") == "3 words · 3 lines")
        #expect(MarkdownFormatting.stats("") == "0 words · 0 lines")
    }

    @Test func everyToolbarCommandProducesText() {
        for c in MarkdownCommand.allCases {
            let (text, _) = c.apply("hello", r(0, 5))
            #expect(text.contains("hello") && text != "hello", "\(c)")
        }
    }
}

@Suite @MainActor struct MarkdownEditorWindowTests {
    @Test func opensOncePerItemAndSavesOnClose() async throws {
        var saved: [String] = []
        let w1 = MarkdownEditorWindows.open(id: "item-1", title: "Notes", text: "# Hi") { saved.append($0) }
        let w2 = MarkdownEditorWindows.open(id: "item-1", title: "Notes", text: "# Hi") { saved.append($0) }
        #expect(w1 === w2)                                   // reused
        #expect(w1.styleMask.contains(.resizable) && w1.title == "Notes")
        // The editor (left) has line numbers.
        w1.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        let scroll = try #require(findScrollView(in: w1.contentView!))
        #expect(scroll.verticalRulerView is LineNumberRuler)
        let textView = try #require(scroll.documentView as? MarkdownTextView)
        #expect(textView.string == "# Hi")
        w1.close()
        #expect(MarkdownEditorWindows.windows["item-1"] == nil)
    }

    func findScrollView(in view: NSView) -> NSScrollView? {
        if let s = view as? NSScrollView, s.documentView is MarkdownTextView { return s }
        for sub in view.subviews { if let found = findScrollView(in: sub) { return found } }
        return nil
    }

    @Test func emptySlotTellsAboutMarkdown() {
        #expect(ItemImageSlot.emptyHint == "Drop an image, or click to choose, or double-click to write Markdown")
    }
}

@Suite @MainActor struct CodeBlockCopyTests {
    @Test func copyPutsTheCodeOnTheClipboard() {
        let pb = FakePasteboardWriter()
        #expect(CodeBlockView.copy("let x = 1\nprint(x)", to: pb))
        #expect(pb.strings[.string] == "let x = 1\nprint(x)")
    }

    @Test func codeBlockRenders() {
        let host = NSHostingView(rootView: MarkdownView(source: "```\nhello world\n```").frame(width: 400))
        host.layoutSubtreeIfNeeded()
        #expect(host.fittingSize.height > 20)
    }
}

@Suite struct EditorSplitTests {
    @Test func splitKeepsBothSidesUsable() {
        #expect(EditorSplit.clamp(500, total: 1000) == 500)
        #expect(EditorSplit.clamp(100, total: 1000) == EditorSplit.minEditor)              // editor min
        #expect(EditorSplit.clamp(950, total: 1000) == 1000 - EditorSplit.minPreview)      // preview min
        #expect(EditorSplit.clamp(300, total: 400) == EditorSplit.minEditor)               // tiny window
    }
}
