import CryptoKit
import XCTest
@testable import JIKA

@MainActor
final class HandshakeTests: XCTestCase {
    private func identity() throws -> (PairingIdentity, UserDefaults) {
        let name = "JIKA.Handshake.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: name) }
        for route in ConnectionRoute.allCases { route.setEnabled(route == .signaling, in: defaults) }
        let keys = Curve25519.Signing.PrivateKey().rawRepresentation + Curve25519.KeyAgreement.PrivateKey().rawRepresentation
        return try (PairingIdentity(keyMaterial: keys, defaults: defaults, now: Date.init), defaults)
    }

    private func issue(_ owner: PairingIdentity, _ host: String = "private.example.org",
                       now: Date = .now) throws -> HandshakeInvite {
        let card = try SignalingCard(identity: owner, endpoint: SignalingServer.endpoint(host), key: .init())
        return try HandshakeInvite.issue(identity: owner, card: card, now: now)
    }

    func testBothServersLimitUnusedInvitationsToFiveMinutes() throws {
        let (owner, _) = try identity()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        for server in [SignalingServer.officialHost, "custom.example.org"] {
            let invitation = try issue(owner, server, now: now)
            XCTAssertNoThrow(try HandshakeInvite(code: invitation.code, now: now + 299))
            XCTAssertThrowsError(try HandshakeInvite(code: invitation.code, now: now + 300)) {
                XCTAssertEqual($0 as? HandshakeIssue, .expired)
            }
            XCTAssertNotEqual(try issue(owner, server, now: now).callerKey, invitation.callerKey)
        }
    }

    func testTemporaryAuthorityExpiresAndDoesNotTrustTheQRByItself() throws {
        let (owner, _) = try identity(), (client, _) = try identity()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let invitation = try issue(owner, now: now)
        let value = try HandshakeInvite(code: invitation.code, now: now + 299)
        XCTAssertEqual(value.callerKey, invitation.callerKey)
        XCTAssertEqual(value.expires, now + 300)
        XCTAssertThrowsError(try HandshakeInvite(code: invitation.code, now: now + 300))
        XCTAssertThrowsError(try HandshakeInvite(code: invitation.code, now: now - 61))
        XCTAssertThrowsError(try HandshakeInvite(code: invitation.code + "!", now: now))
        let prefix = SignalQR.Kind.handshake.prefix
        var bytes = try APNSGateway.decodeBase64URL(String(invitation.code.dropFirst(prefix.count)))
        bytes[0] ^= 1
        XCTAssertThrowsError(try HandshakeInvite(code: prefix + SignalSocket.encode(bytes), now: now))
        XCTAssertThrowsError(try invitation.request(by: owner))
        XCTAssertTrue(owner.registeredPeerFingerprints.isEmpty)
        XCTAssertTrue(client.registeredPeerFingerprints.isEmpty)
        XCTAssertNotEqual(invitation.callerKey, try issue(owner, now: now).callerKey)
        XCTAssertThrowsError(try SignalingCard.read(invitation.code, identity: client))
    }

    func testExchangeIsBoundToBothKeysInvitationDirectionAndChallenge() throws {
        let (host, _) = try identity(), (client, _) = try identity(), (other, _) = try identity()
        let invite = try issue(host)
        let otherInvite = try HandshakeInvite.issue(identity: host, card: invite.card)
        let hello = try invite.request(by: client)
        let token = try invite.seal(.hello, proof: hello, by: client)
        XCTAssertFalse(token.contains(hello.caller))
        XCTAssertFalse(token.contains(invite.code))
        XCTAssertEqual(try invite.open(token, by: host, fromHost: false), .init(step: .hello, proof: hello))
        XCTAssertThrowsError(try invite.open(token, by: other, fromHost: false))
        XCTAssertThrowsError(try invite.open(token, by: host, fromHost: true))
        XCTAssertThrowsError(try otherInvite.open(token, by: host, fromHost: false))
        XCTAssertThrowsError(try invite.open(String(token.dropLast(4)), by: host, fromHost: false))
        XCTAssertThrowsError(try invite.seal(.hello, proof: hello, by: other))
        XCTAssertThrowsError(try invite.seal(.confirm, proof: hello, by: client))
        var bound = hello
        bound.challenge = UUID()
        let challenge = try invite.seal(.challenge, proof: bound, by: host)
        let response = try invite.open(challenge, by: client, fromHost: true)
        XCTAssertEqual(response.proof, bound)
        XCTAssertThrowsError(try invite.open(challenge, by: other, fromHost: true))
        XCTAssertThrowsError(try invite.seal(.stored, proof: bound, by: client))
        let approval = try invite.seal(.confirm, proof: response.proof, by: client)
        XCTAssertEqual(try invite.open(approval, by: host, fromHost: false).proof, bound)
        XCTAssertNotEqual(try invite.comparison(bound), try otherInvite.comparison(bound))
        bound.challenge = UUID()
        XCTAssertNotEqual(try invite.comparison(bound), try invite.comparison(response.proof))
        XCTAssertEqual(try invite.comparison(bound).split(separator: " ").count, 6)
        XCTAssertTrue(host.registeredPeerFingerprints.isEmpty)
        XCTAssertTrue(client.registeredPeerFingerprints.isEmpty)
    }

