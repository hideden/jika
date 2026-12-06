#if os(iOS)
import XCTest
@testable import JIKA

@MainActor
final class KeyboardLayoutSessionTests: XCTestCase {
    func testSelectingASlotSetAppliesItAsAWholeWithoutChangingTheOtherSessionOrDefault() throws {
        let name = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        let preferences = try XCTUnwrap(UserDefaults(suiteName: name))
        defer {
            preferences.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: directory)
        }
        let library = KeyboardLayoutLibrary(directory: directory, preferences: preferences)
        func addSet(_ name: String, device: String) throws -> KeyboardLayoutChoice {
            let set = try library.add(JSONSerialization.data(withJSONObject: [
                "version": 1, "name": name, "layouts": [
                    ["device": device, "orientation": "vertical", "compact": ["startPage": "main"],
                     "pages": ["main": ["heightPercent": 22, "size": [1, 1],
                                        "keys": [["id": "close", "label": "閉じる", "rect": [0, 0, 1, 1], "tap": ["app": "hideKeyboard"]]]]]]
                ]
            ]))
            return try XCTUnwrap(library.choice(fileID: set.id))
        }
        let phone = try addSet("hideden-iphone-custom", device: "iphone")
        let pad = try addSet("hideden-ipad-JP109", device: "ipad")
        let terminal = KeyboardLayoutSession(.terminal)
        let desktop = KeyboardLayoutSession(.screen)
        let otherTerminal = KeyboardLayoutSession(.terminal)

        XCTAssertNil(terminal.effectiveChoice(in: library))
        library.setDefault(phone, for: .terminal)
        library.setDefault(pad, for: .screen)
        XCTAssertEqual(terminal.effectiveChoice(in: library), phone)
        XCTAssertEqual(desktop.effectiveChoice(in: library), pad)

        terminal.selection = .imported(pad)
        XCTAssertEqual(terminal.effectiveChoice(in: library), pad)
        XCTAssertEqual(otherTerminal.effectiveChoice(in: library), phone)
        XCTAssertEqual(library.defaultChoice(for: .terminal), phone)

        desktop.selection = .builtIn
        XCTAssertNil(desktop.effectiveChoice(in: library))
        desktop.reset()
        XCTAssertEqual(desktop.effectiveChoice(in: library), pad)

        terminal.reset()
        XCTAssertEqual(terminal.selection, .useDefault)
        XCTAssertEqual(terminal.effectiveChoice(in: library), phone)
        library.setDefault(pad, for: .terminal)
        XCTAssertEqual(otherTerminal.effectiveChoice(in: library), pad)

        desktop.selection = .imported(phone)
        try library.remove(phone.fileID)
        XCTAssertEqual(desktop.effectiveChoice(in: library), pad)
        try library.remove(pad.fileID)
        XCTAssertNil(terminal.effectiveChoice(in: library))
        XCTAssertNil(desktop.effectiveChoice(in: library))
    }
}
#endif
