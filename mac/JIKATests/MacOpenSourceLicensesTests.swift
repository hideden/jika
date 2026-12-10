import AppKit
import CryptoKit
import SwiftUI
import Vision
import XCTest
@testable import JIKA

@MainActor
final class MacOpenSourceLicensesTests: XCTestCase {
    func testSettingsAndHelpMenuOpenOneLicensesWindowStartingWithXterm() async throws {
        let suite = "JIKA.Licenses." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let material = Curve25519.Signing.PrivateKey().rawRepresentation + Curve25519.KeyAgreement.PrivateKey().rawRepresentation
        let local = try PairingIdentity(keyMaterial: material, defaults: defaults, now: Date.init)
        let setup = SessionModel(role: .mac, identityProvider: { local }, cloudPreferences: defaults,
                                 pushRouteStore: TestPushRoutes())
        defer { MacOpenSourceLicensesWindow.shared.window?.close() }

        // Settings: the link below the version.
        let navigation = MacWorkspaceNavigation()
        navigation.showPreferences(.general)
        let settings = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 820, height: 540),
                                styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        settings.isReleasedWhenClosed = false
        defer { settings.close() }
        let controller = NSHostingController(rootView: MacUnifiedView(
            model: setup, connections: MacConnections(setup: setup), guestReception: MacGuestReception(),
            navigation: navigation, openTerminal: { _, _ in }))
        controller.sizingOptions = []
        settings.contentViewController = controller
        settings.setContentSize(NSSize(width: 820, height: 540))
        settings.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(250))
        try attachImage(of: settings, named: "mac-settings-licenses-link")
        // The sidebar's lower left, below the version.
        try click(label(L("about.licenses"), in: settings, region: CGRect(x: 0, y: 0, width: 0.3, height: 0.2)), in: settings)
        let window = try await licensesWindow()
        XCTAssertEqual(window.title, L("about.licenses"))
        try await Task.sleep(for: .milliseconds(300))
        let names = OpenSourceLicense.bundled().map(\.name)
        XCTAssertEqual(names.first, "addon-fit")
        let opened = try visibleText(in: window)
        for name in names { XCTAssertTrue(opened.localizedCaseInsensitiveContains(name), "\(name) is missing from: \(opened)") }
        XCTAssertTrue(opened.contains("SourceLair"), opened)
        try attachImage(of: window, named: "mac-licenses-xterm")
        window.appearance = NSAppearance(named: .aqua)
        try await Task.sleep(for: .milliseconds(200))
        try attachImage(of: window, named: "mac-licenses-xterm-light")
        window.appearance = nil

        try click(label("sixel", in: window, region: CGRect(x: 0, y: 0, width: 0.3, height: 1)), in: window)
        try await Task.sleep(for: .milliseconds(300))
        let sixel = try visibleText(in: window)
        XCTAssertTrue(sixel.contains("Joerg Breitbart"), sixel)
        XCTAssertFalse(sixel.contains("SourceLair"), sixel)

        // Help menu: the same window comes forward instead of a second one.
        let delegate = JIKAAppDelegate(model: setup, windowAutosaveName: suite, preferences: defaults,
                                       terminalPasteboard: .general)
        let oldMenu = NSApp.mainMenu, oldWindows = NSApp.windowsMenu, oldServices = NSApp.servicesMenu, oldHelp = NSApp.helpMenu
        defer {
            NSApp.windowsMenu = oldWindows
            NSApp.servicesMenu = oldServices
            NSApp.helpMenu = oldHelp
            NSApp.mainMenu = oldMenu
        }
        delegate.installMainMenu()
        let help = try XCTUnwrap(NSApp.mainMenu?.item(withTitle: L("menu.help"))?.submenu)
        let privacy = try XCTUnwrap(help.item(withTitle: L("about.privacy")))
        let item = try XCTUnwrap(help.item(withTitle: L("about.licenses")))
        XCTAssertEqual(help.index(of: item), help.index(of: privacy) + 1)
        settings.makeKeyAndOrderFront(nil)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
        XCTAssertTrue(MacOpenSourceLicensesWindow.shared.window === window)
        XCTAssertEqual(NSApp.windows.filter { $0.isVisible && $0.title == L("about.licenses") }.count, 1)
        window.close()
        XCTAssertNil(MacOpenSourceLicensesWindow.shared.window)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
        let reopened = try await licensesWindow()
        XCTAssertFalse(reopened === window)
        reopened.close()
    }

    private func licensesWindow() async throws -> NSWindow {
        let deadline = ContinuousClock.now + .seconds(3)
        while MacOpenSourceLicensesWindow.shared.window?.isVisible != true && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        return try XCTUnwrap(MacOpenSourceLicensesWindow.shared.window)
    }

    private func recognizedLines(in window: NSWindow, region: CGRect) throws -> [VNRecognizedText] {
        let content = try XCTUnwrap(window.contentView)
        content.layoutSubtreeIfNeeded()
        content.displayIfNeeded()
        let bitmap = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds))
        content.cacheDisplay(in: content.bounds, to: bitmap)
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["ja-JP", "en-US"]
        try VNImageRequestHandler(cgImage: try XCTUnwrap(bitmap.cgImage)).perform([request])
        return (request.results ?? []).filter {
            region.contains(CGPoint(x: $0.boundingBox.midX, y: $0.boundingBox.midY))
        }.compactMap { $0.topCandidates(1).first }
    }

    private func visibleText(in window: NSWindow) throws -> String {
        try recognizedLines(in: window, region: CGRect(x: 0, y: 0, width: 1, height: 1)).map(\.string).joined(separator: " • ")
    }

    private func label(_ title: String, in window: NSWindow, region: CGRect) throws -> NSPoint {
        let content = try XCTUnwrap(window.contentView)
        let lines = try recognizedLines(in: window, region: region)
        let squeezed = title.filter { !$0.isWhitespace }
        let match = try XCTUnwrap(lines.first {
            $0.string.filter { !$0.isWhitespace }.localizedCaseInsensitiveCompare(squeezed) == .orderedSame
        } ?? lines.first {
            $0.string.filter { !$0.isWhitespace }.localizedCaseInsensitiveContains(squeezed)
        }, "Visible text: " + lines.map(\.string).joined(separator: " • "))
        let rect = try XCTUnwrap(match.boundingBox(for: match.string.startIndex..<match.string.endIndex)?.boundingBox)
        let bounds = content.bounds
        let point = NSPoint(x: bounds.minX + bounds.width * rect.midX,
                            y: bounds.minY + bounds.height * (content.isFlipped ? 1 - rect.midY : rect.midY))
        return content.convert(point, to: nil)
    }

    private func click(_ point: NSPoint, in window: NSWindow) throws {
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                             timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: window.windowNumber, context: nil,
                                             eventNumber: 1, clickCount: 1, pressure: 1))
        }
        NSApp.postEvent(try event(.leftMouseUp), atStart: true)
        window.sendEvent(try event(.leftMouseDown))
    }

    private func attachImage(of window: NSWindow, named name: String) throws {
        let content = try XCTUnwrap(window.contentView)
        let bitmap = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds))
        content.cacheDisplay(in: content.bounds, to: bitmap)
        let attachment = XCTAttachment(data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])),
                                      uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
