import AppKit
import Carbon.HIToolbox
import SwiftUI
import XCTest
@testable import JIKA

@MainActor
final class MacRemoteControlSurfaceTests: XCTestCase {
    // Exercise the responder chain without bringing a test window to the front.
    private final class ViewerWindow: NSWindow {
        var keyForTest: Bool?
        var localInputModeKeys = [UInt16]()
        override var isKeyWindow: Bool { keyForTest ?? super.isKeyWindow }
        var pointerForTest: NSPoint?
        override var mouseLocationOutsideOfEventStream: NSPoint { pointerForTest ?? super.mouseLocationOutsideOfEventStream }

        override func sendEvent(_ event: NSEvent) {
            if event.type == .keyDown, [kVK_JIS_Kana, kVK_JIS_Eisu].contains(Int(event.keyCode)) {
                // AppKit can handle input source changes before the view receives keyDown.
                localInputModeKeys.append(event.keyCode)
                return
            }
            super.sendEvent(event)
        }
    }

    // Consume keys passed back to the local responder chain.
    private final class Container: NSView {
        override func keyDown(with event: NSEvent) {}
    }

    @MainActor
    private final class Viewer {
        let window: ViewerWindow
        let surface: MacRemoteControlSurface.PointerView
        var frames = [GuestInputFrame]()

        init() {
            let bounds = NSRect(x: 0, y: 0, width: 320, height: 200)
            window = ViewerWindow(contentRect: bounds, styleMask: .titled, backing: .buffered, defer: false)
            window.keyForTest = true
            let container = Container(frame: bounds)
            window.contentView = container
            surface = MacRemoteControlSurface.PointerView(frame: bounds)
            container.addSubview(surface)
            surface.inputGrant = UUID()
            surface.send = { [weak self] in self?.frames.append($0) }
            XCTAssertTrue(window.makeFirstResponder(surface))
            XCTAssertTrue(window.firstResponder === surface)
        }

