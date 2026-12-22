import CryptoKit
import XCTest
@testable import JIKA

@MainActor
final class SignalingServerTests: XCTestCase {
    private func device() throws -> (PairingIdentity, UserDefaults) {
        let name = "JIKA.Signaling.Tests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: name) }
        let bytes = Curve25519.Signing.PrivateKey().rawRepresentation + Curve25519.KeyAgreement.PrivateKey().rawRepresentation
        return (try PairingIdentity(keyMaterial: bytes, defaults: defaults, now: Date.init), defaults)
    }

    func testOnlyDeliveryFailuresCanUseAnAppleRouteBeforeReceipt() {
        for failure in [SignalingProblem.offline, .timeout, .unavailable, .limit] {
            XCTAssertTrue(failure.allowsFallbackBeforeReceipt)
        }
        for failure in [SignalingProblem.access, .address, .pass, .card, .environment, .invalidResponse, .replaced] {
            XCTAssertFalse(failure.allowsFallbackBeforeReceipt)
        }
        for failure in [SignalSocket.Failure.denied, .endpoint, .frame, .replaced] {
            XCTAssertFalse(SignalingProblem.transport(failure).allowsFallbackBeforeReceipt)
        }
        for code in [URLError.Code.serverCertificateUntrusted, .serverCertificateHasBadDate, .secureConnectionFailed,
                     .serverCertificateHasUnknownRoot, .clientCertificateRequired, .userAuthenticationRequired] {
            XCTAssertFalse(SignalingProblem.transport(URLError(code)).allowsFallbackBeforeReceipt)
        }
        for code in [URLError.Code.timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost] {
            XCTAssertTrue(SignalingProblem.transport(URLError(code)).allowsFallbackBeforeReceipt)
        }
        let malformed = DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "bad frame"))
        XCTAssertFalse(SignalingProblem.transport(malformed).allowsFallbackBeforeReceipt)
    }

    func testCanonicalEndpointAndEnvironmentIsolation() throws {
        let endpoint = try SignalingServer.endpoint("  EXAMPLE.org:443  ")
        XCTAssertEqual(endpoint.absoluteString, "wss://example.org/v1/signal")
        XCTAssertEqual(try SignalingServer.endpoint("https://example.org/"), endpoint)
        XCTAssertEqual(try SignalingServer.endpoint("wss://example.org/v1/signal"), endpoint)
        XCTAssertEqual(try SignalingServer.endpoint("example.org:8443").port, 8443)
        #if DEBUG
        XCTAssertEqual(SignalingServer.official.host, "jika-signal-dev.hideden.dev")
        let other = "jika-signal.hideden.dev"
        #else
        XCTAssertEqual(SignalingServer.official.host, "jika-signal.hideden.dev")
        let other = "jika-signal-dev.hideden.dev"
        #endif
        for value in [other, "jika-apns.hideden.dev", "jika-apns-dev.hideden.dev", "ws://example.org",
                      "http://example.org", "wss://me:password@example.org", "https://example.org?secret=value",
                      "wss://example.org/foo", "wss://example.org/%2e%2e/v1/signal", "wss://example.org:65536",
                      "example.org:", "example.org:/", "example.org:/v1/signal", "wss://-example.org", "example_.org",
                      "wss://example.org/#", "wss://exa mple.org", "wss://example.org\nX-JIKA-Room: other", ""] {
            XCTAssertThrowsError(try SignalingServer.endpoint(value), value)
        }
        XCTAssertThrowsError(try SignalingServer.validatedPass("1000000000." + String(repeating: "B", count: 86), for: endpoint))
        XCTAssertThrowsError(try SignalingServer.validatedPass("3000000000." + String(repeating: "B", count: 86), for: SignalingServer.official))
    }

    func testAProtectedSettingsReadFailureDoesNotEnableTheDefaultServer() throws {
        let (client, defaults) = try device(), (host, _) = try device()
        try client.pair(with: host.pairingCode)
        let unavailable = Data("unreadable".utf8)
        _ = try client.trustStore.update(account: "signaling.book.v1", initial: { unavailable }) { _ in unavailable }
        let model = SessionModel(role: .phone, identityProvider: { client }, cloudStore: TestCloudMailbox(),
                                 cloudPreferences: defaults, pushRouteStore: TestPushRoutes())
        XCTAssertNotNil(model.signalSettingsError)
        XCTAssertNil(model.signalEndpoint(for: host.fingerprint))
        XCTAssertNil(model.preferredOutgoingSignaling(for: host.fingerprint))
        XCTAssertThrowsError(try model.selectExchangeServer(.jika))
        XCTAssertEqual(try client.trustStore.read(account: "signaling.book.v1") { Data() }, unavailable)
    }

    func testSignalPrivacyLinksOpenTheMatchingPolicySection() {
        for (language, path) in [("ja", "/privacy/"), ("en", "/en/privacy/")] {
            let url = JIKALinks.signalPrivacy(for: Locale(identifier: language))
            XCTAssertEqual(url.absoluteString, "https://jika.hideden.dev" + path + "#signal")
        }
    }

    func testOfficialSignalNeedsNoSetupAndHonorsEachIndependentSwitch() throws {
        let (client, defaults) = try device(), (host, _) = try device(), (other, _) = try device()
        for peer in [host, other] {
            try peer.pair(with: client.pairingCode)
            try client.pair(with: peer.pairingCode)
        }
        let model = SessionModel(role: .phone, identityProvider: { client }, cloudStore: TestCloudMailbox(),
                                 cloudPreferences: defaults, pushRouteStore: TestPushRoutes())
        let home = OutgoingConnections(setup: model, localDiscovery: nil)
        model.personalDevices = [PersonalDevice(id: host.fingerprint, name: "Mac", kind: .mac)]
        XCTAssertTrue([ConnectionRoute.signaling, .apns, .icloud].allSatisfy { $0.isEnabled(in: defaults) })
        XCTAssertTrue(model.signalBook.destinations.isEmpty)
        XCTAssertTrue(model.signalBook.usesOfficial)
        XCTAssertEqual(model.preferredOutgoingSignaling(for: host.fingerprint), .signaling)
        let first = try model.signalDestination(for: host.fingerprint)
        let receivingKey = try host.signalPair(peer: client.fingerprint, host: true).roomKey()
        XCTAssertEqual(first.card.room, SignalSocket.encode(receivingKey.publicKey.rawRepresentation))
        XCTAssertNotEqual(first.card.room, try model.signalDestination(for: other.fingerprint).card.room)
        XCTAssertNotEqual(first.card.room, SignalSocket.encode(try host.signalPair(peer: client.fingerprint, host: false).roomKey()
            .publicKey.rawRepresentation))
        XCTAssertThrowsError(try host.signalPair(peer: other.fingerprint, host: true).roomKey())
        XCTAssertEqual(first.card.endpoint, SignalingServer.official)
        for route in [ConnectionRoute.apns, .icloud] {
            route.setEnabled(false, in: defaults)
            XCTAssertEqual(model.preferredOutgoingSignaling(for: host.fingerprint), .signaling)
            XCTAssertTrue(home.canConnect(to: host.fingerprint))
        }
        try model.selectExchangeServer(.custom)
        XCTAssertFalse(home.canConnect(to: host.fingerprint))
        XCTAssertThrowsError(try model.signalDestination(for: host.fingerprint))
        XCTAssertFalse(try SignalingBook.load(client).permits(first, identity: client))
        XCTAssertNil(try SignalingBook.load(client).receiver)
        try model.selectExchangeServer(.jika)
        let custom = try SignalingCard(identity: host, endpoint: SignalingServer.endpoint("private.example.org"), key: .init())
        XCTAssertEqual(try model.signalDestination(for: other.fingerprint).card.endpoint, SignalingServer.official)
        XCTAssertThrowsError(try model.saveSignalDestination(code: custom.encode(by: host)))
        try model.saveCustomExchangeServer(custom.endpoint)
        try model.saveSignalDestination(code: custom.encode(by: host))
        XCTAssertEqual(try model.signalDestination(for: host.fingerprint).card, custom)
        XCTAssertFalse(try SignalingBook.load(client).permits(first, identity: client))
        XCTAssertFalse(home.canConnect(to: other.fingerprint))
        XCTAssertEqual(try model.signalDestination(for: host.fingerprint).card, custom)
        ConnectionRoute.signaling.setEnabled(false, in: defaults)
        XCTAssertNil(home.connect(to: host.fingerprint))
        ConnectionRoute.signaling.setEnabled(true, in: defaults)
        XCTAssertFalse(model.signalBook.usesOfficial)
        XCTAssertEqual(try model.signalDestination(for: host.fingerprint).card, custom)
    }

    func testSelectingAProviderNeverLeaksAProfileToAnotherEndpoint() throws {
        let (client, prefs) = try device(), (host, _) = try device()
        try client.pair(with: host.pairingCode)
        try host.pair(with: client.pairingCode)
        func setup() -> SessionModel {
            SessionModel(role: .phone, identityProvider: { client }, cloudStore: TestCloudMailbox(),
                         cloudPreferences: prefs, pushRouteStore: TestPushRoutes())
        }
        let model = setup()
        let saved = try SignalingServer.endpoint("exchange.example.org")
        let other = try SignalingServer.endpoint("other.example.org")
        let privateCard = try SignalingCard(identity: host, endpoint: saved, key: .init())
        let token = "3000000000." + String(repeating: "A", count: 86)
        let code = try privateCard.encode(by: host)
        let automatic = try model.signalDestination(for: host.fingerprint)
        XCTAssertEqual(model.signalBook.displayedChoice, .jika)
        try model.selectExchangeServer(.custom)
        XCTAssertNil(model.signalBook.receiver)
        XCTAssertNil(model.signalBook.enrollmentEndpoint)
        XCTAssertNil(model.signalEndpoint(for: host.fingerprint))
        XCTAssertThrowsError(try model.previewSignalCard(code))
        XCTAssertThrowsError(try model.saveCustomExchangeServer(SignalingServer.official))
        XCTAssertThrowsError(try model.saveCustomExchangeServer(saved, pass: token))
        XCTAssertFalse(try SignalingBook.load(client).usesOfficial)

        try model.saveCustomExchangeServer(saved)
        try model.saveSignalDestination(code: code, pass: token)
        let destination = try model.signalDestination(for: host.fingerprint)
        XCTAssertEqual(destination.pass, token)
        XCTAssertFalse(model.signalBook.permits(automatic, identity: client))
        try model.selectExchangeServer(.jika)
        XCTAssertEqual(setup().signalBook.enrollmentEndpoint, SignalingServer.official)
        // A fresh admission signature need not have identical bytes.
        let restored = try model.signalDestination(for: host.fingerprint)
        try restored.card.validate()
        XCTAssertEqual(restored.card.endpoint, SignalingServer.official)
        XCTAssertEqual(restored.card.room, automatic.card.room)
        XCTAssertEqual(restored.card.fingerprint, automatic.card.fingerprint)
        XCTAssertEqual(restored.registration, automatic.registration)
        XCTAssertNil(restored.pass)
        XCTAssertFalse(model.signalBook.permits(destination, identity: client))
        XCTAssertThrowsError(try model.saveSignalDestination(code: code))
        try model.selectExchangeServer(.custom)
        XCTAssertEqual(try setup().signalDestination(for: host.fingerprint), destination)
        try model.saveCustomExchangeServer(other)
        XCTAssertNil(setup().signalEndpoint(for: host.fingerprint))
        XCTAssertFalse(model.signalBook.permits(destination, identity: client))
        XCTAssertThrowsError(try model.previewSignalCard(code))
        XCTAssertThrowsError(try model.saveSignalDestination(code: code))
        XCTAssertThrowsError(try model.signalDestination(for: host.fingerprint))
        try model.saveCustomExchangeServer(saved)
        XCTAssertEqual(try model.signalDestination(for: host.fingerprint), destination)
    }

    func testPreviousMixedChoicesAreNotMigratedUntilExplicitlySelected() throws {
        let (client, prefs) = try device(), (host, _) = try device(), (other, _) = try device()
        try client.pair(with: host.pairingCode)
        try client.pair(with: other.pairingCode)
        let url = try SignalingServer.endpoint("saved.example.org")
        let card = try SignalingCard(identity: host, endpoint: url, key: .init())
        let registration = try XCTUnwrap(client.browserDataStoreIdentifier(for: host.fingerprint))
        let legacy = try SignalingBook.update(client) {
            $0.destinations[host.fingerprint] = .init(card: card, registration: registration, pass: nil)
            $0.allowOfficial = true
        }
        let model = SessionModel(role: .phone, identityProvider: { client }, cloudStore: TestCloudMailbox(),
                                 cloudPreferences: prefs, pushRouteStore: TestPushRoutes())
        XCTAssertEqual(model.signalBook, legacy)
        XCTAssertNil(model.signalBook.displayedChoice)
        XCTAssertEqual(model.signalEndpoint(for: host.fingerprint), url)
        XCTAssertEqual(model.signalEndpoint(for: other.fingerprint), SignalingServer.official)
        try model.selectExchangeServer(.custom)
        XCTAssertNil(model.signalEndpoint(for: other.fingerprint))
        try model.saveCustomExchangeServer(url)
        XCTAssertEqual(model.signalEndpoint(for: host.fingerprint), url)
        XCTAssertFalse(model.signalBook.usesOfficial)
        XCTAssertEqual(try SignalingBook.load(client).displayedChoice, .custom)
    }

    #if os(macOS)
    func testOneMacChoiceAppliesToPairingAndListening() throws {
        let (identity, prefs) = try device()
        let model = SessionModel(role: .mac, identityProvider: { identity }, cloudStore: TestCloudMailbox(),
                                 cloudPreferences: prefs, pushRouteStore: TestPushRoutes())
        let first = try SignalingServer.endpoint("exchange.example.org")
        let second = try SignalingServer.endpoint("another.example.org")
        let token = "3000000000." + String(repeating: "B", count: 86)
        try model.selectExchangeServer(.custom)
        XCTAssertNil(model.signalBook.receiver)
        XCTAssertNil(model.signalBook.enrollmentEndpoint)
        try model.saveCustomExchangeServer(first, pass: token)
        XCTAssertEqual(model.signalBook.enrollmentEndpoint, first)
        XCTAssertEqual(model.signalBook.receiver, SignalingHost(endpoint: first, pass: token))
        XCTAssertThrowsError(try model.saveCustomExchangeServer(second, pass: "invalid"))
        XCTAssertEqual(model.signalBook.enrollmentEndpoint, first)
        try model.selectExchangeServer(.jika)
        XCTAssertEqual(model.signalBook.receiver, SignalingHost(endpoint: SignalingServer.official, pass: nil))
        XCTAssertEqual(model.signalBook.enrollmentEndpoint, SignalingServer.official)
        try model.selectExchangeServer(.custom)
        XCTAssertEqual(model.signalBook.enrollmentEndpoint, first)
        XCTAssertEqual(model.signalBook.receiver?.pass, token)
        try model.saveCustomExchangeServer(second)
        XCTAssertEqual(model.signalBook.receiver, SignalingHost(endpoint: second, pass: nil))
        XCTAssertEqual(try SignalingBook.load(identity).enrollmentEndpoint, second)
    }

    func testMacReceptionFollowsTheExchangeSwitchAcrossRestart() throws {
        let (identity, defaults) = try device()
        func setup() -> SessionModel {
            let value = SessionModel(role: .mac, identityProvider: { identity }, cloudStore: TestCloudMailbox(),
                                     cloudPreferences: defaults, pushRouteStore: TestPushRoutes())
            value.enableConcurrentRegisteredReception()
            return value
        }
        let model = setup()
        let connections = OutgoingConnections(setup: model, localDiscovery: nil)
        defer { withExtendedLifetime(connections) {} }
        XCTAssertEqual(model.signalStatus, .noPeers)
        XCTAssertEqual(model.signalBook.receiver?.endpoint, SignalingServer.official)
        ConnectionRoute.signaling.setEnabled(false, in: defaults)
        XCTAssertEqual(model.signalStatus, .off)
        XCTAssertFalse(model.canRegisterByHandshake)
        XCTAssertEqual(setup().signalStatus, .off)
        ConnectionRoute.signaling.setEnabled(true, in: defaults)
        XCTAssertEqual(model.signalStatus, .noPeers)
        XCTAssertTrue(model.canRegisterByHandshake)
        XCTAssertEqual(setup().signalStatus, .noPeers)
        try model.selectExchangeServer(.custom)
        XCTAssertEqual(setup().signalStatus, .off)
    }

    func testLegacyListenerStopMigratesOnceWithoutLosingThePrivateServer() throws {
        for initiallyEnabled in [true, false] {
            let (identity, defaults) = try device()
            let endpoint = try SignalingServer.endpoint("exchange.example.org")
            let host = SignalingHost(endpoint: endpoint, pass: "3000000000." + String(repeating: "B", count: 86))
            try SignalingBook.update(identity) {
                $0.selection = .custom
                $0.host = host
                $0.registrationServer = endpoint
                $0.stoppedListening = true
            }
            ConnectionRoute.signaling.setEnabled(initiallyEnabled, in: defaults)
            func setup() -> SessionModel {
                let model = SessionModel(role: .mac, identityProvider: { identity }, cloudStore: TestCloudMailbox(),
                                         cloudPreferences: defaults, pushRouteStore: TestPushRoutes())
                model.enableConcurrentRegisteredReception()
                return model
            }
            let model = setup()
            let connections = OutgoingConnections(setup: model, localDiscovery: nil)
            defer { withExtendedLifetime(connections) {} }
            XCTAssertFalse(model.isConnectionRouteEnabled(.signaling))
            XCTAssertEqual(model.signalStatus, .off)
            XCTAssertFalse(model.canRegisterByHandshake)
            XCTAssertTrue(model.isConnectionRouteEnabled(.icloud))
            XCTAssertTrue(model.isConnectionRouteEnabled(.apns))
            XCTAssertEqual(setup().signalStatus, .off)

            ConnectionRoute.signaling.setEnabled(true, in: defaults)
            XCTAssertEqual(model.signalBook.receiver, host)
            XCTAssertEqual(model.signalBook.enrollmentEndpoint, endpoint)
            XCTAssertEqual(model.signalStatus, .noPeers)
            XCTAssertNil(try SignalingBook.load(identity).stoppedListening)
            XCTAssertEqual(setup().signalBook.receiver, host)
        }
    }

    func testLegacyEnabledListenerKeepsTheExchangeServerOn() throws {
        let (identity, defaults) = try device()
        try SignalingBook.update(identity) { $0.stoppedListening = false }
        let model = SessionModel(role: .mac, identityProvider: { identity }, cloudStore: TestCloudMailbox(),
                                 cloudPreferences: defaults, pushRouteStore: TestPushRoutes())
        model.enableConcurrentRegisteredReception()
        XCTAssertTrue(model.isConnectionRouteEnabled(.signaling))
        XCTAssertEqual(model.signalStatus, .noPeers)
        XCTAssertNil(try SignalingBook.load(identity).stoppedListening)
    }
    #endif

    func testPairSpecificProofOnlyMatchesTheSelectedDirectionAndRoom() throws {
        let (a, _) = try device(), (b, _) = try device(), (c, _) = try device()
        try a.pair(with: b.pairingCode)
        try b.pair(with: a.pairingCode)
        let key = Curve25519.Signing.PrivateKey()
        let room = SignalSocket.encode(key.publicKey.rawRepresentation)
        func publicID(_ local: PairingIdentity, peer: PairingIdentity, host: Bool, address: URL, to: String) throws -> String {
            let pair = try local.signalPair(peer: peer.fingerprint, host: host).callerKey(endpoint: address, room: to)
            return SignalSocket.encode(pair.publicKey.rawRepresentation)
        }
        let server = SignalingServer.official
        let id = try publicID(a, peer: b, host: true, address: server, to: room)
        XCTAssertEqual(id, try publicID(b, peer: a, host: false, address: server, to: room))
        XCTAssertNotEqual(id, try publicID(b, peer: a, host: true, address: server, to: room))
        XCTAssertNotEqual(id, try publicID(a, peer: b, host: true, address: SignalingServer.endpoint("example.org"), to: room))
        XCTAssertNotEqual(id, try publicID(a, peer: b, host: true, address: server, to: a.apnsOwnerPublicKey))
        XCTAssertNotEqual(id, b.apnsOwnerPublicKey)
        XCTAssertThrowsError(try publicID(c, peer: a, host: true, address: server, to: room))
    }

    func testCardRequiresRegistrationAndRejectsSubstitution() throws {
        let (host, _) = try device(), (client, _) = try device(), (other, _) = try device()
        let endpoint = try SignalingServer.endpoint("my.example.org")
        let card = try SignalingCard(identity: host, endpoint: endpoint, key: .init())
        let code = try card.encode(by: host)
        XCTAssertThrowsError(try SignalingCard.read(code, identity: client))
        XCTAssertThrowsError(try card.encode(by: other))
        try client.pair(with: host.pairingCode)
        var assembler = SignalQR.Assembler(kind: .signalServer)
        var result: String?
        for frame in try SignalQR.frames(for: code, kind: .signalServer) { result = try assembler.add(frame) }
        XCTAssertEqual(result, code)
        XCTAssertEqual(try SignalingCard.read(code, identity: client).card, card)
        let prefix = SignalQR.Kind.signalServer.prefix
        var bytes = try APNSGateway.decodeBase64URL(String(code.dropFirst(prefix.count)))
        bytes[0] ^= 1
        XCTAssertThrowsError(try SignalingCard.read(prefix + SignalSocket.encode(bytes), identity: client))
        let replacement = try SignalingCard(identity: host, endpoint: SignalingServer.official, key: .init())
        let otherCode = try replacement.encode(by: host)
        let otherBytes = try APNSGateway.decodeBase64URL(String(otherCode.dropFirst(prefix.count)))
        bytes.replaceSubrange(0..<64, with: otherBytes.prefix(64))
        XCTAssertThrowsError(try SignalingCard.read(prefix + SignalSocket.encode(bytes), identity: client))
    }

    func testPrivateTargetPriorityPersistsOnlyForTheSameRegistration() async throws {
        let (client, defaults) = try device(), (host, _) = try device(), (other, _) = try device()
        try client.pair(with: host.pairingCode)
        try client.pair(with: other.pairingCode)
        let card = try SignalingCard(identity: host, endpoint: SignalingServer.endpoint("example.org"), key: .init())
        let code = try card.encode(by: host)
        let token = "3000000000." + String(repeating: "A", count: 86)
        func setup() -> SessionModel {
            let value = SessionModel(role: .phone, identityProvider: { client }, cloudStore: TestCloudMailbox(),
                                     cloudPreferences: defaults, pushRouteStore: TestPushRoutes())
            value.personalDevices = [host, other].map { PersonalDevice(id: $0.fingerprint, name: "Mac", kind: .mac) }
            return value
        }
        let model = setup()
        let home = OutgoingConnections(setup: model, localDiscovery: nil)
        XCTAssertTrue(ConnectionRoute.signaling.isEnabled(in: defaults))
        ConnectionRoute.signaling.setEnabled(false, in: defaults)
        XCTAssertThrowsError(try model.saveSignalDestination(code: code))
        XCTAssertEqual(model.preferredOutgoingSignaling(for: host.fingerprint), .cloud)
        ConnectionRoute.signaling.setEnabled(true, in: defaults)
        try model.saveCustomExchangeServer(card.endpoint)
        XCTAssertEqual(try model.previewSignalCard(code), card)
        XCTAssertTrue(model.signalBook.destinations.isEmpty)
        try model.saveSignalDestination(code: code, pass: token)
        XCTAssertEqual(model.preferredOutgoingSignaling(for: host.fingerprint), .signaling)
        XCTAssertEqual(model.preferredOutgoingSignaling(for: other.fingerprint), .cloud)
        XCTAssertEqual(setup().signalBook.destinations[host.fingerprint]?.pass, token)
        XCTAssertFalse(defaults.dictionaryRepresentation().description.contains(token))
        XCTAssertFalse(defaults.dictionaryRepresentation().description.contains(card.invite))
        ConnectionRoute.apns.setEnabled(false, in: defaults)
        ConnectionRoute.icloud.setEnabled(false, in: defaults)
        XCTAssertTrue(home.canConnect(to: host.fingerprint))
        XCTAssertTrue(home.visibleTargets.contains { $0.id == host.fingerprint })
        XCTAssertFalse(home.canConnect(to: other.fingerprint))
        ConnectionRoute.signaling.setEnabled(false, in: defaults)
        XCTAssertNil(home.connect(to: host.fingerprint))
        ConnectionRoute.signaling.setEnabled(true, in: defaults)
        XCTAssertTrue(home.canConnect(to: host.fingerprint))
        try model.removeSignalDestination(host.fingerprint)
        XCTAssertFalse(home.canConnect(to: host.fingerprint))
        try model.saveSignalDestination(code: code)
        _ = await model.unregisterDevice(host.fingerprint)
        try model.savePairingCode(host.pairingCode)
        XCTAssertNil(setup().signalBook.destinations[host.fingerprint])
        XCTAssertFalse(home.canConnect(to: host.fingerprint))
    }
}
