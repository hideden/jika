import AppKit
import SwiftUI
import XCTest
@testable import JIKA

@MainActor
final class UnifiedTerminalPaneTests: XCTestCase {
    func testRemoteShellSwitchShowsProgressOnlyWhileTheSameOpeningIsSlow() async throws {
        let model = SessionModel(role: .mac, identityProvider: { throw PairingError.missingPeer })
        let stream = RemoteTerminalAttachment(session: model) { _ in }
        let pane = NSHostingView(rootView: RemoteTerminalPane(model: model, attachment: stream, showsTabBar: false))
        let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 540, height: 320),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let content = try XCTUnwrap(window.contentView)
        pane.frame = content.bounds
        pane.autoresizingMask = [.width, .height]
        content.addSubview(pane)
        window.orderFront(nil)
        defer { stream.clear(sendClose: false); window.close() }

        // An invisible status must also leave the full terminal viewport available.
        @MainActor func headerHeight() -> CGFloat? {
            pane.layoutSubtreeIfNeeded()
            guard let web = stream.display.desktopWebView, web.window === window else { return nil }
            return pane.bounds.height - web.bounds.height
        }
        try await wait { headerHeight() == 0 }
        stream.open(UUID())
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(try XCTUnwrap(headerHeight()), 0)
        XCTAssertTrue(stream.receive(.opened(id: try XCTUnwrap(stream.id))))
        try await Task.sleep(for: .milliseconds(550))
        XCTAssertEqual(try XCTUnwrap(headerHeight()), 0)

        stream.open(UUID())
        try await Task.sleep(for: .milliseconds(250))
        let started = ContinuousClock.now
        stream.open(UUID())
        try await wait { (headerHeight() ?? 0) > 0 }
        XCTAssertGreaterThanOrEqual(started.duration(to: .now), .milliseconds(500))