    func testOnlyConfirmedPushRegistrationCanCarryEncryptedGrants() throws {
        let (host, _) = try identity(), (client, _) = try identity(), (other, _) = try identity()
        let hostPush: KeyExchangeBridge.Registration = (String(repeating: "aa", count: 32), "sandbox", APNSGateway.macTopic)
        let phonePush: KeyExchangeBridge.Registration = (String(repeating: "cc", count: 32), "sandbox", APNSGateway.phoneTopic)
        let plain = try issue(host)
        XCTAssertThrowsError(try plain.request(by: client, wantsPush: true))
        let invite = try HandshakeInvite.issue(identity: host, card: plain.card, push: hostPush)
        let ticket = try XCTUnwrap(invite.push)
        var proof = try invite.request(by: client, wantsPush: true)
        let reply = try APNSGateway.registrationGrant(identity: client, peerCode: host.pairingCode,
                                                       local: phonePush, repliesOnly: true)
        let request = try APNSGateway.registrationGrant(identity: host, peerCode: client.pairingCode,
                                                         local: hostPush, repliesOnly: false)
        XCTAssertThrowsError(try invite.seal(.hello, proof: proof, by: client, grant: reply))
        proof.challenge = UUID()
        for step in [HandshakeInvite.Step.challenge, .pending, .readyForPush, .busy, .declined] {
            XCTAssertThrowsError(try invite.seal(step, proof: proof, by: host, grant: request))
        }
        XCTAssertThrowsError(try invite.seal(.stored, proof: proof, by: host))
        var optedOut = proof
        optedOut.wantsPush = nil
        XCTAssertNotEqual(try invite.comparison(optedOut), try invite.comparison(proof))
        XCTAssertThrowsError(try invite.seal(.readyForPush, proof: optedOut, by: host))
        XCTAssertThrowsError(try invite.seal(.confirm, proof: optedOut, by: client, grant: reply))
        XCTAssertThrowsError(try invite.seal(.stored, proof: optedOut, by: host, grant: request))
        let token = try invite.seal(.confirm, proof: proof, by: client, grant: reply)
        XCTAssertFalse(token.contains(reply.body))
        XCTAssertFalse(token.contains(phonePush.token))
        XCTAssertEqual(try invite.open(token, by: host, fromHost: false).grant, reply)
        XCTAssertThrowsError(try invite.open(token, by: other, fromHost: false))
        XCTAssertThrowsError(try plain.open(token, by: host, fromHost: false))
        let accepted = try invite.seal(.stored, proof: proof, by: host, grant: request)
        XCTAssertEqual(try invite.open(accepted, by: client, fromHost: true).grant, request)
        XCTAssertNoThrow(try APNSGateway.handshakeRoute(grant: reply, identity: host, peerCode: client.pairingCode,
                                                        invitation: ticket, local: hostPush, hosting: true))
        XCTAssertNoThrow(try APNSGateway.handshakeRoute(grant: request, identity: client, peerCode: host.pairingCode,
                                                        invitation: ticket, local: phonePush, hosting: false))
        let rotated: KeyExchangeBridge.Registration = ("beef", hostPush.environment, hostPush.topic)
        let wrongToken = try APNSGateway.registrationGrant(identity: host, peerCode: client.pairingCode,
                                                            local: rotated, repliesOnly: false)
        let wrongRole = try APNSGateway.registrationGrant(identity: host, peerCode: client.pairingCode,
                                                           local: hostPush, repliesOnly: true)
        let otherSender = try APNSGateway.registrationGrant(identity: host, peerCode: other.pairingCode,
                                                             local: hostPush, repliesOnly: false)
        for grant in [reply, wrongToken, wrongRole, otherSender] {
            XCTAssertThrowsError(try APNSGateway.handshakeRoute(grant: grant, identity: client, peerCode: host.pairingCode,
                                                                invitation: ticket, local: phonePush, hosting: false))
        }
        XCTAssertThrowsError(try APNSGateway.handshakeRoute(grant: reply, identity: host, peerCode: client.pairingCode,
                                                            invitation: ticket, local: rotated, hosting: true))
    }

