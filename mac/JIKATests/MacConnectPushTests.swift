import AppKit
import CryptoKit
import Vision
import SwiftUI
import UserNotifications
import XCTest
@testable import JIKA

@MainActor
final class MacConnectPushTests: XCTestCase {
    func testMacBannerBodiesResolveInEachShippedLocalization() throws {
        let bodies = [
            "A paired device is requesting a connection to this Mac.",
            "A Mac responded to your connection request.",
            "A device is requesting registration with this Mac.",
            "A Mac responded to your device registration request.",
            "A guest is requesting a connection to this Mac.",
            "A Mac responded to your guest connection request."
        ]
        for language in ["en", "ja"] {
            let directory = try XCTUnwrap(Bundle.main.url(forResource: language, withExtension: "lproj"))
            let bundle = try XCTUnwrap(Bundle(url: directory))
            func localized(_ key: String) -> String {
                bundle.localizedString(forKey: key, value: "MISSING", table: nil)
            }
            for key in bodies {
                let body = localized(key)
                XCTAssertNotEqual(body, "MISSING", "\(language): \(key)")
                if language == "en" {
                    XCTAssertEqual(body, key)
                } else {
                    XCTAssertNotEqual(body, key)
                }
            }
            XCTAssertEqual(localized("JIKA_CONNECTION_REQUEST"), localized(bodies[0]))
            let device = "作業用 Duo 100%"
            let oldNamedBody = String(format: localized("JIKA_CONNECTION_REQUEST_FROM"), device)
            XCTAssertEqual(oldNamedBody, language == "en"
                ? "\(device) is requesting a connection to this Mac."
                : "\(device)から、このMacへの接続リクエストが届きました。")
        }
    }

    func testBannersValidateThePayloadAndOnlyConnectionRequestsOfferRejection() throws {
        typealias Category = MacConnectionNotice.Category
        let session = UUID()
        func payload(_ category: Category, _ kind: String?) -> [String: Any] {
            var info: [String: Any] = ["aps": ["category": category.rawValue],
                                      "s": "PLS1.sample", "session": session.uuidString]
            if let kind { info["kind"] = kind }
            return info
        }
        XCTAssertEqual(MacConnectionNotice(info: payload(.connectionRequest, nil)), .connectionRequest("PLS1.sample"))
        XCTAssertEqual(MacConnectionNotice(info: payload(.connectionReply, "answer")), .connectionReply(session))
        XCTAssertEqual(MacConnectionNotice(info: payload(.registrationReply, "enrollment-reply")), .registrationReply)
        XCTAssertNil(MacConnectionNotice(info: ["s": "PLS1.sample"]))
        XCTAssertNil(MacConnectionNotice(info: ["aps": ["category": Category.connectionRequest.rawValue], "s": "invalid"]))
        XCTAssertNil(MacConnectionNotice(info: payload(.connectionRequest, "answer")))
        XCTAssertNil(MacConnectionNotice(info: payload(.guestRequest, nil)))
        XCTAssertNil(MacConnectionNotice(info: payload(.registrationReply, "answer")))

        let host = try identity()
        for mode in [KeyExchangeMode.registration, .guest] {
            for method in [KeyRegistrationMethod.qr, .code] {
                let invite = try KeyExchangeBridge.makeInvite(identity: host, token: String(repeating: "af", count: 32),
                    environment: "sandbox", gatewayURL: APNSGateway.serviceURL(for: "sandbox"),
                    mode: mode, guestCode: mode == .guest ? "JGI2.test" : nil, method: method)
                let request = try KeyExchangeBridge.request(invite: invite, attempt: UUID(),
                    op: invite.supportsBilateralPush ? "enroll" : "channel-offer", identity: nil, frame: "YWJj")
                let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
                let category: Category = mode == .guest ? .guestRequest : .registrationRequest
                var info: [String: Any] = ["aps": ["category": category.rawValue], "frame": "YWJj", "x": try XCTUnwrap(wire["proof"])]
                XCTAssertEqual(MacConnectionNotice(info: info), mode == .guest ? .guestRequest : .registrationRequest)
                info["aps"] = ["category": Category.connectionRequest.rawValue]
                XCTAssertNil(MacConnectionNotice(info: info))
            }
        }

        let categories = MacConnectionNotice.categories
        XCTAssertEqual(Set(categories.map(\.identifier)), Set(Category.allCases.map(\.rawValue)))
        for category in categories {
            let actions = category.actions
            let expected = category.identifier == Category.connectionRequest.rawValue
                ? [MacConnectionNotice.reviewID, MacConnectionNotice.rejectID] : [MacConnectionNotice.reviewID]
            XCTAssertEqual(actions.map(\.identifier), expected)
            XCTAssertTrue(actions[0].options.contains(.foreground))
            if let reject = actions.first(where: { $0.identifier == MacConnectionNotice.rejectID }) {
                XCTAssertTrue(reject.options.contains(.authenticationRequired))
                XCTAssertTrue(reject.options.contains(.destructive))
            }
        }
    }

