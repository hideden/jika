import XCTest
@testable import JIKA

final class GuestInputFrameTests: XCTestCase {
    func testSupportedInputRoundTrips() throws {
        let inputs: [GuestInputFrame] = [
            .heldControls(.init(keys: [.w, .shiftLeft], mouse: [.primary, .secondary])), .heldControls(.init()),
            .wakeDisplay, .movePointer(x: 0, y: 1), .heldModifiers([]), .heldModifiers([.command, .option]),
            .systemAction(.missionControl), .systemAction(.previousDesktop), .systemAction(.nextDesktop),
            .modifiedPointer(.click, x: 0.5, y: 1, modifiers: [.command, .shift]),
            .modifiedPointer(.beginDrag, x: 1, y: 0, modifiers: [.option]),
            .click(x: 0, y: 1), .doubleClick(x: 0.5, y: 0.2), .secondaryClick(x: 1, y: 0),
            .beginDrag(x: 0.25, y: 0.75), .moveDrag(x: 0.5, y: 0.5), .endDrag(x: 0.8, y: 0.2),
            .scroll(x: 0.5, y: 0.5, deltaX: -120, deltaY: 120),
            .text("Café 👩‍💻"), .key(.returnKey, modifiers: []),
            .key(.leftArrow, modifiers: [.shift, .control, .option, .command])
        ]
        for input in inputs {
            XCTAssertTrue(input.isValid)
            XCTAssertEqual(GuestInputFrame.decode(try encode(input)), input)
        }
    }

    func testDefinitionPhysicalCodesAndInvalidHeldSnapshots() throws {
        XCTAssertEqual(GuestInputFrame.Key(keyboardCode: "Lang2"), .jisEisu)
        XCTAssertEqual(GuestInputFrame.Key(keyboardCode: "Lang1"), .jisKana)
        XCTAssertEqual(GuestInputFrame.Key(keyboardCode: "Numpad1"), .keypad1)
        XCTAssertEqual(GuestInputFrame.Key(keyboardCode: "KeyW"), .w)
        XCTAssertEqual(GuestInputFrame.Modifier(keyboardCode: "ControlRight"), .control)
        XCTAssertNil(GuestInputFrame.Key(keyboardCode: "SwitchApplication"))
        XCTAssertNil(GuestInputFrame.decode(try encode(.heldControls(.init(keys: [.w, .w])))))
        XCTAssertNil(GuestInputFrame.decode(try encode(.heldControls(.init(mouse: [.primary, .primary])))))
    }

    func testTrackpadSamplesValidateThreeOrFourStableContactsAndCoalesceOnlyMotion() throws {
        let contacts = (0..<4).map { TrackpadContact(id: UInt8($0), x: Double($0) / 4, y: 1) }
        let end = GuestInputFrame.trackpad(.init(phase: .ended, contacts: []))
        let cancel = GuestInputFrame.trackpad(.init(phase: .cancelled, contacts: []))
        for count in 3...4 {
            let points = Array(contacts.prefix(count))
            let begin = GuestInputFrame.trackpad(.init(phase: .began, contacts: points))
            let move = GuestInputFrame.trackpad(.init(phase: .moved, contacts: points.reversed()))
            let otherPoints = Array(contacts.prefix(count == 3 ? 4 : 3))
            let differentCount = GuestInputFrame.trackpad(.init(phase: .moved, contacts: otherPoints))
            for frame in [begin, move, end, cancel] {
                XCTAssertEqual(GuestInputFrame.decode(try encode(frame)), frame)
            }
            XCTAssertEqual(move.coalesced(after: move), move)
            for barrier in [begin, differentCount, end, cancel] {
                XCTAssertNil(move.coalesced(after: barrier))
                XCTAssertNil(barrier.coalesced(after: move))
            }
        }
        for invalid in [TrackpadContact(id: 3, x: -1, y: 0), TrackpadContact(id: 4, x: 0, y: 1), contacts[0]] {
            let frame = GuestInputFrame.trackpad(.init(phase: .moved, contacts: Array(contacts.prefix(3)) + [invalid]))
            XCTAssertNil(GuestInputFrame.decode(try encode(frame)))
        }
        XCTAssertFalse(GuestInputFrame.trackpad(.init(phase: .moved, contacts: [])).isValid)
        XCTAssertFalse(GuestInputFrame.trackpad(.init(phase: .began, contacts: Array(contacts.prefix(2)))).isValid)
        XCTAssertFalse(GuestInputFrame.trackpad(.init(phase: .moved, contacts: Array(contacts.suffix(3)))).isValid)
        XCTAssertFalse(GuestInputFrame.trackpad(.init(phase: .began, contacts: contacts + [.init(id: 4, x: 0, y: 1)])).isValid)
        XCTAssertFalse(GuestInputFrame.trackpad(.init(phase: .ended, contacts: contacts)).isValid)
    }

