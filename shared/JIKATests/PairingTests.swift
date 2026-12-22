import CryptoKit
import Security
import WebKit
import XCTest
@testable import JIKA

final class PairingTests: XCTestCase {
    @MainActor
    func testDeviceIdentitySurvivesReload() throws {
        let service = "JIKA.test." + UUID().uuidString
        let defaults = try isolatedDefaults()
        var trustService: String?
        defer {
            SecItemDelete([kSecClass: kSecClassGenericPassword, kSecAttrService: service] as CFDictionary)
            if let trustService {
                SecItemDelete([kSecClass: kSecClassGenericPassword, kSecAttrService: trustService,
                               kSecUseDataProtectionKeychain: true] as CFDictionary)
            }
        }
        let formerPeer = try self.identity()
        let oldKeys = try XCTUnwrap(Data(base64Encoded: String(formerPeer.pairingCode.dropFirst(5))))
        defaults.set(oldKeys, forKey: "pairedPublicKeys.v1")
        let identity = try PairingIdentity(keychainService: service, defaults: defaults)
        trustService = service + ".trust." + identity.fingerprint
        XCTAssertTrue(identity.registeredPeerFingerprints.isEmpty)
        XCTAssertTrue(identity.pairingCode.hasPrefix("PLK1."))
        try identity.pair(with: formerPeer.pairingCode)
        let reopened = try PairingIdentity(keychainService: service, defaults: defaults)
        XCTAssertEqual(reopened.pairingCode, identity.pairingCode)
        XCTAssertEqual(reopened.peerFingerprint, formerPeer.fingerprint)
    }

