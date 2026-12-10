import XCTest
@testable import JIKA

@MainActor
final class TerminalAccessoryLayoutTests: XCTestCase {
    func testDefaultToolbarOrderAndOptionalKeys() {
        let expected = [
            "ctrl", "escape", "tab", "backtab", "left", "down", "up", "right",
            "/", "-", "|", "~", "_", "\\", "alt", "`", "home", "end", "pageUp", "pageDown",
            "(", ")", "[", "]", "{", "}", "<", ">", "\"", "'"
        ]
        let layout = TerminalAccessoryLayout.standard
        XCTAssertEqual(layout.visibleIDs, expected)
        XCTAssertEqual(Set(layout.order).count, layout.order.count)
        XCTAssertTrue(Set(ProgrammingAccessory.symbols).isSubset(of: layout.order))
        XCTAssertTrue(layout.hidden.contains("shortcuts"))
        XCTAssertTrue(layout.hidden.contains("space"))
        XCTAssertTrue(layout.hidden.contains("#"))
        XCTAssertTrue(layout.hidden.contains("insert"))
        XCTAssertTrue((1...12).allSatisfy { layout.hidden.contains("f\($0)") })
    }

    func testReorderingAndTogglingSurviveRelaunchAndRestore() throws {
        let suite = "TerminalAccessoryLayoutTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = TerminalAccessoryPreferences(defaults: defaults)
        var layout = preferences.layout
        let shortcuts = try XCTUnwrap(layout.order.firstIndex(of: "shortcuts"))
        layout.move(from: IndexSet(integer: shortcuts), to: 0)
        layout.setVisible(true, id: "shortcuts")
        layout.setVisible(false, id: "ctrl")
        preferences.save(layout)
        let relaunched = TerminalAccessoryPreferences(defaults: defaults)
        XCTAssertEqual(relaunched.layout.visibleIDs, ["shortcuts"] + TerminalAccessoryLayout.defaultIDs.dropFirst())
        var editing = relaunched.layout
        editing.setVisible(true, id: "ctrl")
        XCTAssertEqual(Array(editing.visibleIDs.prefix(2)), ["shortcuts", "ctrl"])
        for id in editing.order { editing.setVisible(false, id: id) }
        relaunched.save(editing)
        XCTAssertTrue(TerminalAccessoryPreferences(defaults: defaults).layout.visibleIDs.isEmpty)
        relaunched.save(.standard)
        XCTAssertEqual(TerminalAccessoryPreferences(defaults: defaults).layout, .standard)
    }

    func testLayoutDropsDuplicatesAndUnknownKeys() {
        let layout = TerminalAccessoryLayout(order: ["gone", "alt", "alt", "ctrl"], hidden: ["ctrl", "gone"])
        XCTAssertEqual(Array(layout.order.prefix(2)), ["alt", "ctrl"])
        XCTAssertEqual(layout.order.count, TerminalAccessoryLayout.keys.count)
        XCTAssertTrue(layout.hidden.contains("ctrl"))
        XCTAssertFalse(layout.hidden.contains("gone"))
        XCTAssertTrue(layout.hidden.contains("f12"))
        XCTAssertFalse(layout.hidden.contains("tab"))
    }

    func testScreenClosedRowDefaultsAndIndependentCustomization() throws {
        let suite = "ScreenClosedRowTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func screen() -> TerminalAccessoryPreferences {
            TerminalAccessoryPreferences(scope: .screenClosed, defaults: defaults)
        }
        func terminal() -> TerminalAccessoryPreferences {
            TerminalAccessoryPreferences(defaults: defaults)
        }

        let expected = ["dictation", "paste", "escape", "left", "down", "up", "right", "commandEnter", "enter"]
        let original = screen().layout
        XCTAssertEqual(original.visibleIDs, expected)
        XCTAssertFalse(terminal().layout.order.contains("commandEnter"))
        let previousOrder = original.order.filter { !["dictation", "paste"].contains($0) }
        let migrated = TerminalAccessoryLayout(scope: .screenClosed, order: previousOrder, hidden: original.hidden)
        XCTAssertEqual(migrated.visibleIDs, expected)
        var customizedOrder = previousOrder
        customizedOrder.insert("dictation", at: 2)
        let customized = TerminalAccessoryLayout(scope: .screenClosed, order: customizedOrder, hidden: original.hidden)
        XCTAssertEqual(Array(customized.visibleIDs.prefix(4)), ["escape", "dictation", "paste", "left"])
        var terminalLayout = terminal().layout
        terminalLayout.setVisible(false, id: "ctrl")
        terminal().save(terminalLayout)
        XCTAssertEqual(screen().layout, original)

        var edited = original
        let enter = try XCTUnwrap(edited.order.firstIndex(of: "enter"))
        edited.move(from: IndexSet(integer: enter), to: 0)
        edited.setVisible(true, id: "tab")
        screen().save(edited)
        XCTAssertEqual(screen().layout.visibleIDs,
                       ["enter", "dictation", "paste", "escape", "tab", "left", "down", "up", "right", "commandEnter"])

        for id in edited.order { edited.setVisible(false, id: id) }
        screen().save(edited)
        XCTAssertTrue(screen().layout.visibleIDs.isEmpty)
        screen().save(original)
        XCTAssertEqual(screen().layout.visibleIDs, expected)
        XCTAssertEqual(terminal().layout, terminalLayout)

        // A row saved before Tab and ⇧Tab left the defaults loses them once; a later choice to show Tab is kept.
        let legacy = ["dictation", "paste", "escape", "tab", "backtab", "left", "down", "up", "right", "commandEnter", "enter"]
        defaults.set(["order": legacy, "hidden": ["enter"]], forKey: TerminalAccessoryLayout.Scope.screenClosed.storageKey)
        var upgraded = screen().layout
        XCTAssertEqual(upgraded.visibleIDs, ["dictation", "paste", "escape", "left", "down", "up", "right", "commandEnter"])
        upgraded.setVisible(true, id: "tab")
        screen().save(upgraded)
        XCTAssertTrue(screen().layout.visibleIDs.contains("tab"))
    }
}
