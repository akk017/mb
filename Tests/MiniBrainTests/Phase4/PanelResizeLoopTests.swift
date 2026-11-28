import AppKit
import SwiftUI
import Testing
@testable import MiniBrainUI

/// Crash after drops: the panel moved itself synchronously inside SwiftUI's
/// animated resize, re-entering layout until the stack overflowed.
@Suite @MainActor struct PanelResizeLoopTests {
    @Test func resizeDoesNotMoveTheWindowSynchronously() {
        let panel = DropBoxPanel(content: Text("x").frame(width: 220, height: 160))
        panel.anchor = .center
        panel.setFrameOrigin(NSPoint(x: 5, y: 5))
        NotificationCenter.default.post(name: NSWindow.didResizeNotification, object: panel)
        #expect(panel.frame.origin == NSPoint(x: 5, y: 5)) // not moved inside the resize
        #expect(panel.repositionPending)
        // A burst of resizes queues one move.
        for _ in 0..<50 { NotificationCenter.default.post(name: NSWindow.didResizeNotification, object: panel) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        #expect(!panel.repositionPending)
        #expect(panel.frame.origin != NSPoint(x: 5, y: 5)) // re-pinned afterwards
    }

    @Test func repositionIsIdempotent() {
        let panel = DropBoxPanel(content: Text("x").frame(width: 220, height: 160))
        panel.reposition(.center)
        let first = panel.frame.origin
        panel.reposition(.center)
        #expect(panel.frame.origin == first)
        #expect(first.x == first.x.rounded() && first.y == first.y.rounded())
    }
}
