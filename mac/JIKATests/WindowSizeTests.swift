import AppKit
import CryptoKit
import SwiftUI
import XCTest
@testable import JIKA

final class WindowSizeTests: XCTestCase {
    @MainActor
    func testTerminalOpacityAffectsOnlyTheTerminalCanvas() async throws {
        let name = testAutosaveName()
        let preferences = try XCTUnwrap(UserDefaults(suiteName: name))
        let profiles = TerminalProfileStore(defaults: preferences)
        let model = try isolatedModel(preferences: preferences)
        let connections = MacConnections(setup: model)
        let workspace = connections.terminalWorkspace
        workspace.openLocal()
        let navigation = MacWorkspaceNavigation()
        navigation.page = .terminal
        let window = UnifiedWorkspaceWindow(workspace: workspace, navigation: navigation, autosaveName: name,
                                            appearancePreferences: preferences) {
            MacUnifiedView(cloudInvitationInbox: CloudInvitationInbox(), model: model, connections: connections,
                           guestReception: MacGuestReception(), navigation: navigation, terminalProfiles: profiles,
                           openTerminal: { _, _ in })
        }
        defer { workspace.closeAll() }
        defer {
            close(window)
            removeSavedFrames(name)
            preferences.removePersistentDomain(forName: name)
        }

        func assertOpacity(_ opacity: Int) async throws {
            var profile = profiles.profile
            profile.backgroundOpacity = opacity
            profiles.save(profile)
            try await settleWindowLayout()
            let chrome = try XCTUnwrap(window.contentView?.superview)
            chrome.layoutSubtreeIfNeeded()
            chrome.displayIfNeeded()
            let bitmap = try XCTUnwrap(chrome.bitmapImageRepForCachingDisplay(in: chrome.bounds))
            chrome.cacheDisplay(in: chrome.bounds, to: bitmap)
            let closeButton = try XCTUnwrap(window.standardWindowButton(.closeButton))
            let closeButtonFrame = closeButton.convert(closeButton.bounds, to: nil)
            let titleCenterFromTop = window.frame.height - closeButtonFrame.midY
            let scale = CGFloat(bitmap.pixelsHigh) / window.frame.height
            // NSBitmapImageRep rows start at the top. Avoid the controls, title text and empty-state button.
            let x = bitmap.pixelsWide / 4
            let title = try XCTUnwrap(bitmap.colorAt(x: x, y: Int(titleCenterFromTop * scale)))
            let tabs = try XCTUnwrap(bitmap.colorAt(x: x, y: Int(28 * scale)))
            let canvas = try XCTUnwrap(bitmap.colorAt(x: x, y: bitmap.pixelsHigh * 3 / 4))
            XCTAssertEqual(title.alphaComponent, 1, accuracy: 0.01, "Native title bar")
            XCTAssertEqual(tabs.alphaComponent, 1, accuracy: 0.01, "Tab bar")
            XCTAssertEqual(canvas.alphaComponent, CGFloat(opacity) / 100, accuracy: 0.02, "Terminal background")
        }

        window.appearance = NSAppearance(named: .aqua)
        window.makeKeyAndOrderFront(nil)
        try await assertOpacity(20)
        window.appearance = NSAppearance(named: .darkAqua)
        window.setContentSize(NSSize(width: 680, height: 440))
        window.resignKey()
        try await assertOpacity(65)
        try await assertOpacity(100)
    }

    func testSharedGridGrowthCapsBothAxesAndPreservesManualSize() {
        let screen = CGRect(x: -1800, y: 50, width: 1800, height: 1000)
        let frame = CGRect(x: -1000, y: 150, width: 600, height: 350)
        let grown = TerminalGridWindowGeometry.grownFrame(frame, requested: CGSize(width: 4000, height: 3000), on: screen)
        XCTAssertEqual(grown, CGRect(x: -1620, y: 50, width: 1620, height: 900))
        let onlyTaller = TerminalGridWindowGeometry.grownFrame(frame, requested: CGSize(width: 500, height: 400), on: screen)
        XCTAssertEqual(onlyTaller, CGRect(x: -1000, y: 100, width: 600, height: 400))
        let manual = CGRect(x: -1800, y: 100, width: 1730, height: 930)
        XCTAssertEqual(TerminalGridWindowGeometry.grownFrame(manual, requested: CGSize(width: 4000, height: 3000),
                                                            on: screen), manual)
    }

