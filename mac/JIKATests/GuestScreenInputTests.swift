import AppKit
import Carbon.HIToolbox
import CoreGraphics
import XCTest
@testable import JIKA

@MainActor
final class GuestScreenInputTests: XCTestCase {
    func testAuxiliaryClicksUseTheRemoteMouseButtonNumber() throws {
        let source = try XCTUnwrap(CGEventSource(stateID: .privateState))
        let actions: [GuestScreenInput.PointerAction] = [.middleClick, .backClick, .forwardClick]
        for (index, action) in actions.enumerated() {
            let events = try XCTUnwrap(GuestScreenInput.pointerEvents(for: action, at: CGPoint(x: 20, y: 30), source: source))
            XCTAssertEqual(events.map(\.type), [.otherMouseDown, .otherMouseUp])
            XCTAssertEqual(events.map { $0.getIntegerValueField(.mouseEventButtonNumber) }, [Int64(index + 2), Int64(index + 2)])
        }
    }

    private let click = GuestInputFrame.click(x: 0.25, y: 0.5)

    func testTypingAfterLeftArrowDoesNotInheritItsFlags() throws {
        let source = try XCTUnwrap(CGEventSource(stateID: .privateState))
        for down in [true, false] {
            let arrow = try XCTUnwrap(GuestScreenInput.keyboardEvent(CGKeyCode(kVK_LeftArrow), down: down, flags: [], source: source))
            XCTAssertEqual(arrow.flags, [.maskSecondaryFn, .maskNumericPad])
            arrow.postToPid(ProcessInfo.processInfo.processIdentifier)
        }

        for letter in "imiaitekini" {
            let key = try XCTUnwrap(GuestInputFrame.Key(rawValue: String(letter)))
            for down in [true, false] {
                let event = try XCTUnwrap(GuestScreenInput.keyboardEvent(key.virtualCode, down: down, flags: [], source: source))
                XCTAssertEqual(event.flags, [], "Unexpected modifiers on \(letter)")
            }
        }

        let neutral = try XCTUnwrap(CGEventSource(stateID: .privateState))
        for key: GuestInputFrame.Key in [.e, .f1, .keypad1, .leftArrow] {
            let reference = try XCTUnwrap(CGEvent(keyboardEventSource: neutral, virtualKey: key.virtualCode, keyDown: true))
            let intrinsic = reference.flags.intersection([.maskSecondaryFn, .maskNumericPad])
            let event = try XCTUnwrap(GuestScreenInput.keyboardEvent(key.virtualCode, down: true, flags: .maskShift, source: source))
            XCTAssertEqual(event.flags, intrinsic.union(.maskShift), "\(key)")
        }
    }

    func testPhysicalKeyboardKeysRoundTripThroughScreenControl() throws {
        for key in GuestInputFrame.Key.allCases where key.modifier == nil {
            let captured = try XCTUnwrap(GuestInputFrame.Key(virtualCode: key.virtualCode))
            let frame = GuestInputFrame.key(captured, modifiers: [.shift])
            let wire = String(decoding: try JSONEncoder().encode(frame), as: UTF8.self)
            XCTAssertEqual(GuestInputFrame.decode(wire), .key(key, modifiers: [.shift]))
        }
        XCTAssertEqual(GuestInputFrame.Key(virtualCode: CGKeyCode(kVK_JIS_Eisu)), .jisEisu)
        XCTAssertEqual(GuestInputFrame.Key(virtualCode: CGKeyCode(kVK_JIS_Kana)), .jisKana)
        XCTAssertEqual(GuestInputFrame.Key(virtualCode: CGKeyCode(kVK_ANSI_KeypadEnter)), .keypadEnter)
        XCTAssertEqual(GuestInputFrame.Key(virtualCode: CGKeyCode(kVK_F12)), .f12)
        // Lowercase function-key IDs belong to the iOS accessory's browser-key handler.
        XCTAssertNil(GuestInputFrame.Key(rawValue: "f12"))
        XCTAssertEqual(GuestInputFrame.Key(rawValue: "F12"), .f12)
        XCTAssertNil(GuestInputFrame.Key(virtualCode: CGKeyCode(kVK_Command)))
        XCTAssertNil(GuestInputFrame.Key(virtualCode: .max))
    }

    func testDefinitionPressesHoldMultipleKeysAndMouseUntilIndividualRelease() throws {
        let fixture = Fixture()
        let input = fixture.makeInput()
        fixture.cursor = fixture.display.point(x: 0.4, y: 0.3)
        let held = GuestInputFrame.heldControls(.init(keys: [.w, .shiftLeft], mouse: [.primary, .secondary]))
        XCTAssertEqual(input.handle(held), .revoked(.missingGrant))
        XCTAssertTrue(input.grant(on: fixture.display))
        XCTAssertEqual(input.handle(held), .applied)
        XCTAssertEqual(input.handle(held), .applied)
        XCTAssertEqual(fixture.posts.count, 4)
        guard case .physicalKey(.shiftLeft, true, [.shift], _) = fixture.posts[0].event,
              case .physicalKey(.w, true, [.shift], _) = fixture.posts[1].event else { return XCTFail("missing chord") }
        XCTAssertEqual(fixture.pointerActions, [.down, .rightDown])
        XCTAssertEqual(input.handle(.heldControls(.init(keys: [.w], mouse: [.secondary]))), .applied)
        XCTAssertEqual(input.handle(.key(.space, modifiers: [])), .applied)
        XCTAssertEqual(input.handle(.movePointer(x: 0.4, y: 0.3)), .applied)
        input.revoke()
        XCTAssertFalse(input.hasHeldControls)
        XCTAssertEqual(fixture.pointerActions, [.down, .rightDown, .up, .rightDrag, .rightUp])
        guard case .physicalKey(.w, false, [], _) = fixture.posts.last?.event else { return XCTFail("W still held") }
    }

    func testDefinitionControlsReleaseIfFocusChangesWhileFingerIsStillDown() async throws {
        let fixture = Fixture()
        let input = fixture.makeInput()
        fixture.cursor = fixture.display.point(x: 0.5, y: 0.5)
        XCTAssertTrue(input.grant(on: fixture.display))
        let held = GuestInputFrame.heldControls(.init(keys: [.w], mouse: [.primary]))
        XCTAssertEqual(input.handle(held), .applied)
        fixture.keyboardTarget = .sessionKeyboard(focusedPID: Fixture.ordinaryPID + 1)
        let deadline = ContinuousClock.now + .seconds(2)
        while input.hasHeldControls, .now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(input.hasHeldControls)
        XCTAssertEqual(input.handle(held), .applied)
        XCTAssertFalse(input.hasHeldControls)
        XCTAssertEqual(input.handle(.heldControls(.init())), .applied)
        XCTAssertEqual(input.handle(held), .applied)
        XCTAssertTrue(input.hasHeldControls)
        input.revoke()
    }

