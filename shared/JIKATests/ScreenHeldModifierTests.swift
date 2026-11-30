#if os(iOS)
import Combine
import XCTest
@testable import JIKA

@MainActor
final class ScreenHeldModifierTests: XCTestCase {
    func testUsingCommandForOneKeyOrClickDoesNotRequireOpeningPalette() {
        var frames = [GuestInputFrame]()
        let input = ScreenAccessoryInput { frames.append($0) }
        input.tap(.command, showCommands: false)
        XCTAssertFalse(input.showsCommands)
        input.send(.key(.c, modifiers: []))
        input.tap(.command, showCommands: false)
        input.send(.click(x: 0.2, y: 0.4))
        input.send(.key(.c, modifiers: []))
        XCTAssertEqual(frames, [.key(.c, modifiers: [.command]),
                                .modifiedPointer(.click, x: 0.2, y: 0.4, modifiers: [.command]),
                                .key(.c, modifiers: [])])
    }

    func testReleasingTouchedCommandPreservesLockAndRevocationClearsBoth() {
        var frames = [GuestInputFrame]()
        let input = ScreenAccessoryInput { frames.append($0) }
        var uses = 0
        let observation = input.pressedModifiersConsumed.sink { uses += 1 }
        defer { observation.cancel() }
        input.setPressedModifiers([.command])
        input.send(.movePointer(x: 0.2, y: 0.3))
        XCTAssertEqual(uses, 0)
        input.send(.click(x: 0.2, y: 0.3))
        XCTAssertEqual(uses, 1)
        input.tap(.command, count: 2, showCommands: false)
        input.setPressedModifiers([])
        input.setPressedModifiers([.shift])
        input.send(.key(.tab, modifiers: []))
        input.releaseAll()
        input.setPressedModifiers([])
        XCTAssertEqual(frames, [.heldModifiers([.command]), .movePointer(x: 0.2, y: 0.3), .click(x: 0.2, y: 0.3),
                                .heldModifiers([.shift, .command]), .key(.tab, modifiers: []), .heldModifiers([])])
        XCTAssertEqual(input.state(of: .command), .off)
    }
}
#endif
