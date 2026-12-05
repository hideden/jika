import AppKit
import SwiftUI
import XCTest
@testable import JIKA

@MainActor
final class MacBrowserChromeTests: XCTestCase {
    func testBrowserControlsReceiveClicksBelowTheWorkspaceBar() async throws {
        let model = SessionModel(role: .mac, identityProvider: { throw PairingError.missingPeer })
        let workspace = TerminalWorkspace(model: model)
        let tabs = RemoteBrowserTabs(session: model.browser)
        let window = UnifiedWorkspaceWindow(workspace: workspace, navigation: MacWorkspaceNavigation(),
                                            autosaveName: "JIKA.BrowserChromeTests") {
            VStack(spacing: 0) {
                MacWorkspaceBar(workspace: workspace, page: .terminal, openHome: {}, openSettings: {},
                                openTab: { _ in }, newTab: {}) { EmptyView() }
                RemoteBrowserView(session: model.browser, tabs: tabs)
            }
        }
        window.setContentSize(NSSize(width: 540, height: 380))
        window.center()
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(120))

        let content = try XCTUnwrap(window.contentView)
        let bounds = content.convert(content.bounds, to: nil)
        let toolbarY = bounds.maxY - 48
        let tabsY = bounds.maxY - 81

        func event(_ type: NSEvent.EventType, at point: NSPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }

        func click(_ x: CGFloat, _ y: CGFloat) async throws {
            let point = NSPoint(x: x, y: y)
            NSApp.postEvent(try event(.leftMouseUp, at: point), atStart: true)
            window.sendEvent(try event(.leftMouseDown, at: point))
            try await Task.sleep(for: .milliseconds(100))
        }

        func render() throws -> NSBitmapImageRep {
            let bitmap = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds))
            content.cacheDisplay(in: content.bounds, to: bitmap)
            return bitmap
        }

        func lowerLeftColor(in bitmap: NSBitmapImageRep) throws -> NSColor {
            try XCTUnwrap(bitmap.colorAt(x: 8, y: bitmap.pixelsHigh * 3 / 4))
        }

        let first = tabs.selectedTab
        try await click(bounds.maxX - 24, toolbarY)
        XCTAssertEqual(tabs.tabs.count, 2)
        let second = try XCTUnwrap(tabs.tabs.last)
        XCTAssertTrue(tabs.selectedTab === second)

        try await click(100, tabsY)
        XCTAssertTrue(tabs.selectedTab === first)
        try await click(bounds.midX, toolbarY)
        XCTAssertTrue(window.firstResponder is NSTextView)

        try await click(280, tabsY)
        XCTAssertTrue(tabs.selectedTab === second)
        let pageColor = try lowerLeftColor(in: render())
        try await click(22, tabsY)
        let bitmap = try render()
        XCTAssertNotEqual(try lowerLeftColor(in: bitmap), pageColor)
        try await click(22, tabsY)
        XCTAssertEqual(try lowerLeftColor(in: render()), pageColor)

        let frameBeforeDrag = window.frame
        let start = NSPoint(x: 100, y: tabsY)
        let end = NSPoint(x: 401, y: tabsY)
        for step in 1...8 {
            let point = NSPoint(x: start.x + (end.x - start.x) * CGFloat(step) / 8, y: tabsY)
            NSApp.postEvent(try event(.leftMouseDragged, at: point), atStart: false)
        }
        NSApp.postEvent(try event(.leftMouseUp, at: end), atStart: false)
        window.sendEvent(try event(.leftMouseDown, at: start))
        let reordered = ContinuousClock.now + .seconds(2)
        while tabs.tabs.first === first, ContinuousClock.now < reordered { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertEqual(tabs.tabs.map(\.id), [second.id, first.id])
        XCTAssertTrue(tabs.selectedTab === second)
        XCTAssertEqual(window.frame, frameBeforeDrag)
        try await Task.sleep(for: .milliseconds(180))
        try await click(231, tabsY)
        XCTAssertEqual(tabs.tabs.count, 1)
        XCTAssertTrue(tabs.selectedTab === first)

        let preview = XCTAttachment(data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])),
                                    uniformTypeIdentifier: "public.png")
        preview.name = "Mac browser at its minimum width"
        preview.lifetime = .keepAlways
        add(preview)
    }
}