    func testDefinitionButtonsRespectPointerProtectionAndHoldOwnershipAcrossPeers() {
        let fixture = Fixture()
        let first = fixture.makeInput()
        let second = fixture.makeInput()
        fixture.cursor = fixture.display.point(x: 0.5, y: 0.4)
        XCTAssertTrue(first.grant(on: fixture.display))
        XCTAssertTrue(second.grant(on: fixture.display))
        let held = GuestInputFrame.heldControls(.init(keys: [.w], mouse: [.primary]))
        fixture.blocksJIKA = true
        fixture.localPointerTarget = { _ in true }
        XCTAssertEqual(first.handle(held), .temporarilyUnavailable(.jikaControlBlocked))
        XCTAssertFalse(first.hasHeldControls)
        XCTAssertTrue(fixture.posts.isEmpty)
        fixture.localPointerTarget = { _ in false }
        XCTAssertEqual(first.handle(held), .applied)
        XCTAssertEqual(second.handle(held), .temporarilyUnavailable(.inputInUse))
        XCTAssertEqual(second.handle(.heldControls(.init())), .applied)
        XCTAssertTrue(first.hasHeldControls)
        first.releaseAllInput()
        XCTAssertEqual(second.handle(held), .applied)
        second.revoke()
        XCTAssertEqual(fixture.pointerActions, [.down, .up, .down, .up])
    }

    func testLatchedAndPhysicalShiftReleaseOnlyAfterBothOwnersRelease() {
        let fixture = Fixture()
        let input = fixture.makeInput()
        XCTAssertTrue(input.grant(on: fixture.display))
        XCTAssertEqual(input.handle(.heldModifiers([.shift])), .applied)
        XCTAssertEqual(input.handle(.heldControls(.init(keys: [.shiftLeft]))), .applied)
        XCTAssertEqual(input.handle(.heldModifiers([])), .applied)
        XCTAssertEqual(fixture.posts.count, 1)
        XCTAssertEqual(input.handle(.heldControls(.init())), .applied)
        XCTAssertEqual(fixture.posts.count, 2)
        guard case .physicalKey(.shiftLeft, false, [], _) = fixture.posts.last?.event else { return XCTFail("Shift still held") }
    }

    private func swipe(_ phase: TrackpadContactFrame.Phase, count: UInt8 = 4, y: Double = 0.5) -> GuestInputFrame {
        let contacts = phase == .began || phase == .moved
            ? (0..<count).map { TrackpadContact(id: $0, x: Double($0) / Double(count), y: y) } : []
        return .trackpad(.init(phase: phase, contacts: contacts))
    }

    func testDirectSwipesRequireAnOperationalTrackpadAndGrant() {
        let fixture = Fixture()
        let input = fixture.makeInput()
        XCTAssertEqual(input.handle(swipe(.began)), .revoked(.missingGrant))
        XCTAssertFalse(input.supportsDirectSwipes)
        fixture.trusted = false
        XCTAssertFalse(input.grant(on: fixture.display))
        XCTAssertEqual(fixture.trackpadOpens, 0)
        fixture.trusted = true
        XCTAssertTrue(input.grant(on: fixture.display))
        XCTAssertFalse(input.supportsDirectSwipes)
        XCTAssertEqual(input.handle(swipe(.began)), .temporarilyUnavailable(.invalidGestureState))

        fixture.trackpadAvailable = true
        fixture.cursor = fixture.display.point(x: 0.5, y: 0.5)
        XCTAssertTrue(input.grant(on: fixture.display))
        XCTAssertTrue(input.supportsDirectSwipes)
        XCTAssertEqual(input.handle(swipe(.moved)), .temporarilyUnavailable(.invalidGestureState))
        XCTAssertTrue(fixture.contacts.isEmpty)
        for count: UInt8 in [3, 4] {
            XCTAssertEqual(input.handle(swipe(.began, count: count)), .applied)
            XCTAssertEqual(input.handle(swipe(.moved, count: count, y: 0.25)), .applied)
            XCTAssertEqual(fixture.contacts.last?.map(\.y), Array(repeating: 0.25, count: Int(count)))
            XCTAssertEqual(input.handle(swipe(.ended)), .applied)
        }
        XCTAssertEqual(fixture.contacts.map(\.count), [3, 3, 0, 4, 4, 0])
        XCTAssertEqual(input.handle(swipe(.began, count: 3)), .applied)
        XCTAssertEqual(input.handle(swipe(.moved, count: 4)), .temporarilyUnavailable(.invalidGestureState))
        XCTAssertEqual(fixture.contacts.suffix(2).map(\.count), [3, 0])
        XCTAssertTrue(fixture.posts.isEmpty)
        input.revoke()
        XCTAssertFalse(input.supportsDirectSwipes)
        XCTAssertEqual(fixture.trackpadCloses, 1)
    }

    func testHeldContactsReleaseOnInterruptionPermissionLossAndPeerConflict() {
        let fixture = Fixture()
        fixture.trackpadAvailable = true
        fixture.cursor = fixture.display.point(x: 0.5, y: 0.5)
        let first = fixture.makeInput()
        let second = fixture.makeInput()
        XCTAssertTrue(first.grant(on: fixture.display))
        XCTAssertTrue(second.grant(on: fixture.display))
        XCTAssertEqual(first.handle(swipe(.began)), .applied)
        XCTAssertEqual(second.handle(click), .temporarilyUnavailable(.inputInUse))
        XCTAssertEqual(second.handle(swipe(.began)), .temporarilyUnavailable(.inputInUse))
        XCTAssertEqual(fixture.contacts.map(\.count), [4])
        first.releaseAllInput()
        XCTAssertEqual(second.handle(swipe(.began)), .applied)
        XCTAssertEqual(second.handle(swipe(.cancelled)), .applied)
        XCTAssertEqual(first.handle(swipe(.began)), .applied)
        fixture.active = false
        XCTAssertEqual(first.handle(.heldModifiers([])), .revoked(.inactiveSession))
        XCTAssertFalse(first.supportsDirectSwipes)
        XCTAssertEqual(fixture.contacts.map(\.count), [4, 0, 4, 0, 4, 0])
        XCTAssertEqual(fixture.trackpadCloses, 1)
        second.revoke()
    }

