import AppKit
import CryptoKit
import SwiftUI
import Vision
import XCTest
@testable import JIKA

@MainActor
final class MacHomeGuidanceTests: XCTestCase {
    func testRegistrationBlockerRequiresBothInvitationRoutesToBeDisabled() async throws {
        let defaults = try preferences()
        let host = try identity()
        let model = SessionModel(role: .mac, identityProvider: { host }, cloudPreferences: defaults)
        try await waitUntil { model.canSetUpPush }
        XCTAssertNil(MacRegistrationBlocker(model))

        model.personalPairing = PersonalPairingPrompt(peerName: "Test iPhone", comparisonCode: "123456",
                                                     approved: false, isIncoming: true)
        XCTAssertEqual(MacRegistrationBlocker(model), .busy)
        XCTAssertFalse(MacRegistrationBlocker.busy.opensSettings)

        ConnectionRoute.apns.setEnabled(false, in: defaults)
        XCTAssertEqual(MacRegistrationBlocker(model), .busy)
        model.personalPairing = nil
        XCTAssertNil(MacRegistrationBlocker(model))
        XCTAssertTrue(model.canUseRegistrationInvite)
        ConnectionRoute.signaling.setEnabled(false, in: defaults)
        XCTAssertEqual(MacRegistrationBlocker(model), .pushOff)
        XCTAssertTrue(MacRegistrationBlocker.pushOff.opensSettings)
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
        ConnectionRoute.signaling.setEnabled(false, in: preferences)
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
        ConnectionRoute.signaling.setEnabled(false, in: defaults)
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

    func testMacCanSelectAHandshakeServerBeforePairingWithoutAppleServices() async throws {
        let key = try identity(), prefs = try preferences()
        for route in ConnectionRoute.allCases { route.setEnabled(route == .signaling, in: prefs) }
        let model = SessionModel(role: .mac, identityProvider: { key }, cloudStore: TestCloudMailbox(),
                                 cloudPreferences: prefs, pushRouteStore: TestPushRoutes())
        model.enableConcurrentRegisteredReception()
        XCTAssertTrue(model.canRegisterByHandshake)
        XCTAssertFalse(model.canSetUpPush)
        let view = Form { SignalingSettings(model: model) }.formStyle(.grouped)
            .frame(width: 470, height: 700).defaultAppStorage(prefs)
        let window = NSWindow(contentViewController: NSHostingController(rootView: view))
        window.isReleasedWhenClosed = false
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            window.close()
        }
        window.makeKeyAndOrderFront(nil)
        let custom = try await label(L("signal.server.custom"), in: window)
        try click(custom, in: window)
        try await waitUntil { model.signalBook.selection == .custom }
        _ = try await label(L("signal.server.address"), in: window)
        _ = try await label(L("signal.server.save"), in: window)
        _ = try await label(L("signal.generate.room"), in: window)
        XCTAssertThrowsError(try locate("Scan or paste an invitation", in: window))
        XCTAssertThrowsError(try locate("招待を読み取る", in: window))
        XCTAssertNil(model.handshakeRegistration)
        XCTAssertNil(model.signalBook.receiver)
        XCTAssertTrue(key.registeredPeerFingerprints.isEmpty)
    }

    func testConnectionRoutesToggleFromAnywhereInTheHeader() async throws {
        let host = try identity(), peer = try identity(), prefs = try preferences()
        for route in ConnectionRoute.allCases { route.setEnabled(route == .hotspot, in: prefs) }
        let setup = SessionModel(role: .mac, identityProvider: { host }, cloudStore: TestCloudMailbox(),
                                 cloudPreferences: prefs, pushRouteStore: TestPushRoutes())
        try setup.savePairingCode(peer.pairingCode)
        let view = PeerConnectionRoutes(connections: OutgoingConnections(setup: setup),
                                        fingerprint: peer.fingerprint, incoming: true)
            .frame(width: 632, height: 320, alignment: .top)
            .padding(16).background(JIKAStyle.canvas)
        let window = NSWindow(contentViewController: NSHostingController(rootView: view))
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.makeKeyAndOrderFront(nil)
        let title = try await label(L("peer.routes.title"), in: window)
        let summary = try await label(L("connection.hotspot.title"), in: window)
        try snapshot(window, "Connection routes collapsed")
        XCTAssertThrowsError(try locate("iCloud", in: window))
        try click(title, in: window)
        let detail = try await label("iCloud", in: window)
        try snapshot(window, "Connection routes expanded")
        // The expanded content isn't part of the header button.
        try click(detail, in: window)
        try await Task.sleep(for: .milliseconds(300))
        _ = try locate("iCloud", in: window)
        try click(summary, in: window)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertThrowsError(try locate("iCloud", in: window))
        try click(NSPoint(x: 320, y: title.y - 15), in: window)
        _ = try await label("iCloud", in: window)
        try click(NSPoint(x: 36, y: title.y), in: window)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertThrowsError(try locate("iCloud", in: window))
    }

