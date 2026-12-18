import CryptoKit
import XCTest
#if os(iOS)
import UserNotifications
#endif
@testable import JIKA

/// The body actually crossing the gateway. Decode the request without using a
/// live device token or sending a notification to the user's phone.
struct TerminalTestPush: Decodable {
    let kind: String
    let signal: String
    let grant: String
    let expires: Int
    let preview: String?

    static func decode(_ request: URLRequest) throws -> Self {
        let envelopes = try JSONDecoder().decode([String: APNSGateway.Envelope].self, from: XCTUnwrap(request.httpBody))
        let signed = try XCTUnwrap(envelopes["request"])
        let body = try APNSGateway.decodeBase64URL(signed.body)
        let result = try JSONDecoder().decode(Self.self, from: body)
        XCTAssertEqual(result.grant, envelopes["grant"]?.signature)
        let fields = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        var expected: Set<String> = ["grant", "signal", "expires", "kind"]
        if result.preview != nil { expected.insert("preview") }
        XCTAssertEqual(Set(fields.keys), expected)
        return result
    }
}

@MainActor
final class TerminalAlertTests: XCTestCase {
    private func device() throws -> PairingIdentity {
        let name = "JIKA.terminal.alert." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: name) }
        let keys = Curve25519.Signing.PrivateKey().rawRepresentation + Curve25519.KeyAgreement.PrivateKey().rawRepresentation
        return try PairingIdentity(keyMaterial: keys, defaults: defaults, now: Date.init)
    }

    private let token = String(repeating: "a1", count: 32)

    func testOnlyAttentionStatesCanBeSignedAndOnlyTheRegisteredPhoneCanReadTheTab() async throws {
        let mac = try device(), phone = try device(), other = try device()
        let subscription = UUID(), tab = UUID()
        try phone.pair(with: mac.pairingCode)
        try mac.pair(with: phone.pairingCode)
        let proof = try APNSGateway.terminalGrant(identity: phone, mac: mac.fingerprint,
                                                 local: (token, "sandbox"), subscription: subscription)
        XCTAssertEqual(try APNSGateway.terminalSubscription(proof, identity: mac, phone: phone.fingerprint), subscription)
        XCTAssertTrue(TerminalFrame.alertSubscription(id: UUID(), grant: proof).isValid)
        var events = Set<UUID>()
        for state in TerminalProgramStatus.allCases {
            let make = { try APNSGateway.terminalAlertRequest(tab: tab, status: state, phone: phone.fingerprint,
                                                             grant: proof, identity: mac) }
            if state == .idle || state == .working {
                XCTAssertThrowsError(try make())
                continue
            }
            let request = try make()
            XCTAssertEqual(request.url?.absoluteString, "https://jika-apns-dev.hideden.dev/push")
            XCTAssertEqual(request.httpMethod, "POST")
            let push = try TerminalTestPush.decode(request)
            XCTAssertEqual(push.kind, "terminal-" + state.rawValue)
            XCTAssertEqual(Double(push.expires), Date().timeIntervalSince1970 + 300, accuracy: 3)
            XCTAssertLessThan(push.signal.utf8.count, 3000)
            XCTAssertFalse(push.signal.contains(tab.uuidString))
            let result = try APNSGateway.readTerminalAlert(signal: push.signal, kind: push.kind, identity: phone)
            XCTAssertEqual(result.sender, mac.fingerprint)
            XCTAssertEqual(result.tab, tab)
            XCTAssertEqual(result.subscription, subscription)
            XCTAssertEqual(result.status, state)
            XCTAssertTrue(events.insert(result.id).inserted)
            XCTAssertThrowsError(try APNSGateway.readTerminalAlert(signal: push.signal, kind: "terminal-idle", identity: phone))
            XCTAssertThrowsError(try APNSGateway.readTerminalAlert(signal: push.signal, kind: push.kind, identity: other))
            XCTAssertThrowsError(try APNSGateway.readTerminalAlert(signal: String(push.signal.dropLast(5)),
                                                                    kind: push.kind, identity: phone))
        }
        XCTAssertEqual(events.count, 6)
        let push = try TerminalTestPush.decode(APNSGateway.terminalAlertRequest(tab: tab, status: .done,
                                                                phone: phone.fingerprint, grant: proof, identity: mac))
        try phone.forgetPeer(mac.fingerprint, announceToAccount: false)
        XCTAssertThrowsError(try APNSGateway.readTerminalAlert(signal: push.signal, kind: push.kind, identity: phone))
    }

    func testExplicitMessageIsSealedWithTheTabAndNeverAppearsInTheGatewayFields() async throws {
        let host = try device(), viewer = try device()
        try host.pair(with: viewer.pairingCode)
        try viewer.pair(with: host.pairingCode)
        let proof = try APNSGateway.terminalGrant(identity: viewer, mac: host.fingerprint,
                                                 local: (token, "sandbox"), subscription: UUID())
        let tab = UUID()
        for message in ["ビルドが終わりました 🔔", String(repeating: "\\", count: 320)] {
            let request = try APNSGateway.terminalAlertRequest(tab: tab, status: .done, phone: viewer.fingerprint,
                                                               grant: proof, identity: host, message: message)
            let push = try TerminalTestPush.decode(request)
            XCTAssertEqual(push.kind, "terminal-done")
            XCTAssertFalse(push.signal.contains(message))
            XCTAssertNil(push.preview, "A grant from an older phone must still work")
            XCTAssertLessThanOrEqual(push.signal.utf8.count, 3000)
            let notice = try APNSGateway.readTerminalAlert(signal: push.signal, kind: push.kind, identity: viewer)
            XCTAssertEqual(notice.tab, tab)
            XCTAssertEqual(notice.message, message)
        }
        for invalid in ["", "   ", "a\nb", "\u{202e}x", "a\u{1b}b", String(repeating: "あ", count: 107)] {
            XCTAssertThrowsError(try APNSGateway.terminalAlertRequest(tab: tab, status: .done, phone: viewer.fingerprint,
                                                                      grant: proof, identity: host, message: invalid))
        }
        XCTAssertThrowsError(try APNSGateway.terminalAlertRequest(tab: tab, status: .permission, phone: viewer.fingerprint,
                                                                  grant: proof, identity: host, message: "fake"))
    }

    func testSignedDestinationsAreOpaqueAndNeedAnOptedInRecipient() async throws {
        let host = try device(), viewer = try device()
        try host.pair(with: viewer.pairingCode)
        try viewer.pair(with: host.pairingCode)
        let key = TerminalNotificationPreview.Key(macVerifier: try APNSGateway.decodeBase64URL(host.apnsOwnerPublicKey))
        let subscription = UUID()
        func grant(_ allows: Bool) throws -> APNSGateway.Envelope {
            try APNSGateway.terminalGrant(identity: viewer, mac: host.fingerprint, local: (token, "sandbox"),
                                         subscription: subscription, previewKey: key.publicKey, notificationActions: allows)
        }
        let proof = try grant(true)
        let demo = "http://localhost:3000/demo?test=only-on-phone"
        let actions: [NotificationDestination] = [.home, .screen, .files, .browser(demo)]
        for action in actions {
            for text in [nil, "screen"] as [String?] {
                let request = try APNSGateway.terminalAlertRequest(tab: nil, status: .done, phone: viewer.fingerprint,
                                                                   grant: proof, identity: host, message: text, action: action)
                let push = try TerminalTestPush.decode(request)
                XCTAssertEqual(push.kind, "terminal-notice")
                XCTAssertFalse(push.signal.contains(demo))
                let result = try APNSGateway.readTerminalAlert(signal: push.signal, kind: push.kind, identity: viewer)
                XCTAssertNil(result.tab)
                XCTAssertEqual(result.action, action)
                XCTAssertEqual(result.subscription, subscription)
                XCTAssertEqual(result.message, text)
                let displayed = try TerminalNotificationPreview.open(XCTUnwrap(push.preview), signal: push.signal) { _ in key }
                XCTAssertEqual(displayed, text ?? action.defaultMessage)
                XCTAssertFalse(displayed.contains("only-on-phone"))
                XCTAssertThrowsError(try APNSGateway.readTerminalAlert(signal: push.signal, kind: "terminal-done", identity: viewer))
                let live = TerminalFrame.liveAlert(.init(action: action, message: text))
                XCTAssertEqual(TerminalFrame.decode(String(decoding: try JSONEncoder().encode(live), as: UTF8.self)), live)
            }
        }
        for invalid in ["", "terminal", "file:///tmp/x", "data:text/plain,abc", "http://user:pass@localhost",
                        "https://user@localhost", "about:blank", "http://local\nhost", "not a url", "ftp://localhost"] {
            XCTAssertNil(NotificationDestination(argument: invalid))
        }
        XCTAssertThrowsError(try APNSGateway.terminalAlertRequest(tab: nil, status: .done, phone: viewer.fingerprint,
                                                                  grant: grant(false), identity: host, action: .home))
        XCTAssertThrowsError(try APNSGateway.terminalAlertRequest(tab: nil, status: .done, phone: viewer.fingerprint,
                                                                  grant: proof, identity: host))
        XCTAssertThrowsError(try APNSGateway.terminalAlertRequest(tab: UUID(), status: .done, phone: viewer.fingerprint,
                                                                  grant: proof, identity: host, action: .files))
        XCTAssertThrowsError(try APNSGateway.terminalAlertRequest(tab: nil, status: .permission, phone: viewer.fingerprint,
                                                                  grant: proof, identity: host, action: .screen))
        let oversized = NotificationDestination.browser(demo + String(repeating: "z", count: 3000))
        XCTAssertThrowsError(try APNSGateway.terminalAlertRequest(tab: nil, status: .done, phone: viewer.fingerprint,
                                                                  grant: proof, identity: host, action: oversized))
    }

    func testPreviewIsBoundToOnePhoneOneMacAndOneUnexpiredNotification() async throws {
        let host = try device(), viewer = try device(), other = try device()
        try host.pair(with: viewer.pairingCode)
        try viewer.pair(with: host.pairingCode)
        let subscription = UUID(), tab = UUID()
        let verifier = try APNSGateway.decodeBase64URL(host.apnsOwnerPublicKey)
        let key = TerminalNotificationPreview.Key(macVerifier: verifier)
        let id = TerminalNotificationPreview.keyID(for: subscription)
        let publicKey = try XCTUnwrap(key.publicKey)
        let proof = try APNSGateway.terminalGrant(identity: viewer, mac: host.fingerprint, local: (token, "sandbox"),
                                                 subscription: subscription, previewKey: publicKey)
        XCTAssertTrue(TerminalFrame.alertSubscription(id: UUID(), grant: proof).isValid)
        XCTAssertThrowsError(try APNSGateway.terminalGrant(identity: viewer, mac: host.fingerprint, local: (token, "sandbox"),
                                                          subscription: subscription, previewKey: Data(repeating: 0, count: 31)))
        for state in TerminalProgramStatus.allCases where state.requiresAttention {
            let request = try APNSGateway.terminalAlertRequest(tab: tab, status: state, phone: viewer.fingerprint,
                                                               grant: proof, identity: host)
            XCTAssertNil(try TerminalTestPush.decode(request).preview, "Automatic events keep their localized alert")
        }
        for message in ["手動通知のテスト 🔔", String(repeating: "\\", count: 320), String(repeating: "\"", count: 320)] {
            let request = try APNSGateway.terminalAlertRequest(tab: tab, status: .done, phone: viewer.fingerprint,
                                                               grant: proof, identity: host, message: message)
            let push = try TerminalTestPush.decode(request)
            let preview = try XCTUnwrap(push.preview)
            XCTAssertLessThanOrEqual(push.signal.utf8.count + preview.utf8.count, 3800)
            XCTAssertLessThanOrEqual(try XCTUnwrap(request.httpBody).count, 10240)
            XCTAssertFalse(preview.contains(message))
            XCTAssertFalse(preview.contains(tab.uuidString))
            XCTAssertEqual(try TerminalNotificationPreview.open(preview, signal: push.signal) { $0 == id ? key : nil }, message)
            let tabNotice = try APNSGateway.readTerminalAlert(signal: push.signal, kind: push.kind, identity: viewer)
            XCTAssertEqual(tabNotice.tab, tab)
            XCTAssertEqual(tabNotice.message, message)
            XCTAssertThrowsError(try TerminalNotificationPreview.open(preview, signal: push.signal) { _ in nil })
            XCTAssertThrowsError(try TerminalNotificationPreview.open(preview, signal: push.signal) { _ in .init(macVerifier: verifier) })
            XCTAssertThrowsError(try TerminalNotificationPreview.open(preview, signal: push.signal + "A") { _ in key })
            XCTAssertThrowsError(try TerminalNotificationPreview.open(preview, signal: push.signal,
                                      now: Date(timeIntervalSince1970: Double(push.expires))) { _ in key })
            var corrupted = try APNSGateway.decodeBase64URL(preview)
            corrupted[corrupted.count - 1] ^= 1
            XCTAssertThrowsError(try TerminalNotificationPreview.open(APNSGateway.base64URL(corrupted),
                                                                      signal: push.signal) { _ in key })
            let forged = try TerminalNotificationPreview.seal(message: message, expires: push.expires, signal: push.signal,
                                                              subscription: subscription, publicKey: publicKey) {
                try other.signPushBody($0, purpose: .terminalPreview)
            }
            XCTAssertThrowsError(try TerminalNotificationPreview.open(forged, signal: push.signal) { _ in key })
        }
    }

    #if os(iOS)
    func testReplacedRegistrationRevokesItsOwnPreviewButReconnectPreservesIt() async throws {
        let suite = "JIKA.preview.cleanup." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let keys = Curve25519.Signing.PrivateKey().rawRepresentation + Curve25519.KeyAgreement.PrivateKey().rawRepresentation
        let phone = try PairingIdentity(keyMaterial: keys, defaults: defaults, now: Date.init)
        let mac = try device(), other = try device()
        let revision = UUID()
        try phone.pair(with: mac.pairingCode, pairingRevision: revision)
        try phone.pair(with: other.pairingCode)
        let old = UUID(), keep = UUID()
        defer { TerminalPreviewKeyStore.remove(old); TerminalPreviewKeyStore.remove(keep) }
        func register(_ host: PairingIdentity, _ subscription: UUID) throws -> String {
            let registration = try XCTUnwrap(phone.browserDataStoreIdentifier(for: host.fingerprint))
            let key = TerminalPreviewKeyStore.preferenceKey(for: registration)
            defaults.set(subscription.uuidString, forKey: key)
            let verifier = try APNSGateway.decodeBase64URL(host.apnsOwnerPublicKey)
            XCTAssertNotNil(TerminalPreviewKeyStore.prepare(subscription: subscription, verifier: verifier))
            return key
        }
        let oldPreference = try register(mac, old), otherPreference = try register(other, keep)
        let oldID = TerminalNotificationPreview.keyID(for: old), keepID = TerminalNotificationPreview.keyID(for: keep)
        let original = try XCTUnwrap(TerminalPreviewKeyStore.read(oldID))
        try phone.pair(with: mac.pairingCode, pairingRevision: revision)
        XCTAssertEqual(TerminalPreviewKeyStore.read(oldID), original)
        try phone.pair(with: mac.pairingCode, pairingRevision: UUID())
        XCTAssertNil(defaults.string(forKey: oldPreference))
        XCTAssertNil(TerminalPreviewKeyStore.read(oldID))
        XCTAssertEqual(defaults.string(forKey: otherPreference), keep.uuidString)
        XCTAssertNotNil(TerminalPreviewKeyStore.read(keepID))
        try phone.forgetPeer(other.fingerprint, announceToAccount: false)
        XCTAssertNil(defaults.string(forKey: otherPreference))
        XCTAssertNil(TerminalPreviewKeyStore.read(keepID))
    }

    func testNotificationServiceUsesOnlyPreviewKeyAndKeepsOriginalOnFailure() async throws {
        let host = try device(), phone = try device()
        try host.pair(with: phone.pairingCode)
        try phone.pair(with: host.pairingCode)
        let subscription = UUID(), tab = UUID()
        defer { TerminalPreviewKeyStore.remove(subscription) }
        let verifier = try APNSGateway.decodeBase64URL(host.apnsOwnerPublicKey)
        let key = try XCTUnwrap(TerminalPreviewKeyStore.prepare(subscription: subscription, verifier: verifier))
        XCTAssertEqual(key, TerminalPreviewKeyStore.prepare(subscription: subscription, verifier: verifier))
        XCTAssertNil(TerminalPreviewKeyStore.prepare(subscription: subscription, verifier: Data(repeating: 7, count: 32)))
        let proof = try APNSGateway.terminalGrant(identity: phone, mac: host.fingerprint, local: (token, "sandbox"),
                                                 subscription: subscription, previewKey: XCTUnwrap(key.publicKey))
        let message = "テストが成功しました ✅"
        let push = try TerminalTestPush.decode(APNSGateway.terminalAlertRequest(tab: tab, status: .done, phone: phone.fingerprint,
                                                              grant: proof, identity: host, message: message))
        let preview = try XCTUnwrap(push.preview)
        let original = UNMutableNotificationContent()
        original.title = "JIKA"
        original.body = "ターミナルの作業が完了しました。"
        original.categoryIdentifier = "JIKA_TERMINAL"
        original.userInfo = ["kind": push.kind, "s": push.signal, "p": preview]
        func render(_ content: UNNotificationContent) throws -> UNNotificationContent {
            let service = NotificationService()
            var results: [UNNotificationContent] = []
            let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
            service.didReceive(request) { results.append($0) }
            service.serviceExtensionTimeWillExpire()
            XCTAssertEqual(results.count, 1)
            return try XCTUnwrap(results.first)
        }
        let result = try render(original)
        XCTAssertEqual(result.body, message)
        XCTAssertEqual(result.title, original.title)
        XCTAssertEqual(result.userInfo as? [String: String], original.userInfo as? [String: String])
        XCTAssertNotEqual(original.body, message)
        let tap = try XCTUnwrap(OutgoingConnections.AlertTap(result.userInfo))
        XCTAssertEqual(try APNSGateway.readTerminalAlert(signal: tap.signal, kind: tap.kind, identity: phone).tab, tab)
        for change in [["s": "swapped"], ["p": "missing"], ["kind": "terminal-auth"]] {
            let altered = try XCTUnwrap(original.mutableCopy() as? UNMutableNotificationContent)
            for (field, value) in change { altered.userInfo[field] = value }
            XCTAssertEqual(try render(altered).body, original.body)
        }
        TerminalPreviewKeyStore.remove(subscription)
        XCTAssertEqual(try render(original).body, original.body)
        XCTAssertNotEqual(key.publicKey, TerminalPreviewKeyStore.prepare(subscription: subscription, verifier: verifier)?.publicKey)
        XCTAssertEqual(try render(original).body, original.body)
    }
    #endif

    func testLiveMacNotificationsAreNegotiatedAndValidated() throws {
        enum Previous: Codable, Equatable { case requestPermission }
        let encoder = JSONEncoder(), decoder = JSONDecoder()
        let request = TerminalFrame.requestPermission(supportsLiveAlerts: true, notificationActions: true)
        XCTAssertEqual(try decoder.decode(Previous.self, from: encoder.encode(request)), .requestPermission)
        XCTAssertEqual(try decoder.decode(TerminalFrame.self, from: encoder.encode(Previous.requestPermission)), .requestPermission())
        let tab = UUID()
        for status in TerminalProgramStatus.allCases {
            let frame = TerminalFrame.liveAlert(TerminalNotice(tab: tab, status: status))
            let wire = String(decoding: try encoder.encode(frame), as: UTF8.self)
            XCTAssertEqual(TerminalFrame.decode(wire), status.requiresAttention ? frame : nil)
        }
        let forged = TerminalFrame.liveAlert(TerminalNotice(tab: tab, status: .done, message: "first\nsecond"))
        XCTAssertNil(TerminalFrame.decode(String(decoding: try encoder.encode(forged), as: UTF8.self)))
    }

    func testSubscriptionIsRestrictedToOneMacOnePhoneAndTheCorrectTopic() async throws {
        let mac = try device(), phone = try device(), other = try device()
        let subscription = UUID()
        XCTAssertThrowsError(try APNSGateway.terminalGrant(identity: phone, mac: mac.fingerprint,
                                                         local: (token, "sandbox"), subscription: subscription))
        try phone.pair(with: mac.pairingCode)
        try mac.pair(with: phone.pairingCode)
        try phone.pair(with: other.pairingCode)
        try other.pair(with: phone.pairingCode)
        let grant = try APNSGateway.terminalGrant(identity: phone, mac: mac.fingerprint, local: (token, "sandbox"),
                                                  subscription: subscription)
        XCTAssertThrowsError(try APNSGateway.terminalSubscription(grant, identity: other, phone: phone.fingerprint))
        let forged = APNSGateway.Envelope(body: grant.body, signature: String(repeating: "a", count: 86))
        XCTAssertThrowsError(try APNSGateway.terminalSubscription(forged, identity: mac, phone: phone.fingerprint))
        XCTAssertThrowsError(try APNSGateway.terminalGrant(identity: phone, mac: mac.fingerprint,
                                                         local: (token, "sandbox"), subscription: subscription,
                                                         topic: APNSGateway.macTopic))
        XCTAssertThrowsError(try APNSGateway.terminalGrant(identity: phone, mac: mac.fingerprint,
                                                         local: (token, "production"), subscription: subscription,
                                                         topic: APNSGateway.App.phone.developmentTopic))
        XCTAssertThrowsError(try APNSGateway.terminalGrant(identity: phone, mac: mac.fingerprint,
                                                         local: ("", "sandbox"), subscription: subscription))
    }

    func testCatalogAndPermissionStayCompatibleWithOlderPeers() async throws {
        struct OldTab: Codable, Equatable {
            let id: UUID
            let number: Int
            let title: String
        }
        enum OldFrame: Codable, Equatable {
            case tabs([OldTab], more: Bool, allowsCreation: Bool)
            case permission(Bool, allowsInput: Bool?, supportsSplit: Bool?, maximumAttachments: Int?)
        }
        let oldTab = OldTab(id: UUID(), number: 1, title: "codex")
        let newTab = TerminalTabInfo(id: oldTab.id, number: 1, title: "codex", status: .permission)
        let old: [OldFrame] = [.tabs([oldTab], more: false, allowsCreation: true),
                               .permission(true, allowsInput: false, supportsSplit: true, maximumAttachments: 20)]
        let upgraded: [TerminalFrame] = [.tabs([newTab], allowsCreation: true),
                                        .permission(true, allowsInput: false, supportsSplit: true,
                                                    maximumAttachments: 20, supportsAlerts: true)]
        let legacy: [TerminalFrame] = [.tabs([.init(id: oldTab.id, number: 1, title: oldTab.title)], allowsCreation: true),
                                      .permission(true, allowsInput: false, supportsSplit: true, maximumAttachments: 20)]
        for i in old.indices {
            XCTAssertEqual(try JSONDecoder().decode(OldFrame.self, from: JSONEncoder().encode(upgraded[i])), old[i])
            XCTAssertEqual(try JSONDecoder().decode(TerminalFrame.self, from: JSONEncoder().encode(old[i])), legacy[i])
        }
        let extra: [TerminalFrame] = [.requestAlertTabs, .alertSubscription(id: UUID(), grant: nil),
                                      .alertResult(id: UUID(), accepted: false)]
        for frame in upgraded + extra {
            XCTAssertEqual(TerminalFrame.decode(String(decoding: try JSONEncoder().encode(frame), as: UTF8.self)), frame)
        }
        let bogus = APNSGateway.Envelope(body: String(repeating: "x", count: 3073), signature: String(repeating: "q", count: 86))
        XCTAssertFalse(TerminalFrame.alertSubscription(id: UUID(), grant: bogus).isValid)
    }
}