    func testTrackpadRechecksSharedDisplayAndProtectedTargetsDuringSwipe() {
        let fixture = Fixture()
        let input = fixture.makeInput()
        fixture.trackpadAvailable = true
        fixture.blocksJIKA = true
        XCTAssertTrue(input.grant(on: fixture.display))
        XCTAssertEqual(input.handle(swipe(.began)), .temporarilyUnavailable(.focusUnavailable))
        fixture.cursor = fixture.display.point(x: 0.5, y: 0.5)
        fixture.keyboardTarget = .sessionKeyboard(focusedPID: nil)
        XCTAssertEqual(input.handle(swipe(.began)), .temporarilyUnavailable(.focusUnavailable))
        fixture.keyboardTarget = .sessionKeyboard(focusedPID: ProcessInfo.processInfo.processIdentifier)
        XCTAssertEqual(input.handle(swipe(.began)), .temporarilyUnavailable(.jikaControlBlocked))
        fixture.keyboardTarget = .sessionKeyboard(focusedPID: Fixture.ordinaryPID)
        XCTAssertEqual(input.handle(swipe(.began)), .applied)
        fixture.localPointerTarget = { _ in true }
        XCTAssertEqual(input.handle(swipe(.moved)), .temporarilyUnavailable(.jikaControlBlocked))
        XCTAssertEqual(fixture.contacts.map(\.count), [4, 0])
        input.revoke()
    }

    func testFailedTrackpadWriteWithdrawsCapabilityAndPreservesRegularControl() {
        let fixture = Fixture()
        fixture.trackpadAvailable = true
        fixture.cursor = fixture.display.point(x: 0.5, y: 0.5)
        let input = fixture.makeInput()
        var unavailableCount = 0
        input.onDirectSwipesUnavailable = { unavailableCount += 1 }
        XCTAssertTrue(input.grant(on: fixture.display))
        XCTAssertEqual(input.handle(swipe(.began)), .applied)
        fixture.trackpadWriteFails = true
        XCTAssertEqual(input.handle(swipe(.moved)), .temporarilyUnavailable(.eventCreationFailed))
        XCTAssertEqual(unavailableCount, 1)
        XCTAssertEqual(fixture.trackpadCloses, 1)
        XCTAssertFalse(input.supportsDirectSwipes)
        XCTAssertEqual(input.handle(click), .applied)
        input.revoke()
        XCTAssertEqual(fixture.trackpadCloses, 1)
    }

    func testFreePointerMovementPostsOnlyMouseMovedAtSharedDisplayCoordinates() throws {
        let fixture = Fixture()
        let input = fixture.makeInput()
        let move = GuestInputFrame.movePointer(x: 0.25, y: 0.5)
        XCTAssertEqual(input.handle(move), .revoked(.missingGrant))
        XCTAssertTrue(input.grant(on: fixture.display))
        XCTAssertEqual(input.handle(move), .applied)
        XCTAssertEqual(input.handle(.movePointer(x: 0.5, y: 0.25)), .applied)
        input.releasePointer()
        XCTAssertEqual(fixture.pointerActions, [.move, .move])
        XCTAssertEqual(fixture.pointerPositions, [CGPoint(x: -900, y: 480), CGPoint(x: -600, y: 280)])
        XCTAssertEqual(fixture.posts.map(\.destination), [.desktop, .desktop])

        let source = try XCTUnwrap(CGEventSource(stateID: .privateState))
        let target = try XCTUnwrap(fixture.pointerPositions.last)
        let events = try XCTUnwrap(GuestScreenInput.pointerEvents(for: .move, at: target, source: source))
        XCTAssertEqual(events.map(\.type), [.mouseMoved])
        XCTAssertEqual(events.first?.location, target)
        XCTAssertEqual(events.first?.getIntegerValueField(.mouseEventClickState), 0)
    }

    func testHoverDuringDragIsIgnoredUntilButtonRelease() {
        let fixture = Fixture()
        let input = fixture.makeInput()
        XCTAssertTrue(input.grant(on: fixture.display))
        XCTAssertEqual(input.handle(.beginDrag(x: 0.1, y: 0.2)), .applied)
        XCTAssertEqual(input.handle(.movePointer(x: 0.8, y: 0.9)), .applied)
        XCTAssertEqual(input.handle(.moveDrag(x: 0.3, y: 0.4)), .applied)
        XCTAssertEqual(input.handle(.endDrag(x: 0.3, y: 0.4)), .applied)
        XCTAssertEqual(input.handle(.movePointer(x: 0.8, y: 0.9)), .applied)
        XCTAssertEqual(fixture.pointerActions, [.down, .drag, .up, .move])
        XCTAssertEqual(fixture.pointerPositions.last, fixture.display.point(x: 0.8, y: 0.9))
    }

    func testScrollUsesMacCursorAndOnlyPostsWheelDeltas() throws {
        let fixture = Fixture()
        let input = fixture.makeInput()
        let cursor = try XCTUnwrap(fixture.display.point(x: 0.75, y: 0.2))
        fixture.cursor = cursor
        XCTAssertTrue(input.grant(on: fixture.display))

        for touchX in [0.1, 0.4, 0.8] {
            XCTAssertEqual(input.handle(.scroll(x: touchX, y: 0.6, deltaX: -9, deltaY: 24)), .applied)
        }
        XCTAssertEqual(fixture.posts.count, 3)
        for post in fixture.posts {
            guard case .scroll(let location, -9, 24, []) = post.event else { return XCTFail("Expected only a wheel event") }
            XCTAssertEqual(location, cursor)
            XCTAssertEqual(post.destination, .desktop)
        }
    }

    func testScrollRequiresAMacCursorOnTheSharedDisplayAndAnAllowedTarget() throws {
        let fixture = Fixture()
        let input = fixture.makeInput()
        let scroll = GuestInputFrame.scroll(x: 0, y: 0, deltaX: 0, deltaY: -16)
        XCTAssertEqual(input.handle(scroll), .revoked(.missingGrant))
        XCTAssertTrue(input.grant(on: fixture.display))
        for unavailable in [nil, CGPoint(x: fixture.display.bounds.maxX, y: fixture.display.bounds.midY)] {
            fixture.cursor = unavailable
            XCTAssertEqual(input.handle(scroll), .temporarilyUnavailable(.focusUnavailable))
        }
        let cursor = try XCTUnwrap(fixture.display.point(x: 0.5, y: 0.5))
        fixture.cursor = cursor
        fixture.blocksJIKA = true
        fixture.localPointerTarget = { $0 == cursor }
        XCTAssertEqual(input.handle(scroll), .temporarilyUnavailable(.jikaControlBlocked))
        XCTAssertTrue(fixture.posts.isEmpty)
        fixture.blocksJIKA = false
        XCTAssertEqual(input.handle(scroll), .applied)
        XCTAssertEqual(fixture.posts.map(\.destination), [.desktop])
    }

