import AppKit
import Carbon.HIToolbox
import XCTest
@testable import JIKA

final class MacScreenShortcutPreferencesTests: XCTestCase {
    func testDefaultCustomDisabledAndRestoredHostAssignments() throws {
        let suite = "JIKA.ScreenShortcuts." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func shortcut(_ action: ScreenSystemAction) -> MacScreenShortcut? {
            MacScreenShortcutPreferences.shortcut(for: action, in: defaults)
        }
        XCTAssertEqual(shortcut(.previousDesktop)?.label, "⌃←")
        XCTAssertEqual(shortcut(.nextDesktop)?.label, "⌃→")
        XCTAssertEqual(shortcut(.missionControl)?.label, "⌃↑")

        let key = MacScreenShortcutPreferences.storageKey(for: .missionControl)
        let custom = MacScreenShortcut(keyCode: CGKeyCode(kVK_F12), modifierFlags: [.option], keyLabel: "F12")
        defaults.set(try JSONEncoder().encode(custom), forKey: key)
        XCTAssertEqual(shortcut(.missionControl), custom)
        defaults.set(try JSONEncoder().encode(nil as MacScreenShortcut?), forKey: key)
        XCTAssertNil(shortcut(.missionControl))
        XCTAssertEqual(shortcut(.nextDesktop)?.label, "⌃→")
        defaults.removeObject(forKey: key)
        XCTAssertEqual(shortcut(.missionControl)?.label, "⌃↑")
    }

    func testRecorderCombinesClickedAndHeldModifiersButIgnoresIncidentalFlags() throws {
        let left = String(NSEvent.SpecialKey.leftArrow.unicodeScalar)
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                                                   modifierFlags: [.command, .numericPad, .function, .capsLock],
                                                   timestamp: 0, windowNumber: 0, context: nil, characters: left,
                                                   charactersIgnoringModifiers: left, isARepeat: false,
                                                   keyCode: CGKeyCode(kVK_LeftArrow)))
        let recorded = MacScreenShortcut(event: event, selectedModifiers: [.command, .option])
        XCTAssertEqual(recorded.keyCode, CGKeyCode(kVK_LeftArrow))
        XCTAssertEqual(recorded.modifiers, [.option, .command])
        XCTAssertEqual(recorded.flags, [.maskAlternate, .maskCommand])
        XCTAssertEqual(recorded.label, "⌥⌘←")
    }
}
