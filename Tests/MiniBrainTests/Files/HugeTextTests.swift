import AppKit
import Foundation
import SwiftUI
import Testing
@testable import MiniBrainCore
@testable import MiniBrainUI

/// A 157 MB HTML saved as a text item crashed layout (stack overflow).
/// Huge text is now saved as a file, and display is always capped.
@Suite struct HugeTextCaptureTests {
    @Test func hugeTextOrHTMLBecomesAFileWithNothingLost() throws {
        let big = String(repeating: "walnut desk ", count: 300_000) // ~3.6 MB
        let text = try TypeDetector.detect(.plainText(big))
        #expect(text.type == .file)
        #expect(text.data == Data(big.utf8))                  // all of it kept
        #expect(text.fileExtension == "txt")
        #expect(text.content.utf8.count <= TypeDetector.maxIndexedTextBytes) // searchable prefix
        let html = try TypeDetector.detect(CapturePayload(html: "<p>" + big + "</p>", suggestedName: "Sheet.html"))
        #expect(html.type == .file && html.fileExtension == "html" && html.title == "Sheet.html")
    }

    @Test func normalTextIsUnchanged() throws {
        #expect(try TypeDetector.detect(.plainText("short note")).type == .text)
    }
}

@Suite @MainActor struct HugeTextDisplayTests {
    @Test func displayTextIsCapped() {
        let huge = String(repeating: "x", count: 5_000_000)
        let (shown, hidden) = DisplayText.capped(huge, limit: 1000)
        #expect(shown.count == 1000)
        #expect(hidden == 4_999_000)
        #expect(DisplayText.capped("small", limit: 1000) == ("small", 0))
    }

    @Test func hugeTextItemRendersWithoutBlowingUp() throws {
        let item = Item(type: .text, title: "big", content: String(repeating: "line of text\n", count: 400_000), createdAt: Date())
        let host = NSHostingView(rootView: Thumbnail(item: item, thumbnail: nil).frame(width: 300, height: 170))
        host.layoutSubtreeIfNeeded()
        #expect(host.fittingSize.height > 0)
        let md = Item(type: .markdown, title: "big", content: String(repeating: "- item\n", count: 400_000), createdAt: Date())
        let mdHost = NSHostingView(rootView: Thumbnail(item: md, thumbnail: nil).frame(width: 300, height: 170))
        mdHost.layoutSubtreeIfNeeded()
        #expect(mdHost.fittingSize.height > 0)
    }
}

@Suite struct DisplayTextSpeedTests {
    @Test func cappingAHugeStringIsFast() {
        let huge = String(repeating: "é", count: 20_000_000) // multi-byte, 40 MB
        let start = Date()
        for _ in 0..<20 { _ = DisplayText.capped(huge, limit: DisplayText.card) }
        #expect(Date().timeIntervalSince(start) < 0.5)
    }
}