    func testProgrammingShortcutsReachTheFocusedApplicationWithControl() throws {
        let fixture = Fixture()
        let input = fixture.makeInput()
        XCTAssertTrue(input.grant(on: fixture.display))
        for shortcut in ProgrammingAccessory.shortcuts {
            let key = GuestInputFrame.key(shortcut.letter, modifiers: [.control])
            let encoded = try JSONEncoder().encode(key)
            let decoded = try XCTUnwrap(GuestInputFrame.decode(String(decoding: encoded, as: UTF8.self)))
            XCTAssertEqual(input.handle(decoded), .applied)
            let posted = try XCTUnwrap(fixture.posts.last)
            guard case .key(let letter, let modifiers, let pid) = posted.event else {
                return XCTFail("Expected a keyboard event")
            }
            XCTAssertEqual(letter, shortcut.letter)
            XCTAssertEqual(modifiers, [.control])
            XCTAssertEqual(pid, Fixture.ordinaryPID)
            XCTAssertEqual(posted.destination, .sessionKeyboard(focusedPID: pid))
        }
        XCTAssertEqual(fixture.posts.count, ProgrammingAccessory.shortcuts.count)
        XCTAssertEqual(input.handle(.key(.c, modifiers: [.command])), .applied)
        XCTAssertEqual(fixture.posts.last?.destination, .sessionKeyboard(focusedPID: Fixture.ordinaryPID))
        XCTAssertEqual(fixture.posts.count, ProgrammingAccessory.shortcuts.count + 1)
    }

    func testAuthorizedSessionCanRouteWithoutAFrontmostApplicationID() {
        let fixture = Fixture()
        let destination = GuestScreenInput.Destination.sessionKeyboard(focusedPID: nil)
        fixture.keyboardTarget = destination
        let input = fixture.makeInput()
        XCTAssertEqual(input.handle(click), .revoked(.missingGrant))
        XCTAssertTrue(input.grant(on: fixture.display))
        XCTAssertTrue(input.canResumeInteraction)
        XCTAssertEqual(input.handle(click), .applied)
        XCTAssertEqual(input.handle(.text("sample")), .applied)
        XCTAssertEqual(input.handle(.key(.returnKey, modifiers: [])), .applied)
        XCTAssertEqual(fixture.posts.map(\.destination), [.desktop, destination, destination])
    }

    func testSessionKeyboardRequiresAnAuthorizedSharedDisplayAndAnActiveSession() {
        let fixture = Fixture()
        let destination = GuestScreenInput.Destination.sessionKeyboard(focusedPID: 700)
        fixture.keyboardTarget = destination
        let input = fixture.makeInput()
        let key = GuestInputFrame.key(.tab, modifiers: [])
        XCTAssertEqual(input.handle(key), .revoked(.missingGrant))
        XCTAssertTrue(input.grant(on: fixture.display))
        XCTAssertEqual(input.handle(click), .applied)
        XCTAssertEqual(input.handle(key), .applied)
        XCTAssertEqual(input.handle(.text("sample")), .applied)
        XCTAssertEqual(fixture.posts.map(\.destination), [.desktop, destination, destination])
        fixture.keyboardTarget = nil
        XCTAssertEqual(input.handle(key), .temporarilyUnavailable(.focusUnavailable))
        XCTAssertTrue(input.canResumeInteraction)
        fixture.active = false
        XCTAssertEqual(input.handle(key), .revoked(.inactiveSession))
        XCTAssertEqual(fixture.posts.count, 3)
    }

    func testLockedCommandStaysDownDuringTabAndReleasesWhenFocusIsMissing() throws {
        let fixture = Fixture()
        let input = fixture.makeInput()
        XCTAssertTrue(input.grant(on: fixture.display))
        XCTAssertEqual(input.handle(.heldModifiers([.command])), .applied)
        XCTAssertEqual(input.handle(.heldModifiers([.command])), .applied)
        for _ in 0..<2 { XCTAssertEqual(input.handle(.key(.tab, modifiers: [])), .applied) }
        fixture.keyboardTarget = nil
        XCTAssertEqual(input.handle(.heldModifiers([])), .applied)
        input.revoke()
        XCTAssertEqual(fixture.posts.map(\.destination), Array(repeating: .desktop, count: 4))
        guard case .modifier(.command, true, [.command]) = fixture.posts[0].event,
              case .modifier(.command, false, []) = fixture.posts[3].event else { return XCTFail("Unbalanced Command") }
        for post in fixture.posts[1...2] {
            guard case .key(.tab, [.command], Fixture.ordinaryPID) = post.event else { return XCTFail("Missing Command+Tab") }
        }
        let source = try XCTUnwrap(CGEventSource(stateID: .privateState))
        for down in [true, false] {
            let event = try XCTUnwrap(GuestScreenInput.modifierEvent(.command, down: down, flags: down ? [.command] : [], source: source))
            XCTAssertEqual(event.type, .flagsChanged)
            XCTAssertEqual(event.getIntegerValueField(.keyboardEventKeycode), Int64(kVK_Command))
            XCTAssertEqual(event.flags.contains(.maskCommand), down)
        }
    }

    func testGUIMenuRoutesAppActionsAndSystemShortcuts() {
        let fixture = Fixture()
        let input = fixture.makeInput()
        XCTAssertTrue(input.grant(on: fixture.display))
        for key: GuestInputFrame.Key in [.c, .v, .z, .a, .w, .q, .returnKey] {
            XCTAssertEqual(input.handle(.key(key, modifiers: [.command])), .applied)
            XCTAssertEqual(fixture.posts.last?.destination, .sessionKeyboard(focusedPID: Fixture.ordinaryPID))
            guard case .key(let posted, let flags, _)? = fixture.posts.last?.event else {
                return XCTFail("Expected a keystroke for the focused application")
            }
            XCTAssertEqual(posted, key)
            XCTAssertEqual(flags, [.command])
        }
        for (key, modifiers): (GuestInputFrame.Key, [GuestInputFrame.Modifier]) in [
            (.tab, [.command]), (.space, [.command]), (.space, [.control]), (.space, [.control, .option]),
            (.upArrow, [.control]), (.escape, [.option, .command])
        ] {
            fixture.posts.removeAll()
            XCTAssertEqual(input.handle(.key(key, modifiers: modifiers)), .applied)
            XCTAssertEqual(fixture.posts.count, 2 * modifiers.count + 1)
            XCTAssertTrue(fixture.posts.allSatisfy { $0.destination == .desktop })
            XCTAssertFalse(input.hasHeldModifiers)
            guard case .key(let actualKey, let flags, _) = fixture.posts[modifiers.count].event else {
                return XCTFail("Missing physical keystroke")
            }
            XCTAssertEqual(actualKey, key)
            XCTAssertEqual(flags, modifiers)
        }
    }

