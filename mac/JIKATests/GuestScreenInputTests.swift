import AppKit
import Carbon.HIToolbox
import CoreGraphics
import XCTest
@testable import JIKA

@MainActor
final class GuestScreenInputTests: XCTestCase {
    private let click = GuestInputFrame.click(x: 0.25, y: 0.5)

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
        XCTAssertTrue(fixture.cursorMoves.isEmpty)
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
        fixture.blocksJIKA = false
        fixture.secureInput = true
        fixture.verifiedPID = nil
        XCTAssertEqual(input.handle(scroll), .temporarilyUnavailable(.secureInput))
        XCTAssertTrue(fixture.posts.isEmpty)

        fixture.verifiedPID = Fixture.ordinaryPID
        XCTAssertEqual(input.handle(scroll), .applied)
        XCTAssertEqual(fixture.posts.map(\.destination), [.verifiedApplication(Fixture.ordinaryPID)])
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
            XCTAssertEqual(posted.destination, .application(pid))
        }
        XCTAssertEqual(fixture.posts.count, ProgrammingAccessory.shortcuts.count)
        fixture.secureInput = true
        XCTAssertEqual(input.handle(.key(.c, modifiers: [.control])), .applied)
        fixture.secureInput = false
        XCTAssertEqual(input.handle(.key(.c, modifiers: [.command])), .applied)
        XCTAssertEqual(fixture.posts.last?.destination, .application(Fixture.ordinaryPID))
        XCTAssertEqual(fixture.posts.count, ProgrammingAccessory.shortcuts.count + 2)
    }

    func testProtectedFrontmostSuspendsAndResumesTheExistingGrant() {
        let fixture = Fixture()
        let input = fixture.makeInput()
        XCTAssertTrue(input.grant(on: fixture.display))
        XCTAssertTrue(input.canResumeInteraction)

        fixture.interaction = .protectedFrontmost
        XCTAssertEqual(input.handle(click), .temporarilyUnavailable(.protectedFrontmost))
        XCTAssertEqual(input.handle(.text("sample")), .temporarilyUnavailable(.protectedFrontmost))
        XCTAssertTrue(input.hasGrant)
        XCTAssertTrue(input.grantStillValid)
        XCTAssertFalse(input.canResumeInteraction)
        XCTAssertTrue(fixture.posts.isEmpty)

        fixture.interaction = nil
        XCTAssertTrue(input.canResumeInteraction)
        XCTAssertEqual(input.handle(click), .applied)
        XCTAssertEqual(input.handle(.text("sample")), .applied)
        XCTAssertEqual(fixture.posts.map(\.destination), [.desktop, .application(Fixture.ordinaryPID)])
    }

    func testSystemLoginWindowUsesTheSessionAndCannotBeAnApplicationTarget() {
        let systemURL = URL(fileURLWithPath: "/System/Library/CoreServices/loginwindow.app")
        XCTAssertEqual(GuestScreenInput.foregroundPolicy(identifier: "com.apple.loginwindow",
                                                         activation: .prohibited, bundleURL: systemURL), .session)
        for url in [URL(fileURLWithPath: "/Applications/loginwindow.app"), nil] {
            XCTAssertEqual(GuestScreenInput.foregroundPolicy(identifier: "com.apple.loginwindow",
                                                             activation: .regular, bundleURL: url), .unavailable(.protectedFrontmost))
        }
        XCTAssertEqual(GuestScreenInput.foregroundPolicy(identifier: "com.apple.SecurityAgent",
                                                         activation: .regular, bundleURL: nil), .unavailable(.protectedFrontmost))
        XCTAssertEqual(GuestScreenInput.foregroundPolicy(identifier: "org.example.other",
                                                         activation: .prohibited, bundleURL: nil), .unavailable(.frontmostUnavailable))
    }

    func testSessionKeyboardRequiresAnAuthorizedForegroundSessionEvenDuringSecureInput() {
        let fixture = Fixture()
        let destination = GuestScreenInput.Destination.sessionKeyboard(focusedPID: 700)
        fixture.keyboardTarget = destination
        // There is no ordinary application under focus for secure-input scoped delivery.
        fixture.verifiedPID = nil
        let input = fixture.makeInput()
        let key = GuestInputFrame.key(.tab, modifiers: [])
        XCTAssertEqual(input.handle(key), .revoked(.missingGrant))
        XCTAssertTrue(input.grant(on: fixture.display))
        XCTAssertEqual(input.handle(click), .applied)
        XCTAssertEqual(input.handle(key), .applied)
        XCTAssertEqual(input.handle(.text("sample")), .applied)
        XCTAssertEqual(fixture.posts.map(\.destination), [.desktop, destination, destination])
        fixture.secureInput = true
        XCTAssertTrue(input.grant(on: fixture.display))
        XCTAssertEqual(input.handle(click), .temporarilyUnavailable(.secureInput))
        XCTAssertEqual(input.handle(key), .applied)
        XCTAssertEqual(input.handle(.text("sample")), .applied)
        XCTAssertEqual(fixture.posts.suffix(2).map(\.destination), [destination, destination])
        fixture.keyboardTarget = nil
        XCTAssertEqual(input.handle(key), .temporarilyUnavailable(.focusUnavailable))
        XCTAssertFalse(input.canResumeInteraction)
        fixture.active = false
        XCTAssertEqual(input.handle(key), .revoked(.inactiveSession))
        XCTAssertEqual(fixture.posts.count, 5)
    }

    func testLockedCommandStaysDownDuringTabAndReleasesAtProtectedOrMissingFocus() throws {
        let fixture = Fixture()
        let input = fixture.makeInput()
        XCTAssertTrue(input.grant(on: fixture.display))
        XCTAssertEqual(input.handle(.heldModifiers([.command])), .applied)
        XCTAssertEqual(input.handle(.heldModifiers([.command])), .applied)
        for _ in 0..<2 { XCTAssertEqual(input.handle(.key(.tab, modifiers: [])), .applied) }
        fixture.interaction = .protectedFrontmost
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
            XCTAssertEqual(fixture.posts.last?.destination, .application(Fixture.ordinaryPID))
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
            XCTAssertEqual(fixture.posts.last?.destination, .application(Fixture.ordinaryPID))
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
        fixture.keyboardTarget = .application(Fixture.ordinaryPID)
        XCTAssertEqual(input.handle(.text("external")), .applied)
        XCTAssertEqual(input.handle(.key(.a, modifiers: [.command])), .applied)
        XCTAssertEqual(fixture.posts.map(\.destination), Array(repeating: .application(Fixture.ordinaryPID), count: 2))
        fixture.secureInput = true
        XCTAssertEqual(input.handle(.text("secure")), .applied)
        fixture.secureInput = false
        fixture.trusted = false
        XCTAssertEqual(input.handle(.text("untrusted")), .revoked(.accessibilityDenied))
        XCTAssertEqual(fixture.posts.count, 3)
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

        fixture.secureInput = true
        fixture.verifiedPID = ProcessInfo.processInfo.processIdentifier
        XCTAssertEqual(input.handle(.click(x: 0.75, y: 0.5)), .temporarilyUnavailable(.jikaControlBlocked))
        fixture.verifiedPID = Fixture.ordinaryPID
        XCTAssertEqual(input.handle(.click(x: 0.75, y: 0.5)), .applied)
        XCTAssertEqual(fixture.posts.last?.destination, .verifiedApplication(Fixture.ordinaryPID))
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

    func testSecureInputKeepsVerifiedKeyboardSeparateFromPointerTarget() {
        let fixture = Fixture()
        let input = fixture.makeInput()
        XCTAssertTrue(input.grant(on: fixture.display))
        fixture.secureInput = true
        fixture.verifiedPID = nil
        XCTAssertEqual(input.handle(click), .temporarilyUnavailable(.secureInput))
        XCTAssertEqual(input.handle(.key(.returnKey, modifiers: [])), .applied)
        XCTAssertEqual(input.handle(.heldModifiers([.shift])), .applied)
        XCTAssertEqual(input.handle(.heldModifiers([])), .applied)
        XCTAssertEqual(fixture.posts.map(\.destination), [.application(Fixture.ordinaryPID), .desktop, .desktop])
        XCTAssertTrue(input.grantStillValid)
        XCTAssertTrue(input.canResumeInteraction)

        fixture.verifiedPID = Fixture.ordinaryPID
        XCTAssertEqual(input.handle(.text("sample")), .applied)
        XCTAssertEqual(input.handle(click), .applied)
        XCTAssertEqual(fixture.posts.last?.destination, .verifiedApplication(Fixture.ordinaryPID))

        fixture.secureInput = false
        XCTAssertTrue(input.canResumeInteraction)
        XCTAssertEqual(input.handle(click), .applied)
        XCTAssertEqual(fixture.posts.last?.destination, .desktop)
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

    func testSuspensionDropsAnInterruptedDragAndDoesNotPostItsTrailingFrames() {
        let fixture = Fixture()
        let input = fixture.makeInput()
        XCTAssertTrue(input.grant(on: fixture.display))
        XCTAssertEqual(input.handle(.beginDrag(x: 0.2, y: 0.4)), .applied)
        XCTAssertEqual(fixture.pointerActions, [.down])

        fixture.interaction = .frontmostUnavailable
        XCTAssertEqual(input.handle(.moveDrag(x: 0.3, y: 0.4)), .temporarilyUnavailable(.frontmostUnavailable))
        XCTAssertTrue(input.grantStillValid)
        input.releasePointer()
        XCTAssertEqual(fixture.pointerActions, [.down])

        fixture.interaction = nil
        XCTAssertTrue(input.canResumeInteraction)
        XCTAssertEqual(input.handle(.moveDrag(x: 0.4, y: 0.4)), .applied)
        XCTAssertEqual(input.handle(.endDrag(x: 0.4, y: 0.4)), .applied)
        XCTAssertEqual(fixture.pointerActions, [.down])
        XCTAssertEqual(input.handle(.beginDrag(x: 0.5, y: 0.5)), .applied)
        XCTAssertEqual(input.handle(.moveDrag(x: 0.6, y: 0.5)), .applied)
        XCTAssertEqual(input.handle(.endDrag(x: 0.7, y: 0.5)), .applied)
        XCTAssertEqual(fixture.pointerActions, [.down, .down, .drag, .up])
    }

    func testUnavailableTapOnlyMovesMockCursorWithAnActiveGrant() {
        let fixture = Fixture()
        let input = fixture.makeInput()
        XCTAssertFalse(input.moveCursorForUnavailableTap(click))
        XCTAssertTrue(input.grant(on: fixture.display))
        XCTAssertFalse(input.moveCursorForUnavailableTap(click))

        fixture.interaction = .protectedFrontmost
        XCTAssertEqual(input.handle(click), .temporarilyUnavailable(.protectedFrontmost))
        XCTAssertTrue(input.moveCursorForUnavailableTap(click))
        XCTAssertEqual(fixture.cursorMoves, [CGPoint(x: -900, y: 480)])
        XCTAssertTrue(fixture.posts.isEmpty)

        XCTAssertFalse(input.moveCursorForUnavailableTap(.doubleClick(x: 0.25, y: 0.5)))
        XCTAssertFalse(input.moveCursorForUnavailableTap(.key(.returnKey, modifiers: [])))
        XCTAssertFalse(input.moveCursorForUnavailableTap(.click(x: 1.1, y: 0.5)))
        fixture.active = false
        XCTAssertFalse(input.moveCursorForUnavailableTap(click))
        fixture.active = true
        fixture.actualBounds = fixture.display.bounds.offsetBy(dx: 1, dy: 0)
        XCTAssertFalse(input.moveCursorForUnavailableTap(click))
        fixture.actualBounds = fixture.display.bounds
        fixture.interaction = .frontmostUnavailable
        XCTAssertFalse(input.moveCursorForUnavailableTap(click))
        input.revoke()
        fixture.interaction = .protectedFrontmost
        XCTAssertFalse(input.moveCursorForUnavailableTap(click))

        XCTAssertEqual(fixture.cursorMoves, [CGPoint(x: -900, y: 480)])
        XCTAssertTrue(fixture.posts.isEmpty)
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

    func testSmallOrApplicationScopedDragMovesImmediatelyDespiteDelay() {
        for secure in [false, true] {
            let fixture = Fixture()
            let input = fixture.makeInput()
            XCTAssertTrue(input.grant(on: fixture.display))
            fixture.secureInput = secure
            XCTAssertEqual(input.handle(.beginDrag(x: 0.25, y: 0.5)), .applied)
            XCTAssertEqual(input.handle(.moveDrag(x: 0.25, y: 0.5)), .applied)
            fixture.now += 0.067
            let x = secure ? 0.35 : 0.252
            XCTAssertEqual(input.handle(.moveDrag(x: x, y: 0.5)), .applied)
            XCTAssertEqual(fixture.pointerPositions.last, fixture.display.point(x: x, y: 0.5))
            XCTAssertEqual(fixture.posts.last?.destination, secure ? .verifiedApplication(Fixture.ordinaryPID) : .desktop)
        }
    }

    func testSupersededOrCancelledDragCompletionCannotPostStalePositions() async throws {
        enum Scenario: CaseIterable { case turn, up, interrupt, revoke, secure, inactive }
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
            case .secure: fixture.secureInput = true
            case .inactive: fixture.active = false
            }
            try await Task.sleep(for: .milliseconds(40))
            XCTAssertEqual(fixture.pointerPositions.map(\.x), expected, "\(scenario)")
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
        var interaction: GuestScreenInput.Rejection?
        var actualBounds: CGRect?
        var secureInput = false
        var verifiedPID: pid_t? = ordinaryPID
        var keyboardTarget: GuestScreenInput.Destination? = .application(ordinaryPID)
        var blocksJIKA = false
        var localPointerTarget: (CGPoint) -> Bool = { _ in false }
        var postFailure: GuestScreenInput.Rejection?
        var posts: [(event: GuestScreenInput.Event, destination: GuestScreenInput.Destination)] = []
        var cursorMoves: [CGPoint] = []
        var cursor: CGPoint?
        var now: TimeInterval = 1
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
                interactionRejection: { self.interaction },
                bounds: { $0 == self.display.id ? self.actualBounds : nil },
                keyboardDestination: { _ in self.keyboardTarget },
                secureInputEnabled: { self.secureInput },
                verifiedApplication: { _, _ in self.verifiedPID },
                post: { event, destination in
                    if let reason = self.postFailure { return reason }
                    self.posts.append((event, destination))
                    if case .pointer(let action, let point, _) = event { self.onPointer?(action, point) }
                    return nil
                },
                blocksLocalControl: { self.blocksJIKA },
                pointerTargetsLocalApplication: { self.localPointerTarget($0) },
                cursorLocation: { self.cursor },
                moveCursor: {
                    self.cursorMoves.append($0)
                    return true
                },
                uptime: { self.now },
                waitForDragStep: { interval in
                    await Task.yield()
                    try Task.checkCancellation()
                    self.now += interval + self.schedulerDelay
                }
            ))
        }
    }
}