        // Both requests are in .opening. The next tab must get its own delay.
        stream.open(UUID())
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(try XCTUnwrap(headerHeight()), 0)
        XCTAssertTrue(stream.receive(.ended(id: try XCTUnwrap(stream.id), reason: "Shell closed")))
        try await wait { (headerHeight() ?? 0) > 0 }
    }

    func testScreenKeyboardTypesIntoTheFocusedLocalTerminalOnTheSharedDisplay() async throws {
        let suite = "JIKA.ScreenTerminalTest." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = SessionModel(role: .mac, identityProvider: { throw PairingError.missingPeer }, cloudPreferences: defaults)
        let workspace = TerminalWorkspace(model: model)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = try XCTUnwrap(workspace.createLocalTerminalForPeer(in: directory, environment: [
            "SHELL": "/bin/sh", "HOME": directory.path, "PATH": "/usr/bin:/bin",
            "ENV": "/dev/null", "PS1": "", "LC_ALL": "en_US.UTF-8"
        ]))
        defer { workspace.closeAll() }
        let shell = try XCTUnwrap(workspace.localTerminals.first)
        var received = Data()
        let forward = shell.display.onInput
        shell.display.onInput = { bytes in received.append(bytes); forward?(bytes) }
        let navigation = MacWorkspaceNavigation()
        navigation.page = .terminal
        let window = UnifiedWorkspaceWindow(workspace: workspace, navigation: navigation, autosaveName: suite,
                                            appearancePreferences: defaults) { TerminalWorkspaceView(workspace: workspace) }
        defer { window.close(); NSWindow.removeFrame(usingName: suite + ".v2") }
        window.center()
        window.makeKeyAndOrderFront(nil)
        let screen = try XCTUnwrap(window.screen)
        let id = try XCTUnwrap(screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID)
        let bounds = CGDisplayBounds(id)
        _ = try await shell.display.snapshot()
        try await wait { window.focusedLocalTerminal(in: bounds) != nil }
        let web = try XCTUnwrap(window.focusedLocalTerminal(in: bounds))
        let source = try XCTUnwrap(CGEventSource(stateID: .privateState))
        let blockKey = MacScreenSharingPreferences.blockScreenControlOfJIKAKey
        let input = GuestScreenInput(environment: .init(isTrusted: { true }, sessionIsActive: { true },
            bounds: { _ in bounds },
            keyboardDestination: {
                GuestScreenInput.keyboardDestination(in: $0, application: .current, keyWindow: window, modalWindow: nil)
            },
            post: { event, destination in
                switch destination {
                case .localTerminal(let target): return GuestScreenInput.send(event, toFocusedTerminal: target, source: source)
                case .localWindow(let target): return GuestScreenInput.send(event, toLocalWindow: target, source: source)
                default: return .focusUnavailable
                }
            }, blocksLocalControl: { defaults.bool(forKey: blockKey) }))
        XCTAssertNil(defaults.object(forKey: blockKey))
        XCTAssertEqual(input.handle(.text("rejected")), .revoked(.missingGrant))
        XCTAssertTrue(input.grant(on: GuestScreenDisplay(id: id, bounds: bounds)))
        XCTAssertNil(window.focusedLocalTerminal(in: bounds.offsetBy(dx: bounds.width, dy: 0)))
        // Exercise a native editor in the same JIKA window with the terminal in the background.
        navigation.page = .settings
        let field = NSTextField(frame: NSRect(x: 20, y: 20, width: 200, height: 24))
        window.contentView?.addSubview(field)
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor())
        let otherDisplay = bounds.offsetBy(dx: bounds.width, dy: 0)
        XCTAssertNil(GuestScreenInput.keyboardDestination(in: otherDisplay, application: .current,
                                                         keyWindow: window, modalWindow: nil))
        XCTAssertEqual(input.handle(.text("Café🐈X")), .applied)
        XCTAssertEqual(input.handle(.key(.backspace, modifiers: [])), .applied)
        XCTAssertEqual(editor.string, "Café🐈")
        defaults.set(true, forKey: blockKey)
        XCTAssertEqual(input.handle(.text("rejected")), .temporarilyUnavailable(.jikaControlBlocked))
        XCTAssertEqual(input.handle(.key(.one, modifiers: [.command])), .temporarilyUnavailable(.jikaControlBlocked))
        XCTAssertEqual(editor.string, "Café🐈")
        XCTAssertEqual(navigation.page, .settings)
        defaults.set(false, forKey: blockKey)
        // This is the real workspace shortcut that selects its first tab.
        XCTAssertEqual(input.handle(.key(.one, modifiers: [.command])), .applied)
        XCTAssertEqual(navigation.page, .terminal)
        field.removeFromSuperview()
        XCTAssertTrue(window.makeFirstResponder(web))
        _ = try await web.evaluateJavaScript("peerTerminal.showKeyboard(); true")
        defaults.set(true, forKey: blockKey)
        XCTAssertEqual(input.handle(.key(.returnKey, modifiers: [])), .temporarilyUnavailable(.jikaControlBlocked))
        XCTAssertEqual(input.handle(.text("rejected")), .temporarilyUnavailable(.jikaControlBlocked))
        defaults.set(false, forKey: blockKey)
        XCTAssertEqual(input.handle(.text("printf '%s%s\\n' SCREEN_ caféX")), .applied)
        XCTAssertEqual(input.handle(.key(.backspace, modifiers: [])), .applied)
        XCTAssertEqual(input.handle(.key(.returnKey, modifiers: [])), .applied)
        let deadline = ContinuousClock.now + .seconds(5)
        var output = ""
        repeat {
            output = String(decoding: try await shell.display.snapshot(), as: UTF8.self)
            if output.contains("SCREEN_café") { break }
            try await Task.sleep(for: .milliseconds(30))
        } while ContinuousClock.now < deadline
        XCTAssertEqual(received, Data("printf '%s%s\\n' SCREEN_ caféX\u{7F}\r".utf8))
        XCTAssertTrue(output.contains("SCREEN_café"), output)
        XCTAssertFalse(output.contains("SCREEN_caféX"), output)
        // Command-W opens the workspace's normal confirmation from a focused terminal.
        XCTAssertEqual(input.handle(.key(.w, modifiers: [.command])), .applied)
        let confirmation = try XCTUnwrap(window.attachedSheet)
        window.endSheet(confirmation, returnCode: .cancel)
    }

    func testModalWindowIsTheKeyboardDestinationOnlyOnTheSharedDisplay() async throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 340, height: 160), styleMask: [.titled],
                              backing: .buffered, defer: false)
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 280, height: 100), styleMask: [.titled, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        panel.isReleasedWhenClosed = false
        window.center()
        window.orderFront(nil)
        let visible = try XCTUnwrap(NSScreen.main).visibleFrame
        panel.setFrameOrigin(NSPoint(x: visible.maxX - panel.frame.width - 18, y: visible.minY + 28))
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.level = .floating
        panel.orderFrontRegardless()
        defer { panel.close(); window.close() }
        let screen = try XCTUnwrap(panel.screen)
        let id = try XCTUnwrap(screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID)
        let bounds = CGDisplayBounds(id)
        // Calculate the capture point within this display directly, including its desktop offset.
        let point = CGPoint(x: bounds.minX + panel.frame.midX - screen.frame.minX,
                            y: bounds.minY + screen.frame.maxY - panel.frame.midY)
        let center = NSPoint(x: panel.frame.midX, y: panel.frame.midY)
        let deadline = ContinuousClock.now + .seconds(3)
        while NSWindow.windowNumber(at: center, belowWindowWithWindowNumber: 0) != panel.windowNumber,
              ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(NSWindow.windowNumber(at: center, belowWindowWithWindowNumber: 0), panel.windowNumber,
                       "Visible=\(panel.isVisible), activeSpace=\(panel.isOnActiveSpace), occlusion=\(panel.occlusionState.rawValue)")
        XCTAssertTrue(GuestScreenInput.pointerTargetsLocalApplication(at: point))
        XCTAssertEqual(GuestScreenInput.keyboardDestination(in: bounds, application: .current,
                                                            keyWindow: window, modalWindow: panel), .localWindow(panel))
        XCTAssertNil(GuestScreenInput.keyboardDestination(in: bounds.offsetBy(dx: bounds.width, dy: 0),
                                                         application: .current, keyWindow: window, modalWindow: panel))
    }

    func testHiddenShellKeepsOutputWithoutTakingFocusOrResizingTheWindow() async throws {
        let suite = "JIKA.UnifiedShellTest." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = SessionModel(role: .mac, identityProvider: { throw PairingError.missingPeer }, cloudPreferences: defaults)
        let workspace = TerminalWorkspace(model: model)
        let directory = FileManager.default.temporaryDirectory
        _ = try XCTUnwrap(workspace.createLocalTerminalForPeer(in: directory, environment: [
            "SHELL": "/bin/sh", "HOME": directory.path, "PATH": "/usr/bin:/bin", "ENV": "/dev/null", "PS1": ""
        ]))
        defer { workspace.closeAll() }
        let shell = try XCTUnwrap(workspace.localTerminals.first)
        let host = NSHostingController(rootView: TerminalWorkspaceView(workspace: workspace))
        host.sizingOptions = []
        let window = GridWindow(contentRect: NSRect(x: 0, y: 0, width: 540, height: 320),
                                styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = host
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }

        _ = try await shell.display.snapshot()
        let web = try XCTUnwrap(shell.display.desktopWebView)
        func hasFocus() -> Bool {
            guard let view = window.firstResponder as? NSView else { return false }
            return view === web || view.isDescendant(of: web)
        }
        try await wait { hasFocus() }
        host.rootView = TerminalWorkspaceView(workspace: workspace, isVisible: false)
        try await wait { web.isHidden && !hasFocus() }
        let originalFrame = window.frame
        shell.display.setGrid(columns: 400, rows: 200)
        shell.sendInput(Data("printf '%s%s\\n' UNIFIED_ OK\n".utf8))
        let deadline = ContinuousClock.now + .seconds(6)
        var output = ""
        repeat {
            output = String(decoding: try await shell.display.snapshot(), as: UTF8.self)
            if output.contains("UNIFIED_OK") { break }
            try await Task.sleep(for: .milliseconds(20))
        } while ContinuousClock.now < deadline
        XCTAssertTrue(output.contains("UNIFIED_OK"))
        XCTAssertFalse(hasFocus())
        XCTAssertEqual(window.frame, originalFrame)

        host.rootView = TerminalWorkspaceView(workspace: workspace, isVisible: true)
        try await wait { !web.isHidden && hasFocus() }
        XCTAssertTrue(workspace.selectedDisplay === shell.display)
        XCTAssertEqual(shell.state, .active)
    }

    private func wait(until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(6)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(condition())
    }
}

private final class GridWindow: NSWindow, TerminalGridWindow {}