    func testInputSourceSwitchWithLockedControlAndUnrelatedSpaceChords() throws {
        let fixture = Fixture()
        let input = fixture.makeInput()
        let space = GuestInputFrame.key(.space, modifiers: [])
        XCTAssertTrue(input.grant(on: fixture.display))
        XCTAssertEqual(input.handle(.heldModifiers([.control])), .applied)
        XCTAssertEqual(input.handle(space), .applied)
        XCTAssertTrue(input.hasHeldModifiers)
        XCTAssertEqual(input.handle(.heldModifiers([])), .applied)
        XCTAssertEqual(fixture.posts.map(\.destination), [.desktop, .desktop, .desktop])
        let spacePost = try XCTUnwrap(fixture.posts.dropFirst().first)
        guard case .key(.space, [.control], Fixture.ordinaryPID) = spacePost.event else {
            return XCTFail("The input-source switch must include the held Control modifier")
        }
        for modifiers: [GuestInputFrame.Modifier] in [[], [.option], [.control, .shift]] {
            XCTAssertEqual(input.handle(.key(.space, modifiers: modifiers)), .applied)
            XCTAssertEqual(fixture.posts.last?.destination, .sessionKeyboard(focusedPID: Fixture.ordinaryPID))
        }
    }

    func testSystemActionUsesHostShortcutAndRestoresViewerModifiers() {
        let fixture = Fixture()
        fixture.shortcut = { action in
            action == .missionControl ? MacScreenShortcut(keyCode: CGKeyCode(kVK_F12), modifierFlags: [.option], keyLabel: "F12") : nil
        }
        let input = fixture.makeInput()
        XCTAssertEqual(input.handle(.systemAction(.missionControl)), .revoked(.missingGrant))
        XCTAssertTrue(input.grant(on: fixture.display))
        defer { input.revoke() }
        XCTAssertEqual(input.handle(.heldModifiers([.shift])), .applied)
        fixture.posts.removeAll()
        XCTAssertEqual(input.handle(.systemAction(.previousDesktop)), .applied)
        XCTAssertTrue(fixture.posts.isEmpty)
        XCTAssertEqual(input.handle(.systemAction(.missionControl)), .applied)
        XCTAssertEqual(fixture.posts.map(\.destination), Array(repeating: .desktop, count: 5))
        guard fixture.posts.count == 5,
              case .modifier(.shift, false, []) = fixture.posts[0].event,
              case .modifier(.option, true, [.option]) = fixture.posts[1].event,
              case .systemShortcut(let key, Fixture.ordinaryPID) = fixture.posts[2].event,
              case .modifier(.option, false, []) = fixture.posts[3].event,
              case .modifier(.shift, true, [.shift]) = fixture.posts[4].event else {
            return XCTFail("Expected the exact host chord between releasing and restoring Shift")
        }
        XCTAssertEqual(key.keyCode, CGKeyCode(kVK_F12))
        XCTAssertEqual(key.flags, [.maskAlternate])
        XCTAssertTrue(input.hasHeldModifiers)
    }

    func testCustomSystemShortcutRespectsLocalControlBlock() {
        let fixture = Fixture()
        fixture.shortcut = { _ in MacScreenShortcut(keyCode: CGKeyCode(kVK_ANSI_W), modifierFlags: [.command], keyLabel: "W") }
        fixture.keyboardTarget = .localWindow(NSWindow())
        fixture.blocksJIKA = true
        let input = fixture.makeInput()
        XCTAssertTrue(input.grant(on: fixture.display))
        XCTAssertEqual(input.handle(.systemAction(.nextDesktop)), .temporarilyUnavailable(.jikaControlBlocked))
        XCTAssertTrue(fixture.posts.isEmpty)

        fixture.isEnabledSystemShortcut = { $0.keyCode == CGKeyCode(kVK_ANSI_W) && $0.flags == [.maskCommand] }
        XCTAssertEqual(input.handle(.systemAction(.nextDesktop)), .applied)
        XCTAssertEqual(fixture.posts.map(\.destination), [.desktop, .desktop, .desktop])
    }

    func testHostDesktopShortcutsWorkForProtectedJIKAWhenRegisteredWithMacOS() {
        let fixture = Fixture()
        fixture.blocksJIKA = true
        fixture.keyboardTarget = .localWindow(NSWindow())
        fixture.shortcut = { MacScreenShortcutPreferences.resolved(for: $0, stored: nil) }
        fixture.isEnabledSystemShortcut = { shortcut in
            [kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow].contains(Int(shortcut.keyCode)) && shortcut.flags == [.maskControl]
        }
        let input = fixture.makeInput()
        XCTAssertTrue(input.grant(on: fixture.display))
        for (action, code): (ScreenSystemAction, Int) in [
            (.previousDesktop, kVK_LeftArrow), (.nextDesktop, kVK_RightArrow), (.missionControl, kVK_UpArrow)
        ] {
            fixture.posts.removeAll()
            XCTAssertEqual(input.handle(.systemAction(action)), .applied)
            XCTAssertEqual(fixture.posts.map(\.destination), [.desktop, .desktop, .desktop])
            guard fixture.posts.count == 3, case .systemShortcut(let shortcut, _) = fixture.posts[1].event else {
                return XCTFail("Missing registered desktop shortcut")
            }
            XCTAssertEqual(shortcut.keyCode, CGKeyCode(code))
        }
    }