    func testVisibleDeliveryStartsProcessingOnceWithoutOpeningAWindow() async throws {
        let local = try identity()
        let defaults = try preferences()
        let setup = SessionModel(role: .mac, identityProvider: { local }, cloudPreferences: defaults,
                                 pushRouteStore: TestPushRoutes())
        let delegate = JIKAAppDelegate(model: setup, preferences: defaults)
        let info: [String: Any] = ["aps": ["category": MacConnectionNotice.Category.connectionRequest.rawValue],
                                   "s": "PLS1.test"]
        delegate.application(NSApp, didReceiveRemoteNotification: info)
        XCTAssertEqual(delegate.presentationOptions(for: info), [.banner, .list])
        let deadline = ContinuousClock.now + .seconds(2)
        while setup.pushProgress.attempts.isEmpty && ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertEqual(setup.pushProgress.attempts.count, 1)
        XCTAssertEqual(setup.pushProgress.attempts.first?.stage, .waitingForToken)
        XCTAssertFalse(NSApp.windows.contains { $0.delegate === delegate })
    }

    func testReviewOpensTheRelevantPageWithoutReplayingAnyNotification() async throws {
        let local = try identity()
        let defaults = try preferences()
        let setup = SessionModel(role: .mac, identityProvider: { local }, cloudPreferences: defaults,
                                 pushRouteStore: TestPushRoutes())
        let autosave = "JIKA.PushReviewTest." + UUID().uuidString
        defer { NSWindow.removeFrame(usingName: autosave + ".v2") }
        let delegate = JIKAAppDelegate(model: setup, windowAutosaveName: autosave, preferences: defaults)
        let signal = "PLS1.old-notification"
        let destinations: [(MacConnectionNotice, MacDestination)] = [
            (.connectionRequest(signal), .incomingPush(signal)), (.registrationRequest, .permissions),
            (.registrationReply, .permissions), (.connectionReply(UUID()), .permissions),
            (.guestRequest, .inviteGuest), (.guestReply, .connectGuest)
        ]
        for (notice, destination) in destinations {
            for action in [UNNotificationDefaultActionIdentifier, MacConnectionNotice.reviewID] {
                await delegate.handleConnectionAction(action, notice: notice)
                let window = try XCTUnwrap(NSApp.windows.compactMap { $0 as? UnifiedWorkspaceWindow }.first { $0.delegate === delegate })
                defer { window.orderOut(nil) }
                XCTAssertEqual(window.navigation.page, .home)
                XCTAssertEqual(window.navigation.destination, destination)
                XCTAssertFalse(window.workspace.hasTabs)
                XCTAssertTrue(setup.pushProgress.attempts.isEmpty)
                XCTAssertEqual(setup.phase, .idle)
                window.navigation.showPreferences(.appearance)
                await delegate.handleConnectionAction(UNNotificationDismissActionIdentifier, notice: notice)
                XCTAssertEqual(window.navigation.page, .settings)
            }
        }
    }