    @MainActor
    func testSelectedSharedTerminalGrowsItsWindowAndHonorsSubsequentManualResize() async throws {
        let terminal = LocalTerminalSession()
        let window = TestTerminalWindow(contentRect: CGRect(x: 0, y: 0, width: 360, height: 240),
                                        styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let hosting = NSHostingController(rootView: ShellTerminalPane(terminal: terminal))
        hosting.sizingOptions = []
        window.contentViewController = hosting
        window.setContentSize(NSSize(width: 360, height: 240))
        window.center()
        defer { close(window) }
        try await show(window)
        let visible = try XCTUnwrap(window.screen?.visibleFrame)
        let initial = window.frame.size
        terminal.display.setGrid(columns: 500, rows: 300)
        let timeout = ContinuousClock.now + .seconds(8)
        while (window.frame.width <= initial.width || window.frame.height <= initial.height) && ContinuousClock.now < timeout {
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertGreaterThan(window.frame.width, initial.width)
        XCTAssertGreaterThan(window.frame.height, initial.height)
        XCTAssertLessThanOrEqual(window.frame.width, floor(visible.width * 0.9))
        XCTAssertLessThanOrEqual(window.frame.height, floor(visible.height * 0.9))
        window.setContentSize(NSSize(width: 480, height: 320))
        try await settleWindowLayout()
        assertContentSize(window, NSSize(width: 480, height: 320))

        window.orderOut(nil)
        terminal.display.setGrid(columns: 425, rows: 200)
        _ = try await terminal.display.snapshot()
        assertContentSize(window, NSSize(width: 480, height: 320))
        terminal.display.releaseGrid()
        _ = try await terminal.display.snapshot()
        try await show(window)
        assertContentSize(window, NSSize(width: 480, height: 320))
    }
    @MainActor
    func testUnifiedWindowKeepsItsSizeAcrossHomeTerminalAndSettings() async throws {
        let name = testAutosaveName()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let model = try isolatedModel(preferences: defaults)
        let connections = MacConnections(setup: model)
        let navigation = MacWorkspaceNavigation()
        let window = UnifiedWorkspaceWindow(workspace: connections.terminalWorkspace, navigation: navigation,
                                            autosaveName: name, appearancePreferences: defaults) {
            MacUnifiedView(cloudInvitationInbox: CloudInvitationInbox(), model: model, connections: connections,
                           guestReception: MacGuestReception(), navigation: navigation, openTerminal: { _, _ in })
        }
        defer {
            connections.terminalWorkspace.closeAll()
            close(window)
            removeSavedFrames(name)
            defaults.removePersistentDomain(forName: name)
        }
        try await show(window)
        assertContentSize(window, fitsOnScreen(NSSize(width: 980, height: 620), in: window))
        let smaller = NSSize(width: 620, height: 500)
        window.setContentSize(smaller)
        window.newShellTab()
        try await settleWindowLayout()
        assertContentSize(window, smaller)
        navigation.showPreferences(.terminal)
        try await settleWindowLayout()
        assertContentSize(window, smaller)
        navigation.page = .home
        let larger = fitsOnScreen(NSSize(width: 1040, height: 700), in: window)
        window.setContentSize(larger)
        try await settleWindowLayout()
        assertContentSize(window, larger)
    }

    @MainActor
    func testReopeningRestoresAUserResizedWindow() async throws {
        let name = testAutosaveName()
        let initial = NSSize(width: 700, height: 720)
        let minimum = NSSize(width: 440, height: 480)
        defer { removeSavedFrames(name) }

        let legacy = makeWindow()
        let legacySize = fitsOnScreen(NSSize(width: 614, height: 550), in: legacy)
        legacy.setContentSize(legacySize)
        legacy.center()
        legacy.saveFrame(usingName: name)
        close(legacy)

        let custom: NSSize
        do {
            let original = makeWindow()
            defer { close(original) }
            configure(original, initial: initial, minimum: minimum, name: name)
            try await show(original)
            assertContentSize(original, legacySize)

            custom = fitsOnScreen(NSSize(width: 635, height: 572), in: original)
            original.setContentSize(custom)
            try await settleWindowLayout()
            assertContentSize(original, custom)
        }

        let reopened = makeWindow()
        defer { close(reopened) }
        configure(reopened, initial: initial, minimum: minimum, name: name)
        try await show(reopened)
        assertContentSize(reopened, custom)
    }

    @MainActor
    func testLegacyMinimumFramesReopenAtTheNewDefault() async throws {
        let sizes: [(initial: NSSize, minimum: NSSize, savedFrame: NSSize)] = [
            (NSSize(width: 700, height: 720), NSSize(width: 440, height: 480), NSSize(width: 601, height: 487)),
            (NSSize(width: 960, height: 640), NSSize(width: 540, height: 340), NSSize(width: 591, height: 389)),
        ]
        for geometry in sizes {
            let name = testAutosaveName()
            let previous = makeWindow()
            previous.setFrame(NSRect(origin: .zero, size: geometry.savedFrame), display: false)
            previous.center()
            previous.saveFrame(usingName: name)
            close(previous)

            let window = makeWindow()
            defer {
                close(window)
                removeSavedFrames(name)
            }
            configure(window, initial: geometry.initial, minimum: geometry.minimum, name: name)
            try await show(window)
            assertContentSize(window, fitsOnScreen(geometry.initial, in: window))
        }
    }

    @MainActor
    private func isolatedModel(preferences: UserDefaults) throws -> SessionModel {
        func identity() throws -> PairingIdentity {
            let keys = Curve25519.Signing.PrivateKey().rawRepresentation +
                Curve25519.KeyAgreement.PrivateKey().rawRepresentation
            return try PairingIdentity(keyMaterial: keys, defaults: preferences, now: Date.init)
        }
        let local = try identity()
        try local.pair(with: identity().pairingCode)
        return SessionModel(role: .mac, identityProvider: { local }, cloudPreferences: preferences)
    }

    @MainActor
    private func close(_ window: NSWindow) {
        window.orderOut(nil)
        window.setFrameAutosaveName("")
        window.close()
    }

    @MainActor
    private func configure(_ window: NSWindow, initial: NSSize, minimum: NSSize, name: String) {
        window.configureContent(Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity),
                                defaultSize: initial, minimumSize: minimum, autosaveName: name)
    }

    @MainActor
    private func makeWindow() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 180, height: 160),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "JIKA Window Size Test"
        window.isReleasedWhenClosed = false
        return window
    }

    @MainActor
    private func show(_ window: NSWindow) async throws {
        window.orderBack(nil)
        try await settleWindowLayout()
        XCTAssertTrue(window.isVisible)
    }

    @MainActor
    private func settleWindowLayout() async throws {
        try await Task.sleep(for: .milliseconds(120))
    }

    private func testAutosaveName() -> String { "JIKA.WindowSizeTest.\(UUID().uuidString)" }

    @MainActor
    private func removeSavedFrames(_ name: String) {
        NSWindow.removeFrame(usingName: name)
        NSWindow.removeFrame(usingName: name + ".v2")
    }

    @MainActor
    private func fitsOnScreen(_ size: NSSize, in window: NSWindow) -> NSSize {
        guard let visible = (window.screen ?? NSScreen.main)?.visibleFrame else { return size }
        let available = window.contentRect(forFrameRect: visible).size
        return NSSize(width: min(size.width, available.width), height: min(size.height, available.height))
    }

    @MainActor
    private func assertContentSize(_ window: NSWindow, _ size: NSSize,
                                   file: StaticString = #filePath, line: UInt = #line) {
        let actual = window.contentRect(forFrameRect: window.frame).size
        XCTAssertEqual(actual.width, size.width, accuracy: 1, file: file, line: line)
        XCTAssertEqual(actual.height, size.height, accuracy: 1, file: file, line: line)
    }
}

private final class TestTerminalWindow: NSWindow, TerminalGridWindow {}
