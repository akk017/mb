import AppKit
import SwiftUI
import Testing
@testable import MiniBrainUI

@Suite(.serialized) @MainActor struct SettingsWindowTests {
    @Test func settingsWindowIsResizableWithAMinimumSize() {
        let window = AppController.makeSettingsWindow(Color.clear.frame(minWidth: AppController.settingsMinSize.width, maxWidth: .infinity, minHeight: 420, maxHeight: .infinity))
        #expect(window.styleMask.contains(.resizable))
        #expect(window.contentMinSize == AppController.settingsMinSize)
        #expect(window.frameAutosaveName == "MiniBrainSettings")
        window.setContentSize(NSSize(width: 900, height: 700))
        #expect(window.contentLayoutRect.size == NSSize(width: 900, height: 700)) // grows
    }

    /// Too narrow, macOS moves the tabs into a "»" menu.
    @Test func allTabsFitAtTheSmallestSize() throws {
        let preferences = AppPreferences(defaults: makeDefaults())
        let view = SettingsView(preferences: preferences, navigation: SettingsNavigation(),
                                shortcuts: ShortcutSettings(preferences: preferences, registrar: FakeHotkeyRegistrar()),
                                types: nil, storage: nil, onPositionChange: {})
        let window = AppController.makeSettingsWindow(view)
        window.setFrameAutosaveName("")
        defer { window.orderOut(nil) }
        window.orderFront(nil)
        window.setContentSize(AppController.settingsMinSize)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        let toolbar = try #require(window.toolbar)
        #expect(toolbar.items.count == 1)
        #expect(toolbar.visibleItems?.count == 1)
    }

    /// Saved by a version whose minimum was smaller.
    @Test func aSavedSmallerWindowIsWidened() {
        let key = "NSWindow Frame MiniBrainSettings", saved = UserDefaults.standard.string(forKey: key)
        defer { UserDefaults.standard.set(saved, forKey: key) }
        UserDefaults.standard.set("100 100 600 500 0 0 1512 949", forKey: key)
        let window = AppController.makeSettingsWindow(Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity))
        #expect(window.contentLayoutRect.width == AppController.settingsMinSize.width)
        #expect(window.frame.height == 500)
        window.setFrameAutosaveName("")
    }
}