        func key(_ code: Int, _ characters: String, modifiers: NSEvent.ModifierFlags = [],
                 repeating: Bool = false) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                                           timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                           characters: characters, charactersIgnoringModifiers: characters,
                                           isARepeat: repeating, keyCode: UInt16(code)))
        }

        func enableShortcutsInsideVideo() throws {
            let context = try XCTUnwrap(CGContext(data: nil, width: 10, height: 10, bitsPerComponent: 8,
                                                  bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
            surface.display(try XCTUnwrap(context.makeImage()))
            surface.sendShortcuts = true
            surface.updateCapture(at: CGPoint(x: surface.bounds.midX, y: surface.bounds.midY))
        }
    }

    func testDirectKeyDownUsesPhysicalKeysAndPreservesModifiersAndRepeats() throws {
        let viewer = Viewer()
        // Simulate a layout whose character differs from the ANSI key label.
        viewer.surface.keyDown(with: try viewer.key(kVK_ANSI_A, "q"))
        viewer.surface.keyDown(with: try viewer.key(kVK_ANSI_1, "!", modifiers: .shift))
        viewer.surface.keyDown(with: try viewer.key(kVK_ANSI_C, "\u{3}", modifiers: .control))
        let left = String(NSEvent.SpecialKey.leftArrow.unicodeScalar)
        viewer.surface.keyDown(with: try viewer.key(kVK_LeftArrow, left, modifiers: [.control, .shift, .numericPad]))
        viewer.surface.keyDown(with: try viewer.key(kVK_Delete, "\u{7f}"))
        viewer.surface.keyDown(with: try viewer.key(kVK_Delete, "\u{7f}", repeating: true))
        viewer.surface.keyDown(with: try viewer.key(kVK_JIS_Kana, ""))
        viewer.surface.keyDown(with: try viewer.key(kVK_Tab, "\t"))
        viewer.surface.keyDown(with: try viewer.key(kVK_Escape, "\u{1b}"))
        XCTAssertEqual(viewer.frames, [
            .key(.a, modifiers: []), .key(.one, modifiers: [.shift]), .key(.c, modifiers: [.control]),
            .key(.leftArrow, modifiers: [.control, .shift]), .key(.backspace, modifiers: []), .key(.backspace, modifiers: []),
            .key(.jisKana, modifiers: []), .key(.tab, modifiers: []), .key(.escape, modifiers: [])
        ])
    }

    func testRemoteCopyAndLocalWindowClose() throws {
        let viewer = Viewer()
        XCTAssertTrue(try viewer.surface.performKeyEquivalent(with: viewer.key(kVK_ANSI_C, "c", modifiers: .command)))
        XCTAssertFalse(try viewer.surface.performKeyEquivalent(with: viewer.key(kVK_ANSI_W, "w", modifiers: .command)))
        XCTAssertFalse(try viewer.surface.performKeyEquivalent(with: viewer.key(kVK_ANSI_N, "n", modifiers: .command)))
        XCTAssertEqual(viewer.frames, [.key(.c, modifiers: [.command])])
    }

    func testCapturedSystemShortcutsPreserveCommandAcrossTabsAndReleaseWhenStopped() throws {
        let viewer = Viewer()
        defer { viewer.surface.detach() }
        try viewer.enableShortcutsInsideVideo()
        let tab = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_Tab), keyDown: true))
        tab.flags = .maskCommand
        XCTAssertTrue(viewer.surface.forwardShortcut(.keyDown, tab))
        XCTAssertTrue(viewer.surface.forwardShortcut(.keyDown, tab))
        tab.flags.insert(.maskShift)
        XCTAssertTrue(viewer.surface.forwardShortcut(.keyDown, tab))
        XCTAssertTrue(try viewer.surface.performKeyEquivalent(with: viewer.key(kVK_ANSI_W, "w", modifiers: .command)))
        viewer.surface.sendShortcuts = false
        XCTAssertFalse(viewer.surface.forwardShortcut(.keyDown, tab))
        XCTAssertEqual(viewer.frames, [
            .heldModifiers([.command]), .key(.tab, modifiers: [.command]), .key(.tab, modifiers: [.command]),
            .heldModifiers([.shift, .command]), .key(.tab, modifiers: [.shift, .command]),
            .heldModifiers([.command]), .key(.w, modifiers: [.command]), .heldModifiers([])
        ])
    }

    func testEnabledShortcutForwardingCapturesOnlyInsideVideoAndStopsOnGrantLoss() throws {
        let viewer = Viewer()
        defer { viewer.surface.detach() }
        try viewer.enableShortcutsInsideVideo()
        let quit = try viewer.key(kVK_ANSI_Q, "q", modifiers: .command)
        XCTAssertTrue(viewer.surface.performKeyEquivalent(with: quit))
        viewer.surface.updateCapture(at: CGPoint(x: 10, y: 100)) // Inside the view's letterbox.
        XCTAssertFalse(viewer.surface.performKeyEquivalent(with: quit))
        viewer.surface.updateCapture(at: CGPoint(x: 160, y: 100))
        XCTAssertTrue(viewer.surface.performKeyEquivalent(with: quit))
        viewer.surface.inputGrant = nil
        XCTAssertFalse(viewer.surface.performKeyEquivalent(with: quit))
        XCTAssertEqual(viewer.frames, Array(repeating: [
            GuestInputFrame.heldModifiers([.command]), .key(.q, modifiers: [.command]), .heldModifiers([])
        ], count: 2).flatMap { $0 })
    }

    func testOnlyThreeFingerSwipesSendTheThreeRemoteActions() {
        func swipe(_ count: Int, _ delta: CGPoint) -> ScreenSystemAction? {
            var gesture = MacScreenTrackpadSwipe()
            var fingers = [AnyHashable: CGPoint]()
            for id in 0..<count {
                fingers[id] = CGPoint(x: id * 24, y: 120)
                gesture.track(fingers)
            }
            let end = fingers.mapValues { CGPoint(x: $0.x + delta.x, y: $0.y + delta.y) }
            XCTAssertNil(gesture.ended(at: end, remaining: count - 1))
            return gesture.ended(at: [:], remaining: 0)
        }
        for (delta, action) in [(CGPoint(x: 0, y: -65), ScreenSystemAction.missionControl),
                                (CGPoint(x: -65, y: 0), .nextDesktop), (CGPoint(x: 65, y: 0), .previousDesktop)] {
            XCTAssertEqual(swipe(3, delta), action)
            for count in [2, 4, 5] { XCTAssertNil(swipe(count, delta)) }
        }
        XCTAssertNil(swipe(3, CGPoint(x: 2, y: -8)))
        XCTAssertNil(swipe(3, CGPoint(x: 0, y: 65)))
    }

    func testSwipeSwitchControlsTrackpadTouchesIndependentlyOfKeyboardShortcuts() throws {
        let viewer = Viewer()
        defer { viewer.surface.detach() }
        XCTAssertFalse(viewer.surface.allowedTouchTypes.contains(.indirect))
        try viewer.enableShortcutsInsideVideo()
        XCTAssertFalse(viewer.surface.allowedTouchTypes.contains(.indirect))
        viewer.surface.swipeMode = .shortcut
        XCTAssertTrue(viewer.surface.allowedTouchTypes.contains(.indirect))
        viewer.surface.swipeMode = nil
        XCTAssertFalse(viewer.surface.allowedTouchTypes.contains(.indirect))
        XCTAssertTrue(viewer.surface.performKeyEquivalent(with: try viewer.key(kVK_ANSI_Q, "q", modifiers: .command)))
        viewer.surface.swipeMode = .shortcut
        XCTAssertTrue(viewer.surface.allowedTouchTypes.contains(.indirect))
        viewer.surface.sendShortcuts = false
        XCTAssertTrue(viewer.surface.allowedTouchTypes.contains(.indirect))
        viewer.window.pointerForTest = NSPoint(x: 160, y: 100)
        viewer.window.makeFirstResponder(nil)
        let start: [AnyHashable: CGPoint] = [1: .init(x: 20, y: 100), 2: .init(x: 40, y: 100), 3: .init(x: 60, y: 100)]
        let moved = start.mapValues { CGPoint(x: $0.x, y: $0.y - 40) }
        final class Lift: NSEvent {
            override func touches(matching phase: NSTouch.Phase, in view: NSView?) -> Set<NSTouch> { [] }
        }
        for x in [160, 10] {
            viewer.frames.removeAll()
            viewer.surface.handleSwipe(start, beginsSequence: true)
            viewer.surface.handleSwipe(moved)
            viewer.window.pointerForTest = NSPoint(x: x, y: 100)
            viewer.surface.touchesEnded(with: Lift())
            XCTAssertEqual(viewer.frames, x == 160 ? [.systemAction(.missionControl)] : [])
        }
        viewer.surface.inputGrant = nil
        XCTAssertFalse(viewer.surface.allowedTouchTypes.contains(.indirect))
    }

    func testSwipeRetainsTravelBeforeStaggeredLiftsAndRejectsAnExtraFinger() {
        let origin: [AnyHashable: CGPoint] = [1: CGPoint(x: 40, y: 60), 2: CGPoint(x: 60, y: 50), 3: CGPoint(x: 80, y: 65)]
        var moving = origin.mapValues { CGPoint(x: $0.x, y: $0.y - 28) }
        moving[3] = CGPoint(x: 82, y: 53)
        var swipe = MacScreenTrackpadSwipe()
        swipe.track(origin)
        swipe.track(moving)
        var extra = swipe
        var withFourth = moving
        withFourth[4] = CGPoint(x: 100, y: 60)
        extra.track(withFourth)
        XCTAssertNil(extra.ended(at: withFourth, remaining: 0))

        XCTAssertNil(swipe.ended(at: moving.filter { $0.key != AnyHashable(3) }, remaining: 2))
        swipe.track(moving) // A resting contact briefly becomes active again.
        XCTAssertEqual(swipe.ended(at: [:], remaining: 0), .missionControl)
        XCTAssertNil(swipe.ended(at: [:], remaining: 0))

        swipe.track(origin)
        moving[3] = origin[3]
        swipe.track(moving)
        XCTAssertNil(swipe.ended(at: [:], remaining: 0))
    }

    func testDirectSwipePreservesFingerIdentityAndEndsOnFirstLift() throws {
        let viewer = Viewer()
        try viewer.enableShortcutsInsideVideo()
        defer { viewer.surface.detach() }
        let surface = viewer.surface
        surface.swipeMode = .direct
        let start: [AnyHashable: CGPoint] = [1: .init(x: 0.1, y: 0.4), 2: .init(x: 0.5, y: 0.5), 3: .init(x: 0.9, y: 0.6)]
        let moved = start.mapValues { CGPoint(x: 1 - $0.x, y: $0.y - 0.25) }
        surface.handleSwipe(start.filter { $0.key != AnyHashable(3) }, beginsSequence: true)
        XCTAssertTrue(viewer.frames.isEmpty)
        surface.handleSwipe(start)
        surface.handleSwipe(moved, remainingAfterLift: 2)
        surface.handleSwipe(start)
        surface.handleSwipe([:], remainingAfterLift: 0)
        let samples = viewer.frames.compactMap { frame -> TrackpadContactFrame? in
            guard case let .trackpad(sample) = frame else { return nil }
            return sample
        }
        XCTAssertEqual(samples.count, viewer.frames.count)
        XCTAssertEqual(samples.map(\.phase), [.began, .moved, .ended])
        let first = try XCTUnwrap(samples.first)
        let last = try XCTUnwrap(samples.first { $0.phase == .moved })
        XCTAssertEqual(last.contacts, first.contacts.map { .init(id: $0.id, x: 1 - $0.x, y: $0.y - 0.25) })
        XCTAssertTrue(samples.allSatisfy(\.isValid))

        surface.handleSwipe(start, beginsSequence: true)
        var extra = moved
        extra[4] = .init(x: 0.8, y: 0.8)
        surface.handleSwipe(extra)
        XCTAssertEqual(viewer.frames.last, .trackpad(.init(phase: .cancelled, contacts: [])))
        let count = viewer.frames.count
        surface.handleSwipe(start)
        surface.handleSwipe(start, remainingAfterLift: 0)
        XCTAssertEqual(viewer.frames.count, count)

        surface.handleSwipe(start, beginsSequence: true)
        surface.swipeMode = .shortcut
        XCTAssertEqual(viewer.frames.last, .trackpad(.init(phase: .cancelled, contacts: [])))
        let afterModeChange = viewer.frames.count
        surface.handleSwipe(start)
        surface.handleSwipe(moved, remainingAfterLift: 0)
        XCTAssertEqual(viewer.frames.count, afterModeChange)
    }

    func testHostedScreenAcceptsImmediateTypingAndWindowShortcutsAfterClick() async throws {
        let bounds = NSRect(x: 0, y: 0, width: 320, height: 200)
        let context = try XCTUnwrap(CGContext(data: nil, width: 16, height: 10, bitsPerComponent: 8,
                                              bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
        let image = try XCTUnwrap(context.makeImage())
        var frames = [GuestInputFrame]()
        let root = MacRemoteControlSurface(image: image, inputGrant: UUID(), send: { frames.append($0) })
            .frame(width: bounds.width, height: bounds.height)
        let host = NSHostingView(rootView: root)
        let window = ViewerWindow(contentRect: bounds, styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        // AppKit recognizes clicks only in an active app. A hosted XCTest process
        // normally runs in the background with no key window.
        let previousPolicy = NSApp.activationPolicy()
        let previousWindow = NSApp.keyWindow
        let previouslyActive = NSApp.isActive
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        defer {
            window.close()
            previousWindow?.makeKey()
            if !previouslyActive { NSApp.deactivate() }
            NSApp.setActivationPolicy(previousPolicy)
        }
        for _ in 0..<100 where !window.isKeyWindow { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(window.isKeyWindow)
        host.layoutSubtreeIfNeeded()
        let point = NSPoint(x: bounds.midX, y: bounds.midY)
        let surface = try XCTUnwrap(host.hitTest(point) as? MacRemoteControlSurface.PointerView)
        XCTAssertTrue(window.makeFirstResponder(nil))

        func click(count: Int) async throws {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: count, clickCount: count, pressure: 1))
                NSApp.postEvent(event, atStart: false)
            }
            try await Task.sleep(for: .milliseconds(30))
        }
        try await click(count: 1)
        XCTAssertTrue(window.firstResponder === surface)
        let letter = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: UInt16(kVK_ANSI_A)))
        let copy = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: "c", charactersIgnoringModifiers: "c", isARepeat: false, keyCode: UInt16(kVK_ANSI_C)))
        NSApp.sendEvent(letter)
        NSApp.sendEvent(copy)
        XCTAssertEqual(frames, [.click(x: 0.5, y: 0.5), .key(.a, modifiers: []), .key(.c, modifiers: [.command])])

        func inputModeKey(_ code: Int, modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: UInt16(code)))
        }
        let kana = try inputModeKey(kVK_JIS_Kana, modifiers: .shift)
        let eisu = try inputModeKey(kVK_JIS_Eisu)
        frames.removeAll()
        NSApp.sendEvent(kana)
        NSApp.sendEvent(eisu)
        XCTAssertEqual(frames, [.key(.jisKana, modifiers: [.shift]), .key(.jisEisu, modifiers: [])])
        XCTAssertTrue(window.localInputModeKeys.isEmpty)

        frames.removeAll()
        try await click(count: 1)
        try await click(count: 2)
        try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval + 0.05))
        XCTAssertEqual(frames, [.doubleClick(x: 0.5, y: 0.5)])

        frames.removeAll()
        XCTAssertTrue(window.makeFirstResponder(nil))
        NSApp.sendEvent(kana)
        XCTAssertTrue(window.makeFirstResponder(surface))
        surface.inputGrant = nil
        NSApp.sendEvent(eisu)
        XCTAssertEqual(window.localInputModeKeys, [UInt16(kVK_JIS_Kana), UInt16(kVK_JIS_Eisu)])
        XCTAssertTrue(frames.isEmpty)
    }

    func testOnlyFocusedKeyWindowWithControlCanSend() throws {
        let viewer = Viewer()
        let copy = try viewer.key(kVK_ANSI_C, "c", modifiers: .command)
        let letter = try viewer.key(kVK_ANSI_A, "a")

        func assertIgnoresKeyboard(file: StaticString = #filePath, line: UInt = #line) {
            viewer.surface.keyDown(with: letter)
            XCTAssertFalse(viewer.surface.performKeyEquivalent(with: copy), file: file, line: line)
            XCTAssertTrue(viewer.frames.isEmpty, file: file, line: line)
        }

        viewer.window.keyForTest = false
        assertIgnoresKeyboard()
        viewer.window.keyForTest = true
        XCTAssertTrue(viewer.window.makeFirstResponder(nil))
        assertIgnoresKeyboard()
        XCTAssertTrue(viewer.window.makeFirstResponder(viewer.surface))
        viewer.surface.inputGrant = UUID()
        assertIgnoresKeyboard()
        XCTAssertTrue(viewer.window.makeFirstResponder(viewer.surface))
        viewer.surface.inputGrant = nil
        assertIgnoresKeyboard()
    }
}