    @MainActor
    func testOnlyMarkedDeviceKeysRetainPreviouslyProtectedRegistrations() throws {
        let protectedMarker = Data("JIKA.protectedTrust.v1".utf8)
        for marker in [nil, Data("unknown".utf8), protectedMarker] {
            let service = "JIKA.test." + UUID().uuidString
            let material = makeKeyMaterial(), defaults = try isolatedDefaults()
            let device = try PairingIdentity(keyMaterial: material, defaults: isolatedDefaults(), now: Date.init)
            let previousService = service + ".trust." + device.fingerprint
            let cleanService = service + ".trust.v2." + device.fingerprint
            let previousStore = ProtectedTrustStore(service: previousService)
            let keyQuery: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                           kSecAttrService as String: service, kSecAttrAccount as String: "device"]
            var item = keyQuery
            item[kSecValueData as String] = material
            item[kSecAttrGeneric as String] = marker
            item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            XCTAssertEqual(SecItemAdd(item as CFDictionary, nil), errSecSuccess)
            defer {
                SecItemDelete(keyQuery as CFDictionary)
                for name in [previousService, cleanService] {
                    SecItemDelete([kSecClass: kSecClassGenericPassword, kSecAttrService: name,
                                   kSecUseDataProtectionKeychain: true] as CFDictionary)
                }
            }
            let previous = try PairingIdentity(keyMaterial: material, defaults: defaults, now: Date.init, trustStore: previousStore)
            let formerPeer = try identity(), addedPeer = try identity()
            try previous.pair(with: formerPeer.pairingCode)
            let previousRegistrations = try previous.registeredPeerDataStoreIdentifiers()
            defaults.set(Data(base64Encoded: String(formerPeer.pairingCode.dropFirst(5))), forKey: "pairedPublicKeys.v1")
            let upgraded = try PairingIdentity(keychainService: service, defaults: defaults)
            XCTAssertEqual(upgraded.pairingCode, device.pairingCode)
            XCTAssertNil(defaults.object(forKey: "pairedPublicKeys.v1"))
            XCTAssertEqual(try upgraded.registeredPeerDataStoreIdentifiers(), marker == protectedMarker ? previousRegistrations : [:])

            try upgraded.pair(with: addedPeer.pairingCode)
            let registrations = try upgraded.registeredPeerDataStoreIdentifiers()
            let reopened = try PairingIdentity(keychainService: service, defaults: defaults)
            XCTAssertEqual(try reopened.registeredPeerDataStoreIdentifiers(), registrations)
            XCTAssertEqual(reopened.peerFingerprint, addedPeer.fingerprint)
        }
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
        try desktop.forgetPeer()
        XCTAssertNil(desktop.peerFingerprint)
    }

    @MainActor
    func testLegacyPreferencesAreDiscardedAndNewPeersRetainTheirSelection() throws {
        let material = makeKeyMaterial(), defaults = try isolatedDefaults()
        let initial = try PairingIdentity(keyMaterial: material, defaults: isolatedDefaults(), now: Date.init)
        let first = try identity(), second = try identity()
        try first.pair(with: initial.pairingCode)
        let previouslyUsed = try first.makeOffer(sdp: "legacy offer")
        let keys = try XCTUnwrap(Data(base64Encoded: String(first.pairingCode.dropFirst(5))))
        defaults.set(keys, forKey: "pairedPublicKeys.v1")
        defaults.set([previouslyUsed.id.uuidString: Date().addingTimeInterval(60).timeIntervalSince1970],
                     forKey: "usedOffers.v1")

        let local = try PairingIdentity(keyMaterial: material, defaults: defaults, now: Date.init)
        XCTAssertTrue(local.registeredPeerFingerprints.isEmpty)
        XCTAssertNil(local.peerFingerprint)
        XCTAssertNil(defaults.object(forKey: "pairedPublicKeys.v1"))
        XCTAssertNil(defaults.object(forKey: "usedOffers.v1"))
        XCTAssertThrowsError(try local.readOffer(previouslyUsed.token))
        XCTAssertThrowsError(try local.makeAnswer(sdp: "unknown legacy signer", for: previouslyUsed.id))

        try local.pair(with: first.pairingCode)
        XCTAssertNoThrow(try local.readOffer(previouslyUsed.token))
        try local.pair(with: second.pairingCode)
        try local.selectPeer(fingerprint: first.fingerprint)
        let reloaded = try PairingIdentity(keyMaterial: material, defaults: defaults, now: Date.init)
        XCTAssertEqual(reloaded.registeredPeerFingerprints, [first.fingerprint, second.fingerprint])
        XCTAssertEqual(reloaded.peerFingerprint, first.fingerprint)
        try reloaded.selectPeer(fingerprint: second.fingerprint)
        XCTAssertEqual(local.peerFingerprint, second.fingerprint)
    }

    @MainActor
    func testProtectedRegistryPreservesPairingAndOfferMetadataAndIgnoresRestoredDefaults() throws {
        let material = makeKeyMaterial(), defaults = try isolatedDefaults()
        let first = try identity(), second = try identity()
        let firstID = UUID(), secondID = UUID(), revision = UUID(), offerID = UUID()
        func record(_ peer: PairingIdentity, id: UUID) throws -> [String: Any] {
            ["id": id.uuidString, "pairingRevision": revision.uuidString,
             "keys": try XCTUnwrap(Data(base64Encoded: String(peer.pairingCode.dropFirst(5))))]
        }
        let firstRecord = try record(first, id: firstID), secondRecord = try record(second, id: secondID)
        let oldRegistry: [String: Any] = ["peers": [firstRecord, secondRecord], "selected": first.fingerprint]
        defaults.set(oldRegistry, forKey: "pairedPublicKeys.v2")
        defaults.set([offerID.uuidString: ["deadline": Date().addingTimeInterval(120).timeIntervalSince1970,
                                            "peer": firstRecord, "protocolVersion": 1]], forKey: "usedOffers.v2")
        let local = try PairingIdentity(keyMaterial: material, defaults: defaults, now: Date.init)
        XCTAssertNil(local.peerFingerprint)
        XCTAssertTrue(try local.registeredPeerDataStoreIdentifiers().isEmpty)
        XCTAssertThrowsError(try local.makeAnswer(sdp: "untrusted offer", for: offerID))
        XCTAssertNil(defaults.object(forKey: "pairedPublicKeys.v2"))
        XCTAssertNil(defaults.object(forKey: "usedOffers.v2"))

        try local.pair(with: first.pairingCode, pairingRevision: revision)
        try local.pair(with: second.pairingCode)
        try first.pair(with: local.pairingCode)
        let verified = try first.makeOffer(sdp: "verified offer")
        _ = try local.readOffer(verified.token)
        let confirmed = try PairingIdentity(keyMaterial: material, defaults: defaults, now: Date.init)
        XCTAssertEqual(try confirmed.registeredPeerDataStoreIdentifiers(), try local.registeredPeerDataStoreIdentifiers())
        XCTAssertNoThrow(try confirmed.makeAnswer(sdp: "verified answer", for: verified.id))
        XCTAssertThrowsError(try confirmed.makeAnswer(sdp: "untrusted offer", for: offerID))

        try local.forgetPeer(first.fingerprint, announceToAccount: true)
        defaults.set(oldRegistry, forKey: "pairedPublicKeys.v2")
        let forgedID = UUID()
        defaults.set([forgedID.uuidString: ["deadline": Date().addingTimeInterval(120).timeIntervalSince1970,
                                             "peer": secondRecord]], forKey: "usedOffers.v2")
        let reloaded = try PairingIdentity(keyMaterial: material, defaults: defaults, now: Date.init)
        XCTAssertEqual(reloaded.registeredPeerFingerprints, [second.fingerprint])
        XCTAssertEqual(reloaded.peerFingerprint, second.fingerprint)
        XCTAssertEqual(try reloaded.personalRevocations[first.fingerprint], revision)
        XCTAssertThrowsError(try reloaded.pair(with: first.pairingCode, pairingRevision: revision))
        XCTAssertThrowsError(try reloaded.makeAnswer(sdp: "removed registration", for: verified.id))
        XCTAssertThrowsError(try reloaded.makeAnswer(sdp: "unknown offer", for: forgedID))
        try reloaded.forgetPeer()
        defaults.set(oldRegistry, forKey: "pairedPublicKeys.v2")
        let empty = try PairingIdentity(keyMaterial: material, defaults: defaults, now: Date.init)
        XCTAssertTrue(empty.registeredPeerFingerprints.isEmpty)
    }

    @MainActor
    func testUnreadableProtectedRegistryDoesNotRestoreOrOverwriteTrust() throws {
        let material = makeKeyMaterial(), defaults = try isolatedDefaults()
        let store = ProtectedTrustStore.testing(defaults: defaults, namespace: "unreadable-registry")
        let existing = try identity()
        let local = try PairingIdentity(keyMaterial: material, defaults: defaults, now: Date.init, trustStore: store)
        try local.pair(with: existing.pairingCode)
        defaults.set(Data(base64Encoded: String(existing.pairingCode.dropFirst(5))), forKey: "pairedPublicKeys.v1")
        let unreadable = Data([0xff])
        _ = try store.update(account: "registeredPeers", initial: { Data() }) { _ in unreadable }
        XCTAssertEqual(local.registeredPeerFingerprints, [])
        XCTAssertThrowsError(try local.pair(with: existing.pairingCode))
        XCTAssertThrowsError(try local.forgetPeer(existing.fingerprint, announceToAccount: false))
        XCTAssertThrowsError(try PairingIdentity(keyMaterial: material, defaults: defaults, now: Date.init, trustStore: store))
        XCTAssertEqual(try store.read(account: "registeredPeers") { Data() }, unreadable)
        XCTAssertNil(defaults.object(forKey: "pairedPublicKeys.v1"))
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
        try reloaded.forgetPeer(first.fingerprint, announceToAccount: false)
        XCTAssertTrue(firstBookmarks.items.isEmpty)
        XCTAssertEqual(secondBookmarks.items, [secondItem])
        try local.pair(with: first.pairingCode)
        firstBookmarks.add(url: url, title: "Expired browser")
        XCTAssertTrue(local.browserBookmarks(for: first.fingerprint).items.isEmpty)
    }

    @MainActor
    func testSavedBrowserTabsBelongToEachRegistrationAndAreErasedWhenForgotten() throws {
        let keys = makeKeyMaterial(), defaults = try isolatedDefaults()
        let local = try PairingIdentity(keyMaterial: keys, defaults: defaults, now: Date.init)
        let first = try identity(), second = try identity()
        XCTAssertNil(local.browserTabStore(for: first.fingerprint))
        try local.pair(with: first.pairingCode)
        try local.pair(with: second.pairingCode)
        let firstStore = try XCTUnwrap(local.browserTabStore(for: first.fingerprint))
        let secondStore = try XCTUnwrap(local.browserTabStore(for: second.fingerprint))
        let page = BrowserTabSession.Page(url: URL(string: "http://localhost:80/status?view=all#ready"), title: "Status")
        let blank = BrowserTabSession.Page(url: nil, title: nil)
        let firstSession = BrowserTabSession(pages: [page, blank], selectedIndex: 0)
        let secondSession = BrowserTabSession(pages: [blank, page, blank], selectedIndex: 2)
        firstStore.save(firstSession)
        secondStore.save(secondSession)
        let reloaded = try PairingIdentity(keyMaterial: keys, defaults: defaults, now: Date.init)
        XCTAssertEqual(reloaded.browserTabStore(for: first.fingerprint)?.read(), firstSession)
        XCTAssertEqual(reloaded.browserTabStore(for: second.fingerprint)?.read(), secondSession)
        try reloaded.forgetPeer(first.fingerprint, announceToAccount: false)
        XCTAssertNil(firstStore.read())
        try reloaded.pair(with: first.pairingCode)
        XCTAssertNil(reloaded.browserTabStore(for: first.fingerprint)?.read())
        XCTAssertEqual(secondStore.read(), secondSession)
    }

    @MainActor
    func testBrowserDataStoreFollowsTheRegistrationAcrossReloadAndRemoval() async throws {
        let keys = makeKeyMaterial(), defaults = try isolatedDefaults()
        let local = try PairingIdentity(keyMaterial: keys, defaults: defaults, now: Date.init)
        let first = try identity(), second = try identity()
        let unknown = local.browserDataStoreIdentifier(for: first.fingerprint)
        XCTAssertNil(unknown)
        XCTAssertFalse(BrowserWebsiteStore.dataStore(for: unknown).isPersistent)

        try local.pair(with: first.pairingCode)
        try local.pair(with: second.pairingCode)
        let firstID = try XCTUnwrap(local.browserDataStoreIdentifier(for: first.fingerprint))
        let secondID = try XCTUnwrap(local.browserDataStoreIdentifier(for: second.fingerprint))
        XCTAssertNotEqual(firstID, secondID)
        let reloaded = try PairingIdentity(keyMaterial: keys, defaults: defaults, now: Date.init)
        XCTAssertEqual(reloaded.browserDataStoreIdentifier(for: first.fingerprint), firstID)
        XCTAssertEqual(reloaded.browserDataStoreIdentifier(for: second.fingerprint), secondID)

        let scope = BrowserTabStore(registration: firstID, defaults: defaults)
        let extra = BrowserWebsiteStore.profile(for: scope, enabled: ["A", "B"])
        XCTAssertEqual(extra, BrowserWebsiteStore.profile(for: scope, enabled: ["B", "A"]))
        XCTAssertNotEqual(extra, firstID)
        XCTAssertNotEqual(extra, BrowserWebsiteStore.profile(for: scope, enabled: ["A"]))
        // Materialize the old profile in WebKit so removal checks the data on disk as well as the registry.
        let cookie = try XCTUnwrap(HTTPCookie(properties: [
            .domain: "example.invalid", .path: "/", .name: "login", .value: "old registration",
            .expires: Date().addingTimeInterval(3600)
        ]))
        do {
            let store = BrowserWebsiteStore.dataStore(for: firstID)
            await store.httpCookieStore.setCookie(cookie)
            await BrowserWebsiteStore.dataStore(for: extra).httpCookieStore.setCookie(cookie)
            let identifiers = await WKWebsiteDataStore.allDataStoreIdentifiers
            XCTAssertTrue(identifiers.contains(firstID))
        }
        try reloaded.forgetPeer(first.fingerprint, announceToAccount: false)
        XCTAssertNil(local.browserDataStoreIdentifier(for: first.fingerprint))
        try local.pair(with: first.pairingCode)
        let newID = try XCTUnwrap(local.browserDataStoreIdentifier(for: first.fingerprint))
        XCTAssertNotEqual(firstID, newID)
        XCTAssertEqual(local.browserDataStoreIdentifier(for: second.fingerprint), secondID)
        let deadline = ContinuousClock.now + .seconds(10)
        while await WKWebsiteDataStore.allDataStoreIdentifiers.contains(where: { $0 == firstID || $0 == extra }) {
            guard ContinuousClock.now < deadline else { return XCTFail("Removed Mac still has a WebKit profile") }
            try await Task.sleep(for: .milliseconds(50))
        }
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
        try reloaded.forgetPeer()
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
        let resume = try first.makeOffer(sdp: "return", replacing: firstOffer.id)
        let handoff = try receiver.readOffer(resume.token)
        XCTAssertTrue(handoff.supportsHostStop)
        XCTAssertEqual(handoff.replacing, firstOffer.id)
        let ended = try receiver.makeConnectionRejection(id: handoff.id, deadline: handoff.deadline, reason: .endedByHost)
        XCTAssertThrowsError(try first.readAnswer(ended, for: resume.id)) {
            XCTAssertEqual($0 as? PairingIdentity.ConnectionRejectionReason, .endedByHost)
        }
    }

    @MainActor
    func testIncrementalCandidatesBindDirectionPairingOfferAndSequence() throws {
        let caller = try identity(), mac = try identity()
        try caller.pair(with: mac.pairingCode)
        try mac.pair(with: caller.pairingCode)
        let offer = try caller.makeOffer(sdp: "v=0")
        _ = try mac.readOffer(offer.token)
        let answer = try mac.makeAnswer(sdp: "v=0", for: offer.id)
        _ = try caller.readAnswer(answer, for: offer.id)
        let reader = try mac.candidateExchange(session: offer.id, peer: caller.fingerprint)
        let writer = try caller.candidateExchange(session: offer.id, peer: mac.fingerprint)
        let another = try mac.candidateExchange(session: UUID(), peer: caller.fingerprint)
        let first = try writer.seal("candidate-one"), second = try writer.seal("candidate-two")
        XCTAssertTrue(first.hasPrefix("PLI1."))
        XCTAssertFalse(first.contains("candidate-one"))
        XCTAssertThrowsError(try writer.open(first))
        XCTAssertThrowsError(try another.open(first))
        XCTAssertThrowsError(try reader.open(second))
        XCTAssertThrowsError(try reader.open(offer.token))
        XCTAssertEqual(try reader.open(first), "candidate-one")
        XCTAssertThrowsError(try reader.open(first))
        XCTAssertEqual(try reader.open(second), "candidate-two")
        XCTAssertEqual(try writer.open(reader.seal("return")), "return")
        XCTAssertThrowsError(try writer.seal(String(repeating: "a", count: 6001)))
        let late = try writer.seal("late")
        try mac.forgetPeer(caller.fingerprint, announceToAccount: false)
        try mac.pair(with: caller.pairingCode)
        XCTAssertThrowsError(try reader.open(late))
        XCTAssertThrowsError(try reader.seal("forgotten"))
    }

    @MainActor
    private func identity() throws -> PairingIdentity {
        try PairingIdentity(keyMaterial: makeKeyMaterial(), defaults: isolatedDefaults(), now: Date.init)
    }

    @MainActor
    func testTURNReplyIsBoundToTheSignedRequestAndFitsPush() throws {
        let viewer = try identity(), host = try identity()
        try viewer.pair(with: host.pairingCode)
        try host.pair(with: viewer.pairingCode)
        let previous = UUID()
        let request = try viewer.makeOffer(sdp: TURNFallback.requestBody, replacing: previous)
        let received = try host.readOffer(request.token)
        XCTAssertEqual(received.sdp, TURNFallback.requestBody)
        XCTAssertEqual(received.replacing, previous)
        XCTAssertThrowsError(try host.readOffer(request.token))
        let server = TURNServer(urls: ["turn:relay.example.org", "turns:relay.example.org:443?transport=tcp"],
                                username: "temporary", credential: "fixture-password")
        let body = try TURNFallback.reply(for: server)
        let answer = try host.makeAnswer(sdp: body, for: received.id)
        XCTAssertFalse(answer.contains(body))
        XCTAssertFalse(answer.contains(server.credential))
        XCTAssertLessThan(answer.utf8.count, 3000)
        XCTAssertThrowsError(try viewer.readAnswer(answer, for: previous))
        let response = try viewer.readAnswer(answer, for: request.id)
        XCTAssertEqual(try TURNFallback.readReply(response), .connect(server))
        XCTAssertThrowsError(try viewer.readAnswer(answer, for: request.id))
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
    func testOneRegistrationCannotExhaustTheConsumedOfferRecord() throws {
        var date = Date()
        func device(_ versions: [Int] = JIKAProtocolVersion.supported) throws -> PairingIdentity {
            try PairingIdentity(keyMaterial: makeKeyMaterial(), defaults: isolatedDefaults(), now: { date },
                                supportedProtocolVersions: versions)
        }
        let receiver = try device(), first = try device(), second = try device(), future = try device([2])
        for sender in [first, second, future] {
            try receiver.pair(with: sender.pairingCode)
            try sender.pair(with: receiver.pairingCode)
        }
        func assertOfferLimit(from sender: PairingIdentity, line: UInt = #line) throws {
            let offer = try sender.makeOffer(sdp: "excess")
            XCTAssertThrowsError(try receiver.readOffer(offer.token), line: line) {
                guard case PairingError.offerLimit = $0 else { return XCTFail("Unexpected error: \($0)", line: line) }
            }
        }

        // Version refusals are remembered without a registration and have their own allowance.
        for _ in 0..<64 {
            let offer = try future.makeOffer(sdp: "incompatible")
            XCTAssertThrowsError(try receiver.readOffer(offer.token)) {
                XCTAssertTrue($0 is PairingIdentity.ProtocolRejection)
            }
        }
        try assertOfferLimit(from: future)

        for index in 0..<128 {
            let offer = try first.makeOffer(sdp: "offer \(index)")
            XCTAssertEqual(try receiver.readOffer(offer.token).sdp, "offer \(index)")
        }
        try assertOfferLimit(from: first)
        let other = try second.makeOffer(sdp: "other device")
        XCTAssertEqual(try receiver.readOffer(other.token).sdp, "other device")
        XCTAssertNoThrow(try receiver.makeAnswer(sdp: "answer", for: other.id))

        // Expired records return the allowance.
        date = date.addingTimeInterval(301)
        let later = try first.makeOffer(sdp: "later")
        XCTAssertEqual(try receiver.readOffer(later.token).sdp, "later")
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