    func testConnectionListIncludesPushOnlyAndDualRouteMacsOnce() throws {
        let client = try identity()
        let pushHost = try identity()
        let dualHost = try identity()
        let incomingPeer = try identity()
        let routes = TestPushRoutes()
        for host in [pushHost, dualHost] {
            let grants = try register(client: client, host: host)
            try routes.save(grants.outgoing)
        }
        try routes.save(register(client: incomingPeer, host: client).incoming)
        let setup = SessionModel(role: .mac, identityProvider: { client }, cloudPreferences: try preferences(), pushRouteStore: routes)
        setup.personalDevices = [PersonalDevice(id: dualHost.fingerprint, name: "DualMac", kind: .mac)]
        let connections = MacConnections(setup: setup)
        let hosts = connections.registered.visibleTargets
        XCTAssertEqual(Set(hosts.map(\.id)), [pushHost.fingerprint, dualHost.fingerprint])
        XCTAssertEqual(hosts.count, 2)
        XCTAssertFalse(hosts.contains { $0.id == incomingPeer.fingerprint })
        XCTAssertTrue(setup.canConnectUsingPush(to: pushHost.fingerprint))
        XCTAssertTrue(setup.canConnectUsingPush(to: dualHost.fingerprint))
        XCTAssertTrue(hosts.first { $0.id == dualHost.fingerprint }?.canConnectUsingCloud == true)
        XCTAssertEqual(setup.preferredOutgoingSignaling(for: dualHost.fingerprint), .cloud)
        XCTAssertEqual(setup.preferredOutgoingSignaling(for: pushHost.fingerprint), .push)
    }