    func testNoImplicitServerChangeOrContactWhenOfficialOrAllServersAreDisabled() throws {
        let (host, _) = try identity(), (client, prefs) = try identity()
        let model = SessionModel(role: .phone, identityProvider: { client }, cloudStore: TestCloudMailbox(),
                                 cloudPreferences: prefs, pushRouteStore: TestPushRoutes())
        let custom = try issue(host)
        let official = try issue(host, SignalingServer.officialHost)
        XCTAssertTrue(model.canRegisterByHandshake)
        XCTAssertFalse(model.canSetUpPush)
        XCTAssertEqual(try model.previewHandshake(official.code).card.endpoint, SignalingServer.official)
        XCTAssertThrowsError(try model.previewHandshake(custom.code))
        try model.selectExchangeServer(.custom)
        XCTAssertNil(model.signalBook.enrollmentEndpoint)
        XCTAssertThrowsError(try model.saveCustomExchangeServer(SignalingServer.official))
        XCTAssertThrowsError(try model.joinHandshake(official.code))
        try model.saveCustomExchangeServer(custom.card.endpoint)
        XCTAssertEqual(try SignalingBook.load(client).enrollmentEndpoint, custom.card.endpoint)
        let badURL = try XCTUnwrap(URL(string: "wss://another.example.org/invalid"))
        XCTAssertThrowsError(try model.saveCustomExchangeServer(badURL))
        XCTAssertThrowsError(try model.joinHandshake(custom.code, pass: "wrong"))
        XCTAssertThrowsError(try model.joinHandshake(issue(host, "other.example.org").code))
        XCTAssertEqual(try model.previewHandshake(custom.code).card, custom.card)
        XCTAssertNil(model.handshakeRegistration)
        XCTAssertTrue(client.registeredPeerFingerprints.isEmpty)
        ConnectionRoute.signaling.setEnabled(false, in: prefs)
        model.connectionRoutesDidChange()
        XCTAssertThrowsError(try model.joinHandshake(custom.code))
        XCTAssertFalse(model.canRegisterByHandshake)
        ConnectionRoute.signaling.setEnabled(true, in: prefs)
        model.connectionRoutesDidChange()
        XCTAssertFalse(model.signalBook.usesOfficial)
        XCTAssertEqual(try model.previewHandshake(custom.code).card.endpoint, custom.card.endpoint)
        try model.savePairingCode(host.pairingCode)
        XCTAssertThrowsError(try model.joinHandshake(custom.code))
        XCTAssertTrue(model.signalBook.destinations.isEmpty)
    }

    func testChangingServerOrDisablingRouteInvalidatesAnInFlightAttempt() throws {
        let (host, _) = try identity(), (phone, prefs) = try identity()
        let model = SessionModel(role: .phone, identityProvider: { phone }, cloudStore: TestCloudMailbox(),
                                 cloudPreferences: prefs, pushRouteStore: TestPushRoutes())
        let invite = try issue(host)
        try model.saveCustomExchangeServer(invite.card.endpoint)
        let first = try model.joinHandshake(invite.code)
        XCTAssertFalse(model.canStartRegistration)
        try model.saveCustomExchangeServer(SignalingServer.endpoint("changed.example.org"))
        XCTAssertNil(model.handshakeRegistration)
        XCTAssertFalse(model.isHandshakeAllowed(first))
        try model.saveCustomExchangeServer(invite.card.endpoint)
        let second = try model.joinHandshake(invite.code)
        first.cancel()
        XCTAssertTrue(model.handshakeRegistration === second)
        ConnectionRoute.signaling.setEnabled(false, in: prefs)
        model.connectionRoutesDidChange()
        XCTAssertNil(model.handshakeRegistration)
        second.confirm()
        XCTAssertTrue(phone.registeredPeerFingerprints.isEmpty)
    }

    func testHandshakeDirectionCannotReplaceAnotherRegistrationOrReverseTrust() throws {
        let (host, _) = try identity(), (other, _) = try identity()
        // A genuine offer signed by the host cannot be used to reverse the pairing.
        let (unrestrictedHost, _) = try identity()
        try unrestrictedHost.pair(with: other.pairingCode)
        let reverse = try unrestrictedHost.makeOffer(sdp: "reverse")
        try other.pair(with: unrestrictedHost.pairingCode, handshakeDirection: .outgoing)
        XCTAssertThrowsError(try other.readOffer(reverse.token))
        XCTAssertThrowsError(try other.signalPair(peer: unrestrictedHost.fingerprint, host: true))
        try host.pair(with: other.pairingCode, handshakeDirection: .incoming)
        XCTAssertThrowsError(try host.makeOffer(sdp: "reverse"))
        XCTAssertThrowsError(try host.signalPair(peer: other.fingerprint, host: false))
        let original = try XCTUnwrap(host.browserDataStoreIdentifier(for: other.fingerprint))
        try host.pair(with: other.pairingCode, handshakeDirection: .incoming)
        XCTAssertThrowsError(try host.pair(with: other.pairingCode, handshakeDirection: .outgoing))
        XCTAssertEqual(host.browserDataStoreIdentifier(for: other.fingerprint), original)
        XCTAssertEqual(try host.makeSessionIdentity().handshakeDirection(for: other.fingerprint), .incoming)
        try host.forgetPeer()
        XCTAssertNil(try host.handshakeDirection(for: other.fingerprint))
        try host.pair(with: other.pairingCode)
        XCTAssertNil(try host.handshakeDirection(for: other.fingerprint))
        XCTAssertThrowsError(try host.pair(with: other.pairingCode, handshakeDirection: .incoming))
    }
}