    func testRejectsInvalidPositionsAndScrollDeltas() throws {
        XCTAssertFalse(GuestInputFrame.beginDrag(x: .nan, y: 0).isValid)
        XCTAssertFalse(GuestInputFrame.scroll(x: 0, y: 0, deltaX: .infinity, deltaY: 0).isValid)
        let outside: [GuestInputFrame] = [
            .modifiedPointer(.click, x: 1.1, y: 0, modifiers: [.control]),
            .modifiedPointer(.doubleClick, x: 1, y: 0, modifiers: [.shift, .shift]), .heldModifiers([.command, .command]),
            .movePointer(x: -0.01, y: 0.5), .click(x: -0.01, y: 0), .doubleClick(x: 0, y: 1.01),
            .secondaryClick(x: 1.01, y: 0), .moveDrag(x: 0, y: -0.01),
            .endDrag(x: 0, y: 1.01), .scroll(x: 0, y: 0, deltaX: 0, deltaY: 0),
            .scroll(x: 0, y: 0, deltaX: -121, deltaY: 0), .scroll(x: 1.01, y: 0, deltaX: 0, deltaY: 1)
        ]
        for input in outside {
            XCTAssertFalse(input.isValid)
            XCTAssertNil(GuestInputFrame.decode(try encode(input)))
        }
    }

    func testPhysicalKeyMappingForSingleASCIICharacters() {
        for (text, key, shifted): (String, GuestInputFrame.Key, Bool) in [
            ("a", .a, false), ("V", .v, true), (" ", .space, false), ("1", .one, false),
            ("!", .one, true), ("{", .leftBracket, true), ("?", .slash, true), ("~", .grave, true),
            ("|", .backslash, true), ("_", .minus, true), ("\u{22}", .quote, true)
        ] {
            XCTAssertEqual(GuestInputFrame.Key.fromASCII(text)?.key, key)
            XCTAssertEqual(GuestInputFrame.Key.fromASCII(text)?.shifted, shifted)
        }
        for text in ["", "ab", JapaneseSample.text("kana.single"), "\n"] { XCTAssertNil(GuestInputFrame.Key.fromASCII(text)) }
    }

    func testFreeMovementCoalescesOnlyAdjacentFreePositions() {
        let move = GuestInputFrame.movePointer(x: 0.5, y: 0.5)
        let drag = GuestInputFrame.moveDrag(x: 0.25, y: 0.75)
        XCTAssertEqual(move.coalesced(after: .movePointer(x: 0, y: 1)), move)
        XCTAssertEqual(drag.coalesced(after: drag), drag)
        for barrier: GuestInputFrame in [.click(x: 0, y: 1), .beginDrag(x: 0, y: 1), .endDrag(x: 0, y: 1), .wakeDisplay] {
            XCTAssertNil(move.coalesced(after: barrier))
            XCTAssertNil(barrier.coalesced(after: move))
        }
        XCTAssertNil(move.coalesced(after: drag))
        XCTAssertNil(drag.coalesced(after: move))
    }

    func testAdjacentScrollAccumulatesOnlyWithinTheSameTargetDirectionAndPacketBound() {
        let first = GuestInputFrame.scroll(x: 0.1, y: 0.3, deltaX: 1, deltaY: 50)
        let next = GuestInputFrame.scroll(x: 0.1, y: 0.3, deltaX: 2, deltaY: 70)
        XCTAssertEqual(next.coalesced(after: first), .scroll(x: 0.1, y: 0.3, deltaX: 3, deltaY: 120))
        XCTAssertNil(next.coalesced(after: next))
        XCTAssertNil(next.coalesced(after: .scroll(x: 0.2, y: 0.3, deltaX: 1, deltaY: 1)))
        XCTAssertNil(next.coalesced(after: .scroll(x: 0.1, y: 0.3, deltaX: 0, deltaY: -1)))
        XCTAssertNil(next.coalesced(after: .click(x: 0.1, y: 0.3)))
    }

    func testRejectsInvalidTextKeysAndOversizedMessages() throws {
        let maximumText = String(repeating: "é", count: GuestInputFrame.maximumTextBytes / 2)
        XCTAssertEqual(GuestInputFrame.decode(try encode(.text(maximumText))), .text(maximumText))
        for text in ["", maximumText + "x", "a\u{0}", "a\u{7f}", "a\n", "a\u{2028}", "a\u{2029}"] {
            XCTAssertNil(GuestInputFrame.decode(try encode(.text(text))))
        }
        XCTAssertNil(GuestInputFrame.decode(try encode(.key(.tab, modifiers: [.shift, .shift]))))
        XCTAssertNil(GuestInputFrame.decode(#"{"key":{"_0":"arbitraryKey","modifiers":[]}}"#))
        XCTAssertNil(GuestInputFrame.decode(#"{"systemAction":{"_0":"unrecognized"}}"#))
        XCTAssertNil(GuestInputFrame.decode(#"{"key":{"_0":"tab","modifiers":["arbitraryModifier"]}}"#))
        XCTAssertNil(GuestInputFrame.decode(#"{"terminal":{"command":"echo hi"}}"#))
        let oversized = String(repeating: " ", count: GuestInputFrame.maximumBytes) + (try encode(.text("a")))
        XCTAssertNil(GuestInputFrame.decode(oversized))
    }

    private func encode(_ frame: GuestInputFrame) throws -> String {
        String(decoding: try JSONEncoder().encode(frame), as: UTF8.self)
    }
}