    func testGuestCodeEntryStaysOpenWhileEditing() async throws {
        let guest = GuestConnectionModel(method: .code)
        let view = GuestConnectionView(hosting: false, stunURL: nil, method: .code, retainedModel: guest)
            .frame(width: 560, height: 610)
        let window = NSWindow(contentViewController: NSHostingController(rootView: view))
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.makeKeyAndOrderFront(nil)
        let header = L("exchange.code.enter")
        let first = try await label(header, in: window)
        XCTAssertThrowsError(try locate(L("pairing.code.verify"), in: window))
        try click(first, in: window)
        let input = try await label(L("guest.invitation.code.title"), in: window)
        try click(input, in: window)
        try await waitUntil { window.firstResponder is NSTextView }
        // Let AppKit deliver the field's queued mouse-up before sending text or another click.
        try await Task.sleep(for: .milliseconds(120))
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        editor.insertText("EXAMPLE", replacementRange: editor.selectedRange())
        _ = try await label("EXAMPLE", in: window)
        _ = try locate(L("pairing.code.verify"), in: window)
        try click(try locate(header, in: window), in: window)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertThrowsError(try locate("EXAMPLE", in: window))
        try click(try locate(header, in: window), in: window)
        _ = try await label("EXAMPLE", in: window)
        XCTAssertEqual(guest.phase, .idle)
    }

    func testGuestHeaderOpensDetailsOnlyFromTheDeviceLink() async throws {
        var opened: [String] = []
        var expanded: String?
        let view = ReceiveDeviceRow(id: "guest", name: "Studio Mac", subtitle: "Guest session", icon: "display",
                                    open: { opened.append($0) },
                                    expanded: Binding(get: { expanded }, set: { expanded = $0 })) {
            Text("Controls")
        }
        .frame(width: 420, height: 180, alignment: .top).padding(16)
        .background(JIKAStyle.canvas)
        let window = NSWindow(contentViewController: NSHostingController(rootView: view))
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.makeKeyAndOrderFront(nil)
        let name = try await label("Studio Mac", in: window)
        let subtitle = try await label("Guest session", in: window)
        try click(name, in: window)
        try await waitUntil { opened == ["guest"] }
        XCTAssertNil(expanded)
        try click(subtitle, in: window)
        try await waitUntil { expanded == "guest" }
        XCTAssertEqual(opened, ["guest"])
        try click(NSPoint(x: 220, y: name.y), in: window)
        try await waitUntil { expanded == nil }
        XCTAssertEqual(opened, ["guest"])
    }

    func testExchangeFingerprintDisclosureAndDecisions() async throws {
        let endpoint = try XCTUnwrap(URL(string: "wss://example.org/exchange"))
        for hosting in [true, false] {
            var approvals = 0, cancellations = 0
            let view = RegistrationFingerprintPanel(code: "4826 3597 6842 7236 4985 2476",
                localFingerprint: String(repeating: "1A", count: 16), peerFingerprint: String(repeating: "2B", count: 16),
                hosting: hosting, deadline: Date().addingTimeInterval(280), approved: false,
                exchange: .init(endpoint: endpoint, setsUpPush: hosting),
                confirm: { approvals += 1 }, cancel: { cancellations += 1 })
                .padding(20).frame(width: hosting ? 508 : 400).fixedSize(horizontal: false, vertical: true)
                .background(JIKAStyle.canvas).tint(JIKAStyle.accent)
            let window = NSWindow(contentViewController: NSHostingController(rootView: view))
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.makeKeyAndOrderFront(nil)
            let title = hosting ? "Receiving" : "Joining"
            let disclosure = try await label(L("pairing.fingerprints.show"), in: window)
            try snapshot(window, title + " verification")
            XCTAssertThrowsError(try locate("example.org", in: window))
            try click(hosting ? disclosure : NSPoint(x: 26, y: disclosure.y), in: window)
            _ = try await label("example.org", in: window)
            // Wait for the disclosure and window resize animations to finish.
            try await Task.sleep(for: .milliseconds(350))
            try snapshot(window, title + " verification expanded")
            XCTAssertEqual(approvals + cancellations, 0)
            let action = hosting ? L("pairing.codes.mismatch") : L("pairing.codes.match.register")
            let footer = CGRect(x: 0, y: 0, width: 1, height: 0.14)
            try click(try await label(action, in: window, region: footer), in: window)
            try await waitUntil { approvals + cancellations == 1 }
            XCTAssertEqual(approvals, hosting ? 0 : 1)
        }
    }

