import AppKit
import CryptoKit
import SwiftUI
import Vision
import XCTest
@testable import JIKA

@MainActor
final class MacHomeGuidanceTests: XCTestCase {
    func testRegistrationBlockerNamesThePushRouteBeforeBusyStates() async throws {
        let defaults = try preferences()
        let host = try identity()
        let model = SessionModel(role: .mac, identityProvider: { host }, cloudPreferences: defaults)
        try await waitUntil { model.canSetUpPush }
        XCTAssertNil(MacRegistrationBlocker(model))

        model.personalPairing = PersonalPairingPrompt(peerName: "Test iPhone", comparisonCode: "123456",
                                                     approved: false, isIncoming: true)
        XCTAssertEqual(MacRegistrationBlocker(model), .busy)
        XCTAssertFalse(MacRegistrationBlocker.busy.opensSettings)

        // Settings can only fix a route that was turned off, so that reason wins while both apply.
        ConnectionRoute.apns.setEnabled(false, in: defaults)
        XCTAssertEqual(MacRegistrationBlocker(model), .pushOff)
        XCTAssertTrue(MacRegistrationBlocker.pushOff.opensSettings)
        model.personalPairing = nil
        XCTAssertEqual(MacRegistrationBlocker(model), .pushOff)
        ConnectionRoute.apns.setEnabled(true, in: defaults)
        try await waitUntil { MacRegistrationBlocker(model) == nil }
    }

    func testCompletedRegistrationResolvesTheAddedDeviceOrTheReselectedPeer() {
        typealias Sheet = MacDeviceRegistrationSheet
        XCTAssertEqual(Sheet.registeredDevice(known: ["A"], current: ["A", "B"], selected: "A"), "B")
        // A known device that registers again adds no entry.
        XCTAssertEqual(Sheet.registeredDevice(known: ["A", "B"], current: ["A", "B"], selected: "B"), "B")
        XCTAssertEqual(Sheet.registeredDevice(known: [], current: ["A", "B"], selected: "B"), "B")
        XCTAssertNil(Sheet.registeredDevice(known: ["C"], current: ["A", "B", "C"], selected: "C"))
        XCTAssertNil(Sheet.registeredDevice(known: ["A"], current: ["A"], selected: nil))
        XCTAssertNil(Sheet.registeredDevice(known: ["A"], current: ["A"], selected: "Z"))
    }

    func testEmptyPermissionsPageStartsBothFlowsAndYieldsToTheTable() async throws {
        let defaults = try preferences()
        let host = try identity()
        let model = SessionModel(role: .mac, identityProvider: { host }, cloudPreferences: defaults)
        var requested: [KeyRegistrationMethod] = []
        let size = NSSize(width: 700, height: 520)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let hosting = NSHostingController(rootView: MacReceiveTab(model: model, connections: MacConnections(setup: model),
                                                                   guests: MacGuestReception(),
                                                                   addDevice: { requested.append($0) },
                                                                   expanded: .constant(nil)))
        hosting.sizingOptions = []
        window.contentViewController = hosting
        window.setContentSize(size)
        window.makeKeyAndOrderFront(nil)
        try await waitUntil { model.canSetUpPush }
        try click(try await label(L("permissions.empty.add.qr"), in: window), in: window)
        try await waitUntil { requested == [.qr] }
        try click(try await label(L("invitation.code.issue"), in: window), in: window)
        try await waitUntil { requested == [.qr, .code] }

        let peer = try identity()
        try model.savePairingCode(peer.pairingCode)
        XCTAssertTrue(model.updateReceiverDevice(peer.fingerprint) {
            $0.name = "iPhone Duo"
            $0.isListed = true
        })
        _ = try await label("iPhone Duo", in: window)
        XCTAssertThrowsError(try locate(L("permissions.empty.add.qr"), in: window))
    }