    func testBlockingJIKALeavesOtherAppsUsableWithTheSameGrant() {
        let fixture = Fixture()
        fixture.blocksJIKA = true
        fixture.keyboardTarget = .localWindow(NSWindow())
        let input = fixture.makeInput()
        XCTAssertEqual(input.handle(.text("no grant")), .revoked(.missingGrant))
        XCTAssertTrue(input.grant(on: fixture.display))
        for frame: GuestInputFrame in [.text("local"), .key(.q, modifiers: [.command]), .heldModifiers([.shift])] {
            XCTAssertEqual(input.handle(frame), .temporarilyUnavailable(.jikaControlBlocked))
        }
        XCTAssertTrue(fixture.posts.isEmpty)
        XCTAssertTrue(input.grantStillValid)
        // A system shortcut lets the guest switch out of JIKA while JIKA input is blocked.
        XCTAssertEqual(input.handle(.key(.tab, modifiers: [.command])), .applied)
        XCTAssertEqual(fixture.posts.map(\.destination), [.desktop, .desktop, .desktop])
        XCTAssertFalse(input.hasHeldModifiers)
        fixture.posts.removeAll()
        fixture.keyboardTarget = .sessionKeyboard(focusedPID: Fixture.ordinaryPID)
        XCTAssertEqual(input.handle(.text("external")), .applied)
        XCTAssertEqual(input.handle(.key(.a, modifiers: [.command])), .applied)
        XCTAssertEqual(fixture.posts.map(\.destination), Array(repeating: .sessionKeyboard(focusedPID: Fixture.ordinaryPID), count: 2))
        fixture.trusted = false
        XCTAssertEqual(input.handle(.text("untrusted")), .revoked(.accessibilityDenied))
        XCTAssertEqual(fixture.posts.count, 2)
    }

    func testJIKAPointerProtectionUsesTheWindowUnderThePointer() throws {
        let fixture = Fixture()
        let left = try XCTUnwrap(fixture.display.point(x: 0.25, y: 0.5))
        fixture.cursor = left
        fixture.localPointerTarget = { $0 == left }
        let input = fixture.makeInput()
        XCTAssertTrue(input.grant(on: fixture.display))
        XCTAssertEqual(input.handle(click), .applied)
        fixture.posts.removeAll()
        fixture.blocksJIKA = true
        for frame: GuestInputFrame in [
            click, .doubleClick(x: 0.25, y: 0.5), .secondaryClick(x: 0.25, y: 0.5),
            .modifiedPointer(.click, x: 0.25, y: 0.5, modifiers: [.shift]),
            .scroll(x: 0.25, y: 0.5, deltaX: 0, deltaY: 20), .beginDrag(x: 0.25, y: 0.5)
        ] {
            XCTAssertEqual(input.handle(frame), .temporarilyUnavailable(.jikaControlBlocked), "\(frame)")
        }
        XCTAssertTrue(fixture.posts.isEmpty)
        // JIKA can stay frontmost while the guest clicks an exposed window of another app.
        fixture.keyboardTarget = .localWindow(NSWindow())
        XCTAssertEqual(input.handle(.click(x: 0.75, y: 0.5)), .applied)
        XCTAssertEqual(fixture.pointerActions, [.click])
        fixture.blocksJIKA = false
        XCTAssertEqual(input.handle(click), .applied)
        XCTAssertEqual(fixture.pointerPositions.last, left)
        // A drag that grabbed JIKA before the setting changed still belongs to JIKA outside that window.
        XCTAssertEqual(input.handle(.beginDrag(x: 0.25, y: 0.5)), .applied)
        fixture.blocksJIKA = true
        XCTAssertEqual(input.handle(.moveDrag(x: 0.75, y: 0.5)), .temporarilyUnavailable(.jikaControlBlocked))
        XCTAssertFalse(fixture.pointerActions.contains(.drag))
        XCTAssertEqual(input.handle(.endDrag(x: 0.75, y: 0.5)), .applied)

        XCTAssertEqual(input.handle(click), .temporarilyUnavailable(.jikaControlBlocked))
        XCTAssertEqual(input.handle(.click(x: 0.75, y: 0.5)), .applied)
        XCTAssertEqual(fixture.posts.last?.destination, .desktop)
    }

    func testMomentaryClickAndDragCarryModifiersThroughMouseUp() throws {
        let fixture = Fixture()
        let input = fixture.makeInput()
        XCTAssertTrue(input.grant(on: fixture.display))
        XCTAssertEqual(input.handle(.modifiedPointer(.click, x: 0.2, y: 0.8, modifiers: [.command])), .applied)
        XCTAssertEqual(input.handle(.click(x: 0.2, y: 0.8)), .applied)
        XCTAssertEqual(input.handle(.heldModifiers([.shift])), .applied)
        XCTAssertEqual(input.handle(.modifiedPointer(.beginDrag, x: 0.2, y: 0.8, modifiers: [.command])), .applied)
        XCTAssertEqual(input.handle(.moveDrag(x: 0.3, y: 0.6)), .applied)
        XCTAssertEqual(input.handle(.endDrag(x: 0.3, y: 0.6)), .applied)
        input.releaseAllInput()
        XCTAssertEqual(fixture.pointerFlags, [[.command], [], [.shift, .command], [.shift, .command], [.shift, .command]])
        let source = try XCTUnwrap(CGEventSource(stateID: .privateState))
        let events = try XCTUnwrap(GuestScreenInput.pointerEvents(for: .click, at: .zero, source: source, flags: .maskCommand))
        XCTAssertEqual(events.map(\.type), [.leftMouseDown, .leftMouseUp])
        XCTAssertTrue(events.allSatisfy { $0.flags.contains(.maskCommand) })
    }

    func testDisconnectAndSecondGuestNeverLeaveOrBorrowHeldModifiers() {
        let first = Fixture(), second = Fixture()
        let a = first.makeInput(), b = second.makeInput()
        XCTAssertTrue(a.grant(on: first.display))
        XCTAssertTrue(b.grant(on: second.display))
        XCTAssertEqual(a.handle(.heldModifiers([.shift, .command])), .applied)
        XCTAssertEqual(b.handle(click), .temporarilyUnavailable(.inputInUse))
        XCTAssertFalse(b.canResumeInteraction)
        XCTAssertEqual(b.handle(.heldModifiers([])), .applied)
        XCTAssertTrue(second.posts.isEmpty)
        b.revoke()
        XCTAssertTrue(a.hasHeldModifiers)
        a.revoke()
        guard case .modifier(.shift, false, []) = first.posts.last?.event else { return XCTFail("Missing final key-up") }
        XCTAssertFalse(a.hasHeldModifiers)
        XCTAssertTrue(b.grant(on: second.display))
        XCTAssertEqual(b.handle(click), .applied)
        XCTAssertEqual(second.pointerFlags, [[]])
        XCTAssertEqual(b.handle(.beginDrag(x: 0.3, y: 0.4)), .applied)
        XCTAssertTrue(a.grant(on: first.display))
        XCTAssertEqual(a.handle(.heldModifiers([.command])), .temporarilyUnavailable(.inputInUse))
        XCTAssertEqual(b.handle(.endDrag(x: 0.3, y: 0.4)), .applied)
        XCTAssertEqual(a.handle(.heldModifiers([.command])), .applied)
        a.revoke()
    }

