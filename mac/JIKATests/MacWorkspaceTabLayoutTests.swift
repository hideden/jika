import AppKit
import SwiftUI
import XCTest
@testable import JIKA

@MainActor
final class MacWorkspaceTabLayoutTests: XCTestCase {
    // The pointer may be next to the menu bar. Allow this fixture's title bar to extend offscreen.
    private final class TabStripWindow: NSWindow {
        override var canBecomeKey: Bool { true }
        // SwiftUI may ask the window again after a synthetic mouse event.
        // Keep those reads consistent if the user moves the real pointer meanwhile.
        var testPointer: NSPoint?
        override var mouseLocationOutsideOfEventStream: NSPoint {
            testPointer ?? super.mouseLocationOutsideOfEventStream
        }
        override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    }

    func testTabsShareTheStripEquallyAsTitlesChangeAndRemainReachableInOverflow() async throws {
        let suite = "JIKA.TabLayout." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = SessionModel(role: .mac, identityProvider: { throw PairingError.missingPeer }, cloudPreferences: defaults)
        let workspace = TerminalWorkspace(model: model)
        let directory = FileManager.default.temporaryDirectory
        defer { workspace.closeAll() }
        func addShell() throws {
            _ = try XCTUnwrap(workspace.createLocalTerminalForPeer(in: directory, environment: [
                "SHELL": "/bin/sh", "HOME": directory.path, "PATH": "/usr/bin:/bin", "ENV": "/dev/null"
            ]))
        }
        try addShell()
        var activated: UUID?
        var requestedClose: UUID?
        var requestedNewTab = false
        workspace.onRequestCloseTab = { requestedClose = $0 }
        let bar = MacWorkspaceBar(workspace: workspace, page: .terminal, openHome: {}, openSettings: {},
                                  openTab: { activated = $0 }, newTab: { requestedNewTab = true }) { EmptyView() }
        let host = NSHostingView(rootView: bar)
        host.safeAreaRegions.remove(.container)
        let window = TabStripWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 32),
                                   styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.configureMainWindowChrome()
        XCTAssertFalse(window.isMovable, "AppKit must not move the window when a tab receives a drag")
        window.isOpaque = false
        window.backgroundColor = .clear
        window.isReleasedWhenClosed = false
        // System menu windows can otherwise intercept tracking when the pointer is at the screen edge.
        window.level = .popUpMenu
        window.acceptsMouseMovedEvents = true
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }

        func click(x: CGFloat) async throws {
            let point = NSPoint(x: x, y: host.bounds.midY)
            func event(_ type: NSEvent.EventType) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                                 timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: window.windowNumber, context: nil,
                                                 eventNumber: 1, clickCount: 1, pressure: 1))
            }
            activated = nil
            requestedNewTab = false
            let previousBell = workspace.localTerminals.first?.notificationsEnabled
            NSApp.postEvent(try event(.leftMouseUp), atStart: true)
            window.sendEvent(try event(.leftMouseDown))
            let deadline = ContinuousClock.now + .seconds(1)
            while activated == nil && requestedClose == nil && !requestedNewTab &&
                    workspace.localTerminals.first?.notificationsEnabled == previousBell && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
        }

        func placeUnderPointer(x: CGFloat) async throws {
            // Moving only this fixture generates native tracking events without moving the user's pointer.
            let pointer = NSEvent.mouseLocation
            let point = NSPoint(x: x, y: host.bounds.midY)
            window.testPointer = point
            let target = window.convertPoint(toScreen: point)
            window.setFrameOrigin(NSPoint(x: window.frame.minX + pointer.x - target.x,
                                          y: window.frame.minY + pointer.y - target.y))
            window.orderFrontRegardless()
            let enter = try XCTUnwrap(NSEvent.enterExitEvent(with: .mouseEntered,
                location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, trackingNumber: 0, userData: nil))
            let move = try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 0, pressure: 0))
            host.mouseEntered(with: enter)
            window.sendEvent(move)
            host.mouseMoved(with: move)
            try await Task.sleep(for: .milliseconds(200))
        }
        func scrollView(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            return view.subviews.lazy.compactMap { scrollView(in: $0) }.first
        }
        func windowDragRegions(in view: NSView) -> [NSRect] {
            if view is MacTitleBarDragRegion.DragView { return [view.convert(view.bounds, to: nil)] }
            return view.subviews.flatMap { windowDragRegions(in: $0) }
        }
        func attachBar(_ name: String) throws {
            let rendered = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rendered)
            let preview = XCTAttachment(data: try XCTUnwrap(rendered.representation(using: .png, properties: [:])),
                                        uniformTypeIdentifier: "public.png")
            preview.name = name
            preview.lifetime = .keepAlways
            add(preview)
        }
        try await Task.sleep(for: .milliseconds(120))
        host.layoutSubtreeIfNeeded()
        let oneTab = try XCTUnwrap(scrollView(in: host))
        XCTAssertEqual(oneTab.bounds.height, 32, accuracy: 1)
        let singleWidth = oneTab.bounds.width
        XCTAssertLessThanOrEqual(singleWidth, 190)
        let fullWidthTitle = ("１２３４５６７８９０１２" as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 12)])
        XCTAssertGreaterThanOrEqual(singleWidth - 8 - 26, fullWidthTitle.width)
        let firstFrame = oneTab.convert(oneTab.bounds, to: nil)
        let originalOrigin = window.frame.origin
        try await placeUnderPointer(x: firstFrame.maxX + 30)
        try await click(x: firstFrame.maxX + 19)
        XCTAssertTrue(requestedNewTab, "The add button is immediately after the tab")
        try await click(x: firstFrame.midX)
        XCTAssertEqual(activated, workspace.tabs.first?.id)
        try attachBar("mac-tab-strip-one-process")
        do {
            // SwiftUI can ignore hover in an inactive app even when its window is frontmost.
            // Keep activation scoped to the two hover events.
            let wasActive = NSApp.isActive
            defer { if !wasActive && NSApp.isActive { NSApp.deactivate() } }
            if !wasActive {
                NSApp.activate(ignoringOtherApps: true)
                window.makeKeyAndOrderFront(nil)
                for _ in 0..<50 where !window.isKeyWindow { try await Task.sleep(for: .milliseconds(10)) }
            }
            try await placeUnderPointer(x: firstFrame.maxX - 14)
            try attachBar("mac-tab-strip-one-process-hovered")
            let shell = try XCTUnwrap(workspace.localTerminals.first)
            XCTAssertFalse(shell.notificationsEnabled)
            try await placeUnderPointer(x: firstFrame.maxX - 36)
            try await click(x: firstFrame.maxX - 36)
            XCTAssertTrue(shell.notificationsEnabled)
            XCTAssertNil(requestedClose)
            try await placeUnderPointer(x: firstFrame.maxX + 30)
            try attachBar("mac-tab-strip-bell-on")
            try await click(x: firstFrame.maxX - 36)
            XCTAssertFalse(shell.notificationsEnabled)
            try await placeUnderPointer(x: firstFrame.maxX - 14)
            try await click(x: firstFrame.maxX - 14)
            XCTAssertEqual(requestedClose, workspace.tabs.first?.id, "Hover exposes the close button at the trailing edge")
            requestedClose = nil
            try await placeUnderPointer(x: firstFrame.maxX + 30)
            try await click(x: firstFrame.maxX - 14)
            XCTAssertNil(requestedClose, "The selected tab does not keep a close button after hover ends")
        }
        window.testPointer = nil
        window.setFrameOrigin(originalOrigin)
        try addShell()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(try XCTUnwrap(scrollView(in: host)).bounds.width, 2 * singleWidth, accuracy: 1)
        try addShell()
        let ids = workspace.tabs.map(\.id)
        func verifyThreeTabs() async throws {
            host.layoutSubtreeIfNeeded()
            let scroll = try XCTUnwrap(scrollView(in: host))
            let strip = scroll.convert(scroll.bounds, to: nil)
            XCTAssertEqual(strip.width, 3 * singleWidth, accuracy: 1)
            try await click(x: strip.maxX + 19)
            XCTAssertTrue(requestedNewTab, "The add button follows the last tab")
            for (index, id) in ids.enumerated() {
                // Hit both sides of the title area so name-dependent sizing cannot pass by coincidence.
                for fraction: CGFloat in [0.15, 0.85] {
                    try await click(x: strip.minX + strip.width * (CGFloat(index) + fraction) / 3)
                    XCTAssertEqual(activated, id, "Tab \(index + 1)")
                }
            }
        }
        try await Task.sleep(for: .milliseconds(120))
        try await verifyThreeTabs()
        let shells = workspace.localTerminals
        // The shell, sleep, and the interactive text filter have different live process names.
        shells[1].sendInput(Data("sleep 60\n".utf8))
        shells[2].sendInput(Data("unexpand\n".utf8))
        let deadline = ContinuousClock.now + .seconds(5)
        while (shells[1].title != "sleep" || shells[2].title != "unexpand") && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(40))
        }
        XCTAssertEqual(shells[1].title, "sleep")
        XCTAssertEqual(shells[2].title, "unexpand")
        XCTAssertEqual(Set(shells.map(\.title)).count, 3)
        try await verifyThreeTabs()
        try attachBar("mac-tab-strip-three-processes")

        // Drag the first tab past the last tab, keeping the same running shells.
        let dragStrip = try XCTUnwrap(scrollView(in: host))
        let dragFrame = dragStrip.convert(dragStrip.bounds, to: nil)
        let start = NSPoint(x: dragFrame.minX + singleWidth / 2, y: dragFrame.midY)
        let end = NSPoint(x: dragFrame.maxX - singleWidth / 4, y: dragFrame.midY)
        let dragRegions = windowDragRegions(in: host)
        XCTAssertFalse(dragRegions.contains { $0.intersects(dragFrame) })
        XCTAssertTrue(dragRegions.contains { $0.contains(NSPoint(x: dragFrame.maxX + 70, y: dragFrame.midY)) })
        let frameBeforeDrag = window.frame
        func mouse(_ type: NSEvent.EventType, at point: NSPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }
        func drag(from start: NSPoint, to end: NSPoint) throws {
            for step in 1...8 {
                let x = start.x + (end.x - start.x) * CGFloat(step) / 8
                NSApp.postEvent(try mouse(.leftMouseDragged, at: NSPoint(x: x, y: start.y)), atStart: false)
            }
            NSApp.postEvent(try mouse(.leftMouseUp, at: end), atStart: false)
            window.sendEvent(try mouse(.leftMouseDown, at: start))
        }
        try drag(from: start, to: end)
        let reorderDeadline = ContinuousClock.now + .seconds(2)
        while workspace.tabs.last?.id != ids[0], ContinuousClock.now < reorderDeadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(workspace.tabs.map(\.id), [ids[1], ids[2], ids[0]])
        XCTAssertEqual(window.frame, frameBeforeDrag)

        window.setContentSize(NSSize(width: 540, height: 32))
        for _ in 3..<20 { try addShell() }
        let lastID = try XCTUnwrap(workspace.tabs.last?.id)
        workspace.selectTab(lastID)
        let scroll = try XCTUnwrap(scrollView(in: host))
        let document = try XCTUnwrap(scroll.documentView)
        let scrollDeadline = ContinuousClock.now + .seconds(3)
        while (scroll.documentVisibleRect.minX <= 0 || scroll.documentVisibleRect.maxX < document.bounds.maxX - 1)
                && ContinuousClock.now < scrollDeadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertGreaterThan(scroll.documentVisibleRect.minX, 0)
        let strip = scroll.convert(scroll.bounds, to: nil)
        try attachBar("mac-tab-narrow-overflow")
        try await click(x: strip.maxX - 50)
        XCTAssertEqual(activated, lastID)

        // A drag in a scrolled strip must use the tabs at that visible position.
        let previousID = workspace.tabs[workspace.tabs.count - 2].id
        let compactWidth = document.bounds.width / CGFloat(workspace.tabs.count)
        try drag(from: NSPoint(x: strip.maxX - compactWidth / 2, y: strip.midY),
                 to: NSPoint(x: strip.maxX - compactWidth * 1.7, y: strip.midY))
        let scrolledReorderDeadline = ContinuousClock.now + .seconds(2)
        while workspace.tabs.last?.id != previousID, ContinuousClock.now < scrolledReorderDeadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(workspace.tabs.suffix(2).map(\.id), [lastID, previousID])
    }
}