    func testFirstRunShowsTheAddChoicesInTheSidebarAndOpensTheQRSheet() async throws {
        let owner = try identity()
        let preferences = try preferences()
        let setup = SessionModel(role: .mac, identityProvider: { owner }, cloudPreferences: preferences,
                                 pushRouteStore: TestPushRoutes())
        setup.updatePushDeviceToken(Data(repeating: 0x12, count: 32))
        let connections = MacConnections(setup: setup)
        let root = MacUnifiedView(model: setup, connections: connections, guestReception: MacGuestReception(preferences: preferences),
                                  navigation: MacWorkspaceNavigation(), openTerminal: { _, _ in })
        let controller = NSHostingController(rootView: root)
        controller.sizingOptions = []
        let window = NSWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            setup.cancelKeyRegistration()
            window.close()
        }
        window.setContentSize(NSSize(width: 1040, height: 790))
        window.makeKeyAndOrderFront(nil)
        let sidebar = CGRect(x: 0, y: 0, width: 0.25, height: 1)
        let detail = CGRect(x: 0.25, y: 0, width: 0.75, height: 1)
        XCTAssertTrue(connections.permissionDevices.isEmpty)
        // With no device yet, the choices under "Add a New Device" are visible without a click.
        _ = try await label(L("qr.code.display"), in: window, region: sidebar)
        _ = try await label(L("guest.invite.action"), in: window, region: sidebar)
        _ = try await label(L("guest.connect.action"), in: window, region: sidebar)
        _ = try await label(L("invitation.code.issue"), in: window, region: detail)
        try await waitUntil { setup.canSetUpPush }
        try click(try await label(L("permissions.empty.add.qr"), in: window, region: detail), in: window)
        try await waitUntil { window.attachedSheet != nil && setup.pushPairingQR != nil }
        XCTAssertNil(setup.registrationCode)
    }

    func testCompletedQRRegistrationLeadsToThatDevicesPermissions() async throws {
        let macEnvironment = APNSGateway.macTopic == APNSGateway.App.mac.rawValue ? "production" : "sandbox"
        let macKey = try identity(), phoneKey = try identity()
        let defaults = try preferences()
        weak var recipient: SessionModel?
        let mac = SessionModel(role: .mac, identityProvider: { macKey }, cloudStore: TestCloudMailbox(),
                               cloudPreferences: defaults, pushRouteStore: TestPushRoutes(),
                               sendRegistrationPush: { request in
            let wire = try self.object(XCTUnwrap(request.httpBody))
            let fields = try self.object(self.decode(XCTUnwrap((wire["request"] as? [String: String])?["body"])))
            let reply: [String: Any] = ["kind": try XCTUnwrap(fields["kind"]), "session": try XCTUnwrap(fields["session"]),
                                        "s": try XCTUnwrap(fields["signal"])]
            let handled = await recipient?.receiveBilateralRegistration(reply)
            XCTAssertEqual(handled, true)
        })
        let phone = SessionModel(role: .phone, identityProvider: { phoneKey }, cloudStore: TestCloudMailbox(),
                                 cloudPreferences: defaults, pushRouteStore: TestPushRoutes(),
                                 sendRegistrationPush: { request in
            let wire = try self.object(XCTUnwrap(request.httpBody))
            let info: [String: Any] = ["frame": try XCTUnwrap(wire["frame"] as? String),
                                       "x": try XCTUnwrap(wire["proof"] as? [String: String]),
                                       "aps": ["content-available": 1]]
            await mac.receiveRegistrationNotice(try XCTUnwrap(KeyExchangeNotice(userInfo: info)))
            if !mac.registrationComplete { throw APNSGatewayError.invalidResponse }
        })
        recipient = phone
        mac.updatePushDeviceToken(Data(repeating: 0xb7, count: 32), environment: macEnvironment)
        phone.updatePushDeviceToken(Data(repeating: 0x4a, count: 32), environment: "sandbox")

        var opened: String?
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 520, height: 460),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer {
            mac.cancelKeyRegistration()
            window.close()
        }
        window.contentViewController = NSHostingController(rootView:
            MacDeviceRegistrationSheet(model: mac, initialMethod: .qr, openPermissions: { opened = $0 }))
        window.makeKeyAndOrderFront(nil)
        try await waitUntil { mac.pushPairingQR != nil }
        let joined = await phone.joinMacRegistrationQR(try XCTUnwrap(mac.pushPairingQR))
        XCTAssertTrue(joined, phone.registrationError ?? "")
        try await waitUntil { mac.registrationComplete }
        XCTAssertEqual(mac.registeredPeerFingerprints, [phoneKey.fingerprint])
        try click(try await label(L("permissions.set.up"), in: window), in: window)
        try await waitUntil { opened != nil }
        XCTAssertEqual(opened, phoneKey.fingerprint)
    }

    private struct NotVisible: Error, CustomStringConvertible {
        let description: String
    }

    // SwiftUI does not vend NSButton instances for these buttons, so find the rendered text instead.
    private func locate(_ title: String, in window: NSWindow,
                        region: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)) throws -> NSPoint {
        let content = try XCTUnwrap(window.contentView)
        content.layoutSubtreeIfNeeded()
        content.displayIfNeeded()
        guard let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds) else {
            throw NotVisible(description: "Could not render \(title) at \(content.bounds)")
        }
        content.cacheDisplay(in: content.bounds, to: bitmap)
        guard let image = bitmap.cgImage else { throw NotVisible(description: "No image for \(title)") }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["ja-JP", "en-US"]
        try VNImageRequestHandler(cgImage: image).perform([request])
        let lines = (request.results ?? []).filter {
            region.contains(CGPoint(x: $0.boundingBox.midX, y: $0.boundingBox.midY))
        }.compactMap { $0.topCandidates(1).first }
        let search = title.filter { !$0.isWhitespace }
        guard let match = lines.first(where: { $0.string.filter { !$0.isWhitespace }.localizedCaseInsensitiveContains(search) }),
              let rect = try match.boundingBox(for: match.string.startIndex..<match.string.endIndex)?.boundingBox else {
            throw NotVisible(description: "\(title) is not visible. Visible text: " + lines.map(\.string).joined(separator: " • "))
        }
        let bounds = content.bounds
        let point = NSPoint(x: bounds.minX + bounds.width * rect.midX,
                            y: bounds.minY + bounds.height * (content.isFlipped ? 1 - rect.midY : rect.midY))
        return content.convert(point, to: nil)
    }

    private func label(_ title: String, in window: NSWindow,
                       region: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)) async throws -> NSPoint {
        let deadline = ContinuousClock.now + .seconds(5)
        while true {
            do {
                return try locate(title, in: window, region: region)
            } catch let missing as NotVisible {
                guard ContinuousClock.now < deadline else { throw missing }
                try await Task.sleep(for: .milliseconds(100))
            }
        }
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

    private func waitUntil(file: StaticString = #filePath, line: UInt = #line, _ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !predicate() {
            guard ContinuousClock.now < deadline else {
                XCTFail("The window did not reach its expected state", file: file, line: line)
                throw CocoaError(.userCancelled)
            }
            try await Task.sleep(for: .milliseconds(25))
        }
    }

    private func preferences() throws -> UserDefaults {
        let suite = "JIKA.MacHomeGuidance." + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        return preferences
    }

    private func identity() throws -> PairingIdentity {
        let material = Curve25519.Signing.PrivateKey().rawRepresentation + Curve25519.KeyAgreement.PrivateKey().rawRepresentation
        return try PairingIdentity(keyMaterial: material, defaults: preferences(), now: Date.init)
    }

    private func object(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func decode(_ value: String) throws -> Data {
        let standard = value.replacingOccurrences(of: "_", with: "/").replacingOccurrences(of: "-", with: "+")
        return try XCTUnwrap(Data(base64Encoded: standard + String(repeating: "=", count: (4 - standard.count % 4) % 4)))
    }
}
