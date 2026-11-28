import AppKit
import SwiftUI
import Testing
@testable import MiniBrainUI

@Suite @MainActor struct SettingsWindowTests {
    @Test func settingsWindowIsResizableWithAMinimumSize() {
        let window = AppController.makeSettingsWindow(Color.clear.frame(minWidth: 600, maxWidth: .infinity, minHeight: 420, maxHeight: .infinity))
        #expect(window.styleMask.contains(.resizable))
        #expect(window.contentMinSize == AppController.settingsMinSize)
        #expect(window.frameAutosaveName == "MiniBrainSettings")
        window.setContentSize(NSSize(width: 900, height: 700))
        #expect(window.contentLayoutRect.size == NSSize(width: 900, height: 700)) // grows
    }
}
