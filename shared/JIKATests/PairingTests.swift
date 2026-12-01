import CryptoKit
import Security
import XCTest
@testable import JIKA

final class PairingTests: XCTestCase {
    @MainActor
    func testDeviceIdentitySurvivesReload() throws {
        let service = "JIKA.test." + UUID().uuidString
        defer {
            SecItemDelete([kSecClass: kSecClassGenericPassword, kSecAttrService: service] as CFDictionary)
        }
        let identity = try PairingIdentity(keychainService: service)
        XCTAssertTrue(identity.pairingCode.hasPrefix("PLK1."))
        XCTAssertEqual(try PairingIdentity(keychainService: service).pairingCode, identity.pairingCode)
    }

    @MainActor
    func testAuthenticatedExchangeAndReplay() throws {
        var date = Date()
        func identity() throws -> PairingIdentity {
            let name = "JIKA.test." + UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
            addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: name) }
            let material = Curve25519.Signing.PrivateKey().rawRepresentation + Curve25519.KeyAgreement.PrivateKey().rawRepresentation
            return try PairingIdentity(keyMaterial: material, defaults: defaults, now: { date })
        }
        let mobile = try identity()
        let desktop = try identity()
        XCTAssertThrowsError(try mobile.makeOffer(sdp: "sensitive candidates"))
        XCTAssertThrowsError(try mobile.pair(with: mobile.pairingCode))
        try mobile.pair(with: desktop.pairingCode)
        try desktop.pair(with: mobile.pairingCode)
        XCTAssertEqual(mobile.peerFingerprint, desktop.fingerprint)

        let offer = try mobile.makeOffer(sdp: "sensitive candidates")
        var modified = try XCTUnwrap(Data(base64Encoded: String(offer.token.dropFirst(5))))
        modified[modified.endIndex - 3] ^= 1
        XCTAssertThrowsError(try desktop.readOffer("PLS1." + modified.base64EncodedString()))
        XCTAssertThrowsError(try desktop.readOffer(offer.token, matching: UUID()))
        let received = try desktop.readOffer(offer.token, matching: offer.id)
        XCTAssertEqual(received.sdp, "sensitive candidates")
        XCTAssertThrowsError(try desktop.readOffer(offer.token))
        let answer = try desktop.makeAnswer(sdp: "remote candidates", for: received.id)
        XCTAssertThrowsError(try mobile.readAnswer(answer, for: UUID()))
        let receivedAnswer = try mobile.readAnswer(answer, for: offer.id)
        XCTAssertEqual(receivedAnswer, "remote candidates")
        XCTAssertThrowsError(try mobile.readAnswer(answer, for: offer.id))

        let expired = try mobile.makeOffer(sdp: "older session")
        date = date.addingTimeInterval(301)
        XCTAssertThrowsError(try desktop.readOffer(expired.token))
        desktop.forgetPeer()
        XCTAssertNil(desktop.peerFingerprint)
    }

    @MainActor
    func testLegacyPeerMigratesAndMultiplePeersRetainTheirSelection() throws {
        let material = makeKeyMaterial(), defaults = try isolatedDefaults()
        let local = try PairingIdentity(keyMaterial: material, defaults: defaults, now: Date.init)
        let first = try identity(), second = try identity()
        try first.pair(with: local.pairingCode)
        let previouslyUsed = try first.makeOffer(sdp: "legacy offer")
        let keys = try XCTUnwrap(Data(base64Encoded: String(first.pairingCode.dropFirst(5))))
        defaults.set(keys, forKey: "pairedPublicKeys.v1")
        defaults.set([previouslyUsed.id.uuidString: Date().addingTimeInterval(60).timeIntervalSince1970],
                     forKey: "usedOffers.v1")

        XCTAssertEqual(local.registeredPeerFingerprints, [first.fingerprint])
        XCTAssertEqual(local.peerFingerprint, first.fingerprint)
        XCTAssertNil(defaults.data(forKey: "pairedPublicKeys.v1"))
        XCTAssertThrowsError(try local.readOffer(previouslyUsed.token))
        XCTAssertThrowsError(try local.makeAnswer(sdp: "unknown legacy signer", for: previouslyUsed.id))

        try local.pair(with: second.pairingCode)
        try local.pair(with: first.pairingCode)
        let reloaded = try PairingIdentity(keyMaterial: material, defaults: defaults, now: Date.init)
        XCTAssertEqual(reloaded.registeredPeerFingerprints, [first.fingerprint, second.fingerprint])
        XCTAssertEqual(reloaded.peerFingerprint, first.fingerprint)
        try reloaded.selectPeer(fingerprint: second.fingerprint)
        XCTAssertEqual(local.peerFingerprint, second.fingerprint)
    }

    @MainActor
    func testBrowserBookmarksBelongToEachRegistrationAndSurviveRelaunch() throws {
        let keys = makeKeyMaterial(), defaults = try isolatedDefaults()
        let local = try PairingIdentity(keyMaterial: keys, defaults: defaults, now: Date.init)
        let first = try identity(), second = try identity()
        try local.pair(with: first.pairingCode)
        try local.pair(with: second.pairingCode)
        let url = try XCTUnwrap(URL(string: "http://localhost:8080/dashboard#status"))
        let firstBookmarks = local.browserBookmarks(for: first.fingerprint)
        let secondBookmarks = local.browserBookmarks(for: second.fingerprint)
        firstBookmarks.add(url: url, title: "First Mac")
        firstBookmarks.add(url: url, title: "Duplicate")
        secondBookmarks.add(url: url, title: "Second Mac")
        let firstItem = BrowserBookmark(url: url, title: "First Mac")
        let secondItem = BrowserBookmark(url: url, title: "Second Mac")
        XCTAssertEqual(firstBookmarks.items, [firstItem])
        XCTAssertEqual(secondBookmarks.items, [secondItem])

        let reloaded = try PairingIdentity(keyMaterial: keys, defaults: defaults, now: Date.init)
        let reloadedBookmarks = reloaded.browserBookmarks(for: first.fingerprint)
        XCTAssertEqual(reloadedBookmarks.items, [firstItem])
        reloadedBookmarks.remove(firstItem)
        XCTAssertTrue(firstBookmarks.items.isEmpty)
        firstBookmarks.add(url: url, title: "First Mac")
        reloaded.forgetPeer(first.fingerprint, announceToAccount: false)
        XCTAssertTrue(firstBookmarks.items.isEmpty)
        XCTAssertEqual(secondBookmarks.items, [secondItem])
        try local.pair(with: first.pairingCode)
        firstBookmarks.add(url: url, title: "Expired browser")
        XCTAssertTrue(local.browserBookmarks(for: first.fingerprint).items.isEmpty)
    }

    @MainActor
    func testOnlyVerifiedOfferSelectsPeerAndItsAnswerUsesTheRecordedKey() throws {
        let local = try identity(), first = try identity(), second = try identity(), unknown = try identity()
        for device in [first, second, unknown] { try device.pair(with: local.pairingCode) }
        try local.pair(with: first.pairingCode)
        try local.pair(with: second.pairingCode)

        let offer = try first.makeOffer(sdp: "first offer")
        let untrusted = try unknown.makeOffer(sdp: "untrusted offer")
        XCTAssertThrowsError(try local.selectPeer(fingerprint: unknown.fingerprint))
        XCTAssertThrowsError(try local.readOffer(untrusted.token))
        XCTAssertThrowsError(try local.readOffer(offer.token, matching: UUID()))
        XCTAssertThrowsError(try local.readOffer(offer.token, matching: offer.id, from: second.fingerprint))
        XCTAssertEqual(local.peerFingerprint, second.fingerprint)

        XCTAssertEqual(try local.readOffer(offer.token).sdp, "first offer")
        XCTAssertEqual(local.peerFingerprint, first.fingerprint)
        try local.selectPeer(fingerprint: second.fingerprint)
        let answer = try local.makeAnswer(sdp: "first answer", for: offer.id)
        XCTAssertEqual(try first.readAnswer(answer, for: offer.id), "first answer")
        XCTAssertThrowsError(try local.readOffer(offer.token, matching: offer.id, from: first.fingerprint))
        XCTAssertEqual(local.peerFingerprint, second.fingerprint)
    }

    @MainActor
    func testPendingAnswerKeepsItsPeerAndForgettingPreservesOtherRegistrations() throws {
        let material = makeKeyMaterial(), defaults = try isolatedDefaults()
        let local = try PairingIdentity(keyMaterial: material, defaults: defaults, now: Date.init)
        let first = try identity(), middle = try identity(), last = try identity()
        for device in [first, middle, last] {
            try local.pair(with: device.pairingCode)
            try device.pair(with: local.pairingCode)
        }
        try local.selectPeer(fingerprint: first.fingerprint)
        let outgoing = try local.makeOffer(sdp: "outgoing to first")
        _ = try first.readOffer(outgoing.token)
        let answer = try first.makeAnswer(sdp: "answer from first", for: outgoing.id)
        try local.selectPeer(fingerprint: last.fingerprint)
        XCTAssertThrowsError(try local.readAnswer(answer, for: UUID()))
        XCTAssertEqual(local.peerFingerprint, last.fingerprint)
        XCTAssertEqual(try local.readAnswer(answer, for: outgoing.id), "answer from first")
        XCTAssertEqual(local.peerFingerprint, first.fingerprint)

        let incoming = try middle.makeOffer(sdp: "offer from middle")
        _ = try local.readOffer(incoming.token)
        let pending = try local.makeOffer(sdp: "outgoing to middle")
        _ = try middle.readOffer(pending.token)
        let pendingAnswer = try middle.makeAnswer(sdp: "answer from middle", for: pending.id)
        // A second reader may revoke the key while the first holds an Answer in flight.
        let reloaded = try PairingIdentity(keyMaterial: material, defaults: defaults, now: Date.init)
        reloaded.forgetPeer()
        XCTAssertEqual(local.registeredPeerFingerprints, [first.fingerprint, last.fingerprint])
        XCTAssertEqual(local.peerFingerprint, last.fingerprint)
        XCTAssertThrowsError(try local.readAnswer(pendingAnswer, for: pending.id))
        XCTAssertThrowsError(try local.makeAnswer(sdp: "forgotten key", for: incoming.id))

        try local.pair(with: middle.pairingCode)
        try local.selectPeer(fingerprint: last.fingerprint)
        XCTAssertThrowsError(try local.readOffer(incoming.token))
        XCTAssertThrowsError(try local.makeAnswer(sdp: "old offer", for: incoming.id))
        XCTAssertThrowsError(try local.readAnswer(pendingAnswer, for: pending.id))
        XCTAssertEqual(local.peerFingerprint, last.fingerprint)
    }

    @MainActor
    func testConcurrentSessionIdentitiesPinTheirOfferDestinations() throws {
        let now = Date()
        let phone = try PairingIdentity(keyMaterial: makeKeyMaterial(), defaults: isolatedDefaults(), now: { now })
        let first = try identity(), second = try identity()
        for host in [first, second] {
            try phone.pair(with: host.pairingCode)
            try host.pair(with: phone.pairingCode)
        }

        let firstLink = phone.makeSessionIdentity(), secondLink = phone.makeSessionIdentity()
        let firstOffer = try firstLink.makeOffer(sdp: "first", to: first.fingerprint)
        let secondOffer = try secondLink.makeOffer(sdp: "second", to: second.fingerprint)
        XCTAssertEqual(firstOffer.deadline.timeIntervalSince(now), 300, accuracy: 0.001)
        XCTAssertThrowsError(try second.readOffer(firstOffer.token))
        XCTAssertThrowsError(try first.readOffer(secondOffer.token))
        XCTAssertEqual(try first.readOffer(firstOffer.token).sdp, "first")
        XCTAssertEqual(try second.readOffer(secondOffer.token).sdp, "second")

        let firstAnswer = try first.makeAnswer(sdp: "first answer", for: firstOffer.id)
        let secondAnswer = try second.makeAnswer(sdp: "second answer", for: secondOffer.id)
        XCTAssertThrowsError(try firstLink.readAnswer(secondAnswer, for: firstOffer.id, updateSelection: false))
        XCTAssertNil(firstLink.verifiedSignalingKeys)
        XCTAssertEqual(try firstLink.readAnswer(firstAnswer, for: firstOffer.id, updateSelection: false), "first answer")
        XCTAssertEqual(try secondLink.readAnswer(secondAnswer, for: secondOffer.id, updateSelection: false), "second answer")
        XCTAssertEqual(phone.peerFingerprint, second.fingerprint)
        let firstPeer = try XCTUnwrap(firstLink.verifiedSignalingKeys?.peer)
        let publicBundle = try XCTUnwrap(Data(base64Encoded: String(first.pairingCode.dropFirst(5))))
        XCTAssertEqual(firstPeer.fingerprint, first.fingerprint)
        XCTAssertEqual(firstPeer.signingKey, publicBundle.prefix(32).base64EncodedString())
        XCTAssertEqual(firstPeer.agreementKey, publicBundle.suffix(32).base64EncodedString())
        XCTAssertEqual(secondLink.verifiedSignalingKeys?.peer.fingerprint, second.fingerprint)
        XCTAssertEqual(first.verifiedSignalingKeys?.peer.fingerprint, phone.fingerprint)
    }

    @MainActor
    func testSignedConnectionRefusalTargetsTheAuthenticatedPeerAndAttempt() throws {
        let host = try identity(), first = try identity(), second = try identity()
        for viewer in [first, second] {
            try host.pair(with: viewer.pairingCode)
            try viewer.pair(with: host.pairingCode)
        }
        let firstOffer = try first.makeOffer(sdp: "first")
        let secondOffer = try second.makeOffer(sdp: "second")
        let receiver = host.makeSessionIdentity()
        XCTAssertThrowsError(try receiver.makeConnectionRejection(id: firstOffer.id, deadline: firstOffer.deadline,
                                                                  reason: .capacity))
        let verified = try receiver.readOffer(firstOffer.token)
        XCTAssertThrowsError(try receiver.makeConnectionRejection(id: verified.id,
                                                                  deadline: verified.deadline.addingTimeInterval(1),
                                                                  reason: .capacity))
        _ = try host.readOffer(secondOffer.token)
        let busy = try receiver.makeConnectionRejection(id: verified.id, deadline: verified.deadline, reason: .capacity)
        XCTAssertThrowsError(try second.readAnswer(busy, for: secondOffer.id))

        var modified = try XCTUnwrap(Data(base64Encoded: String(busy.dropFirst(5))))
        modified[modified.index(before: modified.endIndex)] ^= 1
        XCTAssertThrowsError(try first.readAnswer("PLS1." + modified.base64EncodedString(), for: firstOffer.id))
        XCTAssertThrowsError(try first.readAnswer(busy, for: firstOffer.id)) {
            XCTAssertEqual($0 as? PairingIdentity.ConnectionRejectionReason, .capacity)
        }
        XCTAssertThrowsError(try first.readAnswer(busy, for: firstOffer.id)) {
            XCTAssertTrue($0 is PairingError)
        }

        let duplicate = try host.makeConnectionRejection(id: secondOffer.id, deadline: secondOffer.deadline,
                                                         reason: .alreadyConnected)
        XCTAssertThrowsError(try second.readAnswer(duplicate, for: secondOffer.id)) {
            XCTAssertEqual($0 as? PairingIdentity.ConnectionRejectionReason, .alreadyConnected)
        }
    }

    @MainActor
    private func identity() throws -> PairingIdentity {
        try PairingIdentity(keyMaterial: makeKeyMaterial(), defaults: isolatedDefaults(), now: Date.init)
    }

    @MainActor
    func testIncompatibleOfferReturnsAuthenticatedRejectionWithTheOppositeUpdateHint() throws {
        let current = try identity()
        let future = try PairingIdentity(keyMaterial: makeKeyMaterial(), defaults: isolatedDefaults(), now: Date.init,
                                         supportedProtocolVersions: [2])
        try current.pair(with: future.pairingCode)
        try future.pair(with: current.pairingCode)
        for (sender, receiver, receiverHint) in [(current, future, JIKAProtocolVersion.Failure.updatePeer),
                                                 (future, current, .updateLocal)] {
            let attempt = sender.makeSessionIdentity()
            let offer = try attempt.makeOffer(sdp: "offer")
            let expectedSenderHint: JIKAProtocolVersion.Failure = receiverHint == .updateLocal ? .updatePeer : .updateLocal
            do {
                _ = try receiver.readOffer(offer.token)
                XCTFail("A disjoint offer must be refused")
            } catch let rejection as PairingIdentity.ProtocolRejection {
                XCTAssertEqual(rejection.reason, receiverHint)
                XCTAssertEqual(rejection.id, offer.id)
                XCTAssertEqual(rejection.fingerprint, sender.fingerprint)
                XCTAssertThrowsError(try receiver.readOffer(offer.token)) { XCTAssertTrue($0 is PairingError) }
                XCTAssertThrowsError(try receiver.makeAnswer(sdp: "answer", for: offer.id))
                XCTAssertThrowsError(try attempt.readAnswer(rejection.token, for: UUID()))
                XCTAssertThrowsError(try attempt.readAnswer(rejection.token, for: offer.id)) {
                    XCTAssertEqual($0 as? JIKAProtocolVersion.Failure, expectedSenderHint)
                }
                XCTAssertThrowsError(try attempt.readAnswer(rejection.token, for: offer.id)) { XCTAssertTrue($0 is PairingError) }
            }
        }
    }

    @MainActor
    func testACompatibleOfferKeepsItsSelectedVersionAcrossAnIdentityReload() throws {
        let sender = try PairingIdentity(keyMaterial: makeKeyMaterial(), defaults: isolatedDefaults(), now: Date.init,
                                         supportedProtocolVersions: [1, 2, 4])
        let keys = makeKeyMaterial(), prefs = try isolatedDefaults()
        let receiver = try PairingIdentity(keyMaterial: keys, defaults: prefs, now: Date.init, supportedProtocolVersions: [2, 1, 3])
        try receiver.pair(with: sender.pairingCode)
        try sender.pair(with: receiver.pairingCode)
        let offer = try sender.makeOffer(sdp: "offer")
        XCTAssertEqual(try receiver.readOffer(offer.token).sdp, "offer")
        // After relaunch, only the highest common version remains enabled.
        let reloaded = try PairingIdentity(keyMaterial: keys, defaults: prefs, now: Date.init, supportedProtocolVersions: [2])
        let answer = try reloaded.makeAnswer(sdp: "answer", for: offer.id)
        XCTAssertEqual(try sender.readAnswer(answer, for: offer.id), "answer")
    }

    private func makeKeyMaterial() -> Data {
        Curve25519.Signing.PrivateKey().rawRepresentation + Curve25519.KeyAgreement.PrivateKey().rawRepresentation
    }

    private func isolatedDefaults() throws -> UserDefaults {
        let name = "JIKA.test." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: name) }
        return defaults
    }
}