    func testSecurityBoundaryChangesRevokeTheGrantUntilExplicitlyGrantedAgain() {
        let invalidations: [(GuestScreenInput.Rejection, (Fixture) -> Void)] = [
            (.accessibilityDenied, { $0.trusted = false }),
            (.inactiveSession, { $0.active = false }),
            (.displayGeometry, { $0.actualBounds = nil }),
            (.eventSourceUnavailable, { $0.postFailure = .eventSourceUnavailable })
        ]
        for (reason, invalidate) in invalidations {
            let fixture = Fixture()
            let input = fixture.makeInput()
            XCTAssertTrue(input.grant(on: fixture.display))
            invalidate(fixture)
            XCTAssertEqual(input.handle(click), .revoked(reason))
            XCTAssertFalse(input.hasGrant)
            XCTAssertFalse(input.grantStillValid)
            XCTAssertFalse(input.canResumeInteraction)
            XCTAssertTrue(fixture.posts.isEmpty)

            fixture.trusted = true
            fixture.active = true
            fixture.actualBounds = fixture.display.bounds
            fixture.postFailure = nil
            XCTAssertEqual(input.handle(click), .revoked(.missingGrant))
            XCTAssertTrue(fixture.posts.isEmpty)
            XCTAssertTrue(input.grant(on: fixture.display))
            XCTAssertEqual(input.handle(click), .applied)
            XCTAssertEqual(fixture.posts.count, 1)
        }
    }

    func testPointerReleaseDropsAnInterruptedDragAndDoesNotPostItsTrailingFrames() {
        let fixture = Fixture()
        let input = fixture.makeInput()
        XCTAssertTrue(input.grant(on: fixture.display))
        XCTAssertEqual(input.handle(.beginDrag(x: 0.2, y: 0.4)), .applied)
        XCTAssertEqual(fixture.pointerActions, [.down])

        input.releasePointer()
        XCTAssertTrue(input.grantStillValid)
        XCTAssertEqual(input.handle(.moveDrag(x: 0.4, y: 0.4)), .applied)
        XCTAssertEqual(input.handle(.endDrag(x: 0.4, y: 0.4)), .applied)
        XCTAssertEqual(fixture.pointerActions, [.down, .up])
        XCTAssertEqual(input.handle(.beginDrag(x: 0.5, y: 0.5)), .applied)
        XCTAssertEqual(input.handle(.moveDrag(x: 0.6, y: 0.5)), .applied)
        XCTAssertEqual(input.handle(.endDrag(x: 0.7, y: 0.5)), .applied)
        XCTAssertEqual(fixture.pointerActions, [.down, .up, .down, .drag, .up])
    }

    func testNormalDragCadenceAndLongPauseLandImmediately() {
        let fixture = Fixture()
        let input = fixture.makeInput()
        XCTAssertTrue(input.grant(on: fixture.display))
        XCTAssertEqual(input.handle(.beginDrag(x: 0.25, y: 0.5)), .applied)
        for step in 1...6 {
            fixture.now += step == 6 ? 0.2 : 1.0 / 60
            let x = 0.25 + Double(step) * 0.01
            XCTAssertEqual(input.handle(.moveDrag(x: x, y: 0.5)), .applied)
            XCTAssertEqual(fixture.pointerPositions.last, fixture.display.point(x: x, y: 0.5))
        }
        XCTAssertEqual(fixture.pointerPositions.count, 7)
    }

    func testLateDesktopSampleSplits120PointJumpIntoTwo60PointSteps() async {
        let fixture = Fixture()
        let input = fixture.makeInput()
        let reached = expectation(description: "Reached reported cursor position")
        fixture.onPointer = { action, position in
            if action == .drag, position.x == -780 { reached.fulfill() }
        }
        sendLateDragSample(input, fixture)
        XCTAssertEqual(fixture.pointerPositions.map(\.x), [-960, -900, -840])
        await fulfillment(of: [reached], timeout: 2)
        XCTAssertEqual(fixture.pointerPositions.map(\.x), [-960, -900, -840, -780])
        XCTAssertEqual(fixture.pointerActions, [.down, .drag, .drag, .drag])
    }

    func test167msGapDivides297PointJumpAndSkipsAnOverdueMiddlePoint() async {
        for schedulerDelay in [0.0, 0.020] {
            let fixture = Fixture()
            fixture.schedulerDelay = schedulerDelay
            let input = fixture.makeInput()
            let reached = expectation(description: "Reached target after 167 ms gap")
            fixture.onPointer = { action, position in
                if action == .drag, position.x == -603 { reached.fulfill() }
            }
            sendLateDragSample(input, fixture, gap: 0.167, targetX: 0.4975)
            XCTAssertEqual(fixture.pointerPositions.map(\.x), [-960, -900, -801])
            let start = fixture.now
            await fulfillment(of: [reached], timeout: 2)
            if schedulerDelay == 0 {
                XCTAssertEqual(fixture.pointerPositions.map(\.x), [-960, -900, -801, -702, -603])
                XCTAssertEqual(fixture.now - start, 0.028, accuracy: 0.000_001)
            } else {
                XCTAssertEqual(fixture.pointerPositions.map(\.x), [-960, -900, -801, -603])
            }
        }
    }

    func testSmallDragMovesImmediatelyDespiteDelay() {
        let fixture = Fixture()
        let input = fixture.makeInput()
        XCTAssertTrue(input.grant(on: fixture.display))
        XCTAssertEqual(input.handle(.beginDrag(x: 0.25, y: 0.5)), .applied)
        XCTAssertEqual(input.handle(.moveDrag(x: 0.25, y: 0.5)), .applied)
        fixture.now += 0.067
        XCTAssertEqual(input.handle(.moveDrag(x: 0.252, y: 0.5)), .applied)
        XCTAssertEqual(fixture.pointerPositions.last, fixture.display.point(x: 0.252, y: 0.5))
        XCTAssertEqual(fixture.posts.last?.destination, .desktop)
    }

