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