    func testDebugLogIsLastInSettingsAndOpensTheNativeSavePanel() async throws {
        XCTAssertEqual(MacPreferencesSection.allCases.last, .debugLog)
        let local = try identity()
        let setup = SessionModel(role: .mac, identityProvider: { local }, cloudPreferences: try preferences(),
                                 pushRouteStore: TestPushRoutes())
        let navigation = MacWorkspaceNavigation()
        navigation.showPreferences(.appearance)
        let root = MacUnifiedView(cloudInvitationInbox: CloudInvitationInbox(), model: setup,
                                  connections: MacConnections(setup: setup), guestReception: MacGuestReception(),
                                  navigation: navigation, openTerminal: { _, _ in })
        let size = NSSize(width: 820, height: 540)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let controller = NSHostingController(rootView: root)
        controller.sizingOptions = []
        window.contentViewController = controller
        window.setContentSize(size)
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(200))
        try click(label(L("デバッグログ"), in: window), in: window)
        let deadline = ContinuousClock.now + .seconds(3)
        while navigation.preferences != .debugLog && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(navigation.preferences, .debugLog)
        try click(label(L("ログを保存"), in: window), in: window)
        let panelDeadline = ContinuousClock.now + .seconds(5)
        while window.attachedSheet == nil && ContinuousClock.now < panelDeadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        let panel = try XCTUnwrap(window.attachedSheet as? NSSavePanel)
        defer { if panel.isVisible { panel.cancel(nil) } }
        let filename = try XCTUnwrap(panel.url).lastPathComponent
        XCTAssertTrue(filename.hasPrefix("JIKA-debug-"), filename)
        XCTAssertTrue(filename.hasSuffix(".txt"), filename)
    }

    func testAddButtonOpensRegistrationWithQRAndInvitationCodeChoices() async throws {
        let local = try identity()
        let setup = SessionModel(role: .mac, identityProvider: { local }, cloudPreferences: try preferences(),
                                 pushRouteStore: TestPushRoutes())
        let connections = MacConnections(setup: setup)
        let root = MacUnifiedView(cloudInvitationInbox: CloudInvitationInbox(), model: setup, connections: connections,
                               guestReception: MacGuestReception(), navigation: MacWorkspaceNavigation(), openTerminal: { _, _ in })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 820, height: 540),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let autosave = "JIKA.AddMacTest." + UUID().uuidString
        defer { if let sheet = window.attachedSheet { window.endSheet(sheet) }; window.close()
            NSWindow.removeFrame(usingName: autosave + ".v2")
        }
        window.configureContent(root, defaultSize: NSSize(width: 820, height: 540),
                                minimumSize: NSSize(width: 440, height: 480), autosaveName: autosave)
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(200))
        let addMac = try label(L("Mac を追加"), in: window)
        try click(addMac, in: window)
        let deadline = ContinuousClock.now + .seconds(3)
        while window.attachedSheet == nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
        let sheet = try XCTUnwrap(window.attachedSheet)
        try await Task.sleep(for: .milliseconds(350))
        _ = try label(L("QR を読み取る"), in: sheet)
        let code = try label(L("招待コード"), in: sheet)
        try click(code, in: sheet)
        try await Task.sleep(for: .milliseconds(250))
        _ = try label(L("招待コードを貼り付け"), in: sheet)
        let manual = try label(L("コードを入力する"), in: sheet)
        try click(manual, in: sheet)
        try await Task.sleep(for: .milliseconds(300))
        _ = try label(L("照合に進む"), in: sheet)
        XCTAssertNil(setup.pushPairingQR)
        XCTAssertTrue(setup.registeredPeerFingerprints.isEmpty)
    }

    // SwiftUI does not vend NSButton instances for plain sidebar or sheet buttons.
    // Locate the pixels rendered by this test window so that clicks track its actual layout.
    private func label(_ title: String, in window: NSWindow) throws -> NSPoint {
        let content = try XCTUnwrap(window.contentView)
        content.layoutSubtreeIfNeeded()
        content.displayIfNeeded()
        let bitmap = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds),
                                   "Could not render \(title) at \(content.bounds)")
        content.cacheDisplay(in: content.bounds, to: bitmap)
        let image = try XCTUnwrap(bitmap.cgImage)
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["ja-JP", "en-US"]
        try VNImageRequestHandler(cgImage: image).perform([request])
        let lines = (request.results ?? []).compactMap { $0.topCandidates(1).first }
        let search = title.filter { !$0.isWhitespace }
        let match = try XCTUnwrap(lines.first { $0.string.filter { !$0.isWhitespace }.localizedCaseInsensitiveContains(search) },
                                  "画面の文字: " + lines.map(\.string).joined(separator: " • "))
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

    private func preferences() throws -> UserDefaults {
        let suite = "JIKA.MacConnectPush." + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        return preferences
    }

    private func identity() throws -> PairingIdentity {
        let material = Curve25519.Signing.PrivateKey().rawRepresentation + Curve25519.KeyAgreement.PrivateKey().rawRepresentation
        return try PairingIdentity(keyMaterial: material, defaults: preferences(), now: Date.init)
    }

    private func register(client: PairingIdentity, host: PairingIdentity) throws -> (outgoing: APNSRoute, incoming: APNSRoute) {
        let token = String(repeating: "12", count: 32)
        let invite = try KeyExchangeBridge.makeInvite(identity: host, token: token, environment: "sandbox",
                                                      gatewayURL: APNSGateway.serviceURL(for: "sandbox"), mode: .registration, guestCode: nil)
        let attempt = UUID()
        let local = (token: String(repeating: "34", count: 32), environment: "sandbox")
        let hello = try APNSGateway.enrollmentHello(identity: client, invite: invite, attempt: attempt,
                                                     local: local, topic: APNSGateway.macTopic)
        let reply = try APNSGateway.enrollmentReply(to: hello, identity: host, invite: invite, attempt: attempt,
                                                   macToken: token, environment: "sandbox", bilateral: true)
        let outgoing = try APNSGateway.registeredRoute(from: reply.message, identity: client, invite: invite, attempt: attempt, local: local)
        try client.pair(with: host.pairingCode)
        try host.pair(with: client.pairingCode)
        return (outgoing, reply.route)
    }
}