    func testSupersededOrCancelledDragCompletionCannotPostStalePositions() async throws {
        enum Scenario: CaseIterable { case turn, up, interrupt, revoke, inactive }
        for scenario in Scenario.allCases {
            let fixture = Fixture()
            let input = fixture.makeInput()
            sendLateDragSample(input, fixture)
            var expected = fixture.pointerPositions.map(\.x)
            switch scenario {
            case .turn:
                fixture.now += 0.002
                XCTAssertEqual(input.handle(.moveDrag(x: 0.26, y: 0.5)), .applied)
                expected.append(-888)
            case .up:
                XCTAssertEqual(input.handle(.endDrag(x: 0.36, y: 0.5)), .applied)
                expected.append(contentsOf: [-768, -768])
                XCTAssertEqual(fixture.pointerActions.suffix(2), [.drag, .up])
            case .interrupt:
                input.releasePointer()
                expected.append(-840)
                XCTAssertEqual(fixture.pointerActions.last, .up)
            case .revoke:
                input.revoke()
                expected.append(-840)
                XCTAssertEqual(fixture.pointerActions.last, .up)
            case .inactive:
                // The pending step finds the session inactive and only lets the button go.
                fixture.active = false
                expected.append(-840)
            }
            try await Task.sleep(for: .milliseconds(40))
            XCTAssertEqual(fixture.pointerPositions.map(\.x), expected, "\(scenario)")
            if scenario == .inactive { XCTAssertEqual(fixture.pointerActions.last, .up) }
        }
    }

    func testInterruptedDragReleasesTheButtonAfterTheGrantBecomesInvalid() throws {
        let invalidations: [(GuestScreenInput.Rejection, (Fixture) -> Void)] = [
            (.inactiveSession, { $0.active = false }),
            (.displayGeometry, { $0.actualBounds = nil })
        ]
        for (reason, invalidate) in invalidations {
            for cursor in [nil, CGPoint(x: 40, y: 50)] {
                for arrivesAsFrame in [true, false] {
                    let fixture = Fixture()
                    let input = fixture.makeInput()
                    XCTAssertTrue(input.grant(on: fixture.display))
                    XCTAssertEqual(input.handle(.beginDrag(x: 0.2, y: 0.4)), .applied)
                    let pressed = try XCTUnwrap(fixture.pointerPositions.last)
                    invalidate(fixture)
                    fixture.cursor = cursor
                    if arrivesAsFrame {
                        XCTAssertEqual(input.handle(.moveDrag(x: 0.3, y: 0.4)), .revoked(reason))
                    } else {
                        input.releaseAllInput()
                    }
                    XCTAssertEqual(fixture.pointerActions, [.down, .up], "\(reason)")
                    // The pressed position may have left the shared display, so the release follows the Mac pointer.
                    XCTAssertEqual(fixture.pointerPositions.last, cursor ?? pressed, "\(reason)")
                    input.revoke()
                    XCTAssertEqual(fixture.pointerActions, [.down, .up], "\(reason)")
                }
            }
        }
    }

    private func sendLateDragSample(_ input: GuestScreenInput, _ fixture: Fixture,
                                    gap: TimeInterval = 0.035, targetX: Double = 0.35) {
        XCTAssertTrue(input.grant(on: fixture.display))
        XCTAssertEqual(input.handle(.beginDrag(x: 0.2, y: 0.5)), .applied)
        XCTAssertEqual(input.handle(.moveDrag(x: 0.25, y: 0.5)), .applied)
        fixture.now += gap
        XCTAssertEqual(input.handle(.moveDrag(x: targetX, y: 0.5)), .applied)
    }

    @MainActor
    private final class Fixture {
        static let ordinaryPID: pid_t = 4321
        let display = GuestScreenDisplay(id: 91, bounds: CGRect(x: -1200, y: 80, width: 1200, height: 800))
        var trusted = true
        var active = true
        var actualBounds: CGRect?
        var keyboardTarget: GuestScreenInput.Destination? = .sessionKeyboard(focusedPID: ordinaryPID)
        var blocksJIKA = false
        var localPointerTarget: (CGPoint) -> Bool = { _ in false }
        var postFailure: GuestScreenInput.Rejection?
        var posts: [(event: GuestScreenInput.Event, destination: GuestScreenInput.Destination)] = []
        var cursor: CGPoint?
        var trackpadAvailable = false
        var trackpadWriteFails = false
        var trackpadOpens = 0
        var trackpadCloses = 0
        var contacts: [[TrackpadContact]] = []
        var now: TimeInterval = 1
        var shortcut: (ScreenSystemAction) -> MacScreenShortcut? = { _ in nil }
        var isEnabledSystemShortcut: (MacScreenShortcut) -> Bool = { _ in false }
        var schedulerDelay: TimeInterval = 0
        var onPointer: ((GuestScreenInput.PointerAction, CGPoint) -> Void)?

        init() { actualBounds = display.bounds }

        var pointerActions: [GuestScreenInput.PointerAction] {
            posts.compactMap { post in
                if case .pointer(let action, _, _) = post.event { return action }
                return nil
            }
        }

        var pointerPositions: [CGPoint] {
            posts.compactMap { post in
                if case .pointer(_, let point, _) = post.event { return point }
                return nil
            }
        }

        var pointerFlags: [[GuestInputFrame.Modifier]] {
            posts.compactMap { if case .pointer(_, _, let flags) = $0.event { return flags }; return nil }
        }

        func makeInput() -> GuestScreenInput {
            GuestScreenInput(environment: .init(
                isTrusted: { self.trusted },
                sessionIsActive: { self.active },
                bounds: { $0 == self.display.id ? self.actualBounds : nil },
                keyboardDestination: { _ in self.keyboardTarget },
                post: { event, destination in
                    if let reason = self.postFailure { return reason }
                    self.posts.append((event, destination))
                    if case .pointer(let action, let point, _) = event { self.onPointer?(action, point) }
                    return nil
                },
                shortcut: { self.shortcut($0) },
                isEnabledSystemShortcut: { self.isEnabledSystemShortcut($0) },
                blocksLocalControl: { self.blocksJIKA },
                pointerTargetsLocalApplication: { self.localPointerTarget($0) },
                cursorLocation: { self.cursor },
                uptime: { self.now },
                waitForDragStep: { interval in
                    await Task.yield()
                    try Task.checkCancellation()
                    self.now += interval + self.schedulerDelay
                },
                openTrackpad: {
                    self.trackpadOpens += 1
                    guard self.trackpadAvailable else { return nil }
                    return .init(send: { contacts in
                        if self.trackpadWriteFails { throw CocoaError(.fileWriteUnknown) }
                        self.contacts.append(contacts)
                    }, close: { self.trackpadCloses += 1 })
                }
            ))
        }
    }
}