    private func snapshot(_ window: NSWindow, _ name: String) throws {
        let content = try XCTUnwrap(window.contentView)
        content.layoutSubtreeIfNeeded()
        content.displayIfNeeded()
        let bitmap = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds))
        content.cacheDisplay(in: content.bounds, to: bitmap)
        let image = NSImage(cgImage: try XCTUnwrap(bitmap.cgImage), size: content.bounds.size)
        let item = XCTAttachment(image: image)
        item.name = name
        item.lifetime = .keepAlways
        add(item)
    }

    func testPrivateSignalingSettingsOpenTheSavedHostWithoutContactingIt() async throws {
        let key = try identity(), prefs = try preferences()
        XCTAssertTrue(ConnectionRoute.signaling.isEnabled(in: prefs))
        let model = SessionModel(role: .mac, identityProvider: { key }, cloudStore: TestCloudMailbox(),
                                 cloudPreferences: prefs, pushRouteStore: TestPushRoutes())
        model.enableConcurrentRegisteredReception()
        let url = try SignalingServer.endpoint("home.example.org")
        XCTAssertEqual(model.signalBook.receiver?.endpoint, SignalingServer.official)
        XCTAssertEqual(model.signalStatus, .noPeers)
        let view = Form { SignalingSettings(model: model) }.formStyle(.grouped)
            .frame(width: 470, height: 900).defaultAppStorage(prefs)
        let window = NSWindow(contentViewController: NSHostingController(rootView: view))
        window.isReleasedWhenClosed = false
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            window.close()
        }
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(300))
        func checkListeningControls() async throws {
            _ = try await label(L("signal.status.empty"), in: window)
            for removed in ["新しい端末を招待", "Invite a new device", "待ち受けを停止", "Stop listening",
                            "待ち受けを開始", "Start listening"] {
                XCTAssertThrowsError(try locate(removed, in: window))
            }
        }
        try snapshot(window, "Default exchange server on Mac")
        try await checkListeningControls()
        _ = try await label(L("signal.official.name"), in: window)
        // Let AppKit finish a preceding test's gesture and the layout pass
        // after OCR before sending the disclosure mouse events.
        let disclosure = try await label(L("signal.privacy.title"), in: window)
        try await Task.sleep(for: .milliseconds(120))
        try click(disclosure, in: window)
        _ = try await label(L("signal.privacy.policy"), in: window)
        try await Task.sleep(for: .milliseconds(300))
        try snapshot(window, "Exchange privacy on Mac")
        try click(NSPoint(x: 34, y: disclosure.y), in: window)
        // Wait for the disclosure's mouse-up and animation before changing the rows.
        try await Task.sleep(for: .milliseconds(360))
        XCTAssertThrowsError(try locate(L("signal.privacy.policy"), in: window))
        try model.saveCustomExchangeServer(url)
        try await Task.sleep(for: .milliseconds(300))
        try snapshot(window, "Exchange settings on Mac")
        try await checkListeningControls()
        _ = try await label(L("signal.show.code"), in: window)
        _ = try await label(L("signal.generate.room"), in: window)
        XCTAssertEqual(model.signalBook.enrollmentEndpoint, url)
        XCTAssertEqual(model.signalBook.receiver?.endpoint, url)
        XCTAssertEqual(model.signalStatus, .noPeers)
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
        // Vision may straighten apostrophes or read a dash as a Japanese long vowel mark.
        func searchable(_ text: String) -> String {
            text.filter { !$0.isWhitespace }
                .replacingOccurrences(of: "’", with: "'")
                .replacingOccurrences(of: "—", with: "-")
                .replacingOccurrences(of: "ー", with: "-")
        }
        let search = searchable(title)
        guard let match = lines.first(where: { searchable($0.string).localizedCaseInsensitiveContains(search) }) else {
            throw NotVisible(description: "\(title) is not visible. Visible text: " + lines.map(\.string).joined(separator: " • "))
        }
        // OCR may put adjacent buttons on one line. Target the requested button.
        let range = match.string.range(of: title, options: [.caseInsensitive]) ?? (match.string.startIndex..<match.string.endIndex)
        guard let rect = try match.boundingBox(for: range)?.boundingBox else {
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
        let down = try event(.leftMouseDown)
        let up = try event(.leftMouseUp)
        NSApp.postEvent(up, atStart: true)
        NSApp.postEvent(down, atStart: true)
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
