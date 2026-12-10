import CryptoKit
import XCTest
@testable import JIKA

@MainActor
final class KeyExchangeBridgeTests: XCTestCase {
    private func device() throws -> PairingIdentity {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let keys = Curve25519.Signing.PrivateKey().rawRepresentation + Curve25519.KeyAgreement.PrivateKey().rawRepresentation
        return try PairingIdentity(keyMaterial: keys, defaults: defaults, now: Date.init)
    }

    private func invite(by owner: PairingIdentity? = nil, mode: KeyExchangeMode = .registration,
                        method: KeyRegistrationMethod = .qr, environment: String = "sandbox") throws -> KeyExchangeInvite {
        try allowTestGateways("https://jika.example")
        return try KeyExchangeBridge.makeInvite(identity: owner ?? device(), token: String(repeating: "af", count: 32),
                                                environment: environment, gatewayURL: "https://jika.example",
                                                mode: mode, guestCode: mode == .guest ? "JGI2.test" : nil, method: method,
                                                topic: environment == "production" ? APNSGateway.App.mac.rawValue : APNSGateway.macTopic)
    }

    /// What the owner of an invitation could sign: the same invitation in another format or for another gateway.
    private func reissue(_ invite: KeyExchangeInvite, by owner: PairingIdentity, prefix: String, domain: String,
                         gateway: String? = nil) throws -> String {
        let issued = invite.method.prefix(for: invite.mode)
        let qrBytes = try APNSGateway.decodeBase64URL(String(invite.qr.dropFirst(issued.count)))
        var qr = try XCTUnwrap(JSONSerialization.jsonObject(with: qrBytes) as? [String: Any])
        let envelope = try XCTUnwrap(qr["ticket"] as? [String: String])
        let ticketBytes = try APNSGateway.decodeBase64URL(XCTUnwrap(envelope["body"]))
        var ticket = try XCTUnwrap(JSONSerialization.jsonObject(with: ticketBytes) as? [String: Any])
        if let gateway { qr["gateway"] = try APNSGateway.endpointURL(gateway).absoluteString }
        let signedGateway = try XCTUnwrap(qr["gateway"] as? String)
        let context = [domain, signedGateway, invite.ownerCode, invite.guestCode ?? ""].joined(separator: "\u{0}")
        ticket["context"] = APNSGateway.base64URL(Data(SHA256.hash(data: Data(context.utf8))))
        let body = APNSGateway.base64URL(try JSONSerialization.data(withJSONObject: ticket))
        qr["ticket"] = ["body": body, "signature": APNSGateway.base64URL(try owner.signPushBody(body, purpose: .exchangeTicket))]
        return prefix + APNSGateway.base64URL(try JSONSerialization.data(withJSONObject: qr))
    }

    private func assertUnreadable(_ error: Error, file: StaticString = #filePath, line: UInt = #line) {
        guard case APNSGatewayError.invalidQR = error else {
            return XCTFail("Expected an unreadable invitation, got \(error)", file: file, line: line)
        }
    }

    private func assertInvalidEndpoint(_ error: Error, file: StaticString = #filePath, line: UInt = #line) {
        guard case APNSGatewayError.invalidURL = error else {
            return XCTFail("Expected an invalid endpoint, got \(error)", file: file, line: line)
        }
    }

    func testDeliveryTrackingIsLimitedToSandboxRegistrationCodeNotifications() throws {
        let code = try invite(method: .code)
        let attempt = UUID()
        let notify = try KeyExchangeBridge.request(invite: code, attempt: attempt, op: "channel-offer", identity: nil, frame: "YWJj")
        let endpoint = try XCTUnwrap(notify.url)
        let id = UUID().uuidString
        func receipt(_ headers: [String: String]) throws -> HTTPURLResponse {
            try XCTUnwrap(HTTPURLResponse(url: endpoint, statusCode: 200, httpVersion: nil, headerFields: headers))
        }
        let response = try receipt(["apns-unique-id": id])
#if DEBUG
        XCTAssertEqual(notify.value(forHTTPHeaderField: "X-JIKA-Diagnostics"), "apns-delivery-v1")
        XCTAssertEqual(APNSGateway.deliveryID(from: response, for: notify), id)
#else
        XCTAssertNil(notify.value(forHTTPHeaderField: "X-JIKA-Diagnostics"))
        XCTAssertNil(APNSGateway.deliveryID(from: response, for: notify))
#endif
        XCTAssertNil(APNSGateway.deliveryID(from: try receipt([:]), for: notify))
        XCTAssertNil(APNSGateway.deliveryID(from: try receipt(["apns-unique-id": "not a receipt"]), for: notify))
        for (invite, op) in [(try self.invite(method: .code, environment: "production"), "channel-offer"),
                             (try self.invite(), "enroll"), (try self.invite(mode: .guest, method: .code), "channel-offer")] {
            let request = try KeyExchangeBridge.request(invite: invite, attempt: attempt, op: op, identity: nil, frame: "YWJj")
            XCTAssertNil(request.value(forHTTPHeaderField: "X-JIKA-Diagnostics"))
            XCTAssertNil(APNSGateway.deliveryID(from: response, for: request))
        }
    }

    func testGuestTicketBindsItsOwnerToTheScannedIdentityAndRejectsObsoleteRoomRequests() throws {
        let host = try device()
        let invite = try KeyExchangeBridge.makeInvite(identity: host, token: String(repeating: "af", count: 32),
                                                      environment: "production", gatewayURL: "https://jika-apns.jika-apns.workers.dev",
                                                      mode: .guest, guestCode: "JGI2.test", method: .code, topic: APNSGateway.App.mac.rawValue)
        let prefix = KeyRegistrationMethod.code.prefix(for: .guest)
        let qrBytes = try APNSGateway.decodeBase64URL(String(invite.qr.dropFirst(prefix.count)))
        var qr = try XCTUnwrap(JSONSerialization.jsonObject(with: qrBytes) as? [String: Any])
        let ticket = try XCTUnwrap(qr["ticket"] as? [String: String])
        let bytes = try APNSGateway.decodeBase64URL(XCTUnwrap(ticket["body"]))
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        XCTAssertEqual(fields["owner"] as? String, host.apnsOwnerPublicKey)
        XCTAssertEqual(fields["macAlerts"] as? Bool, true)
        XCTAssertEqual(fields["supportedProtocolVersions"] as? [Int], JIKAProtocolVersion.supported)

        func withOwner(_ key: String?) throws -> String {
            fields["owner"] = key
            let body = APNSGateway.base64URL(try JSONSerialization.data(withJSONObject: fields))
            qr["ticket"] = ["body": body, "signature": APNSGateway.base64URL(try host.signPushBody(body, purpose: .exchangeTicket))]
            return prefix + APNSGateway.base64URL(try JSONSerialization.data(withJSONObject: qr))
        }
        let otherOwner = try withOwner(device().apnsOwnerPublicKey)
        XCTAssertThrowsError(try KeyExchangeBridge.readInvite(otherOwner, mode: .guest, method: .code))
        var redirected = qr
        redirected["gateway"] = "https://jika-apns.hideden.dev/push"
        let changedQR = prefix + APNSGateway.base64URL(try JSONSerialization.data(withJSONObject: redirected))
        XCTAssertThrowsError(try KeyExchangeBridge.readInvite(changedQR, mode: .guest, method: .code))
        let notify = try KeyExchangeBridge.request(invite: invite, attempt: UUID(), op: "channel-offer", identity: nil, frame: "YWJj")
        XCTAssertEqual(notify.url?.absoluteString, "https://jika-apns.hideden.dev/exchange/notify")
        let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(notify.httpBody)) as? [String: Any])
        XCTAssertEqual(wire["ticket"] as? [String: String], ticket)
        XCTAssertThrowsError(try KeyExchangeBridge.request(invite: invite, attempt: UUID(), op: "join", identity: host))
        fields["supportedProtocolVersions"] = [JIKAProtocolVersion.current + 1]
        let future = try withOwner(host.apnsOwnerPublicKey)
        XCTAssertThrowsError(try KeyExchangeBridge.readInvite(future, mode: .guest, method: .code)) {
            XCTAssertEqual($0 as? JIKAProtocolVersion.Failure, .updateLocal)
        }
        fields["supportedProtocolVersions"] = nil
        let legacy = try withOwner(host.apnsOwnerPublicKey)
        XCTAssertNoThrow(try KeyExchangeBridge.readInvite(legacy, mode: .guest, method: .code))
    }

    func testTicketAuthenticatesFullQRIncludingGuestCodeAndGateway() throws {
        let issued = try invite(mode: .guest)
        let read = try KeyExchangeBridge.readInvite(issued.qr, mode: .guest)
        XCTAssertEqual(read.id, issued.id)
        XCTAssertEqual(read.ownerCode, issued.ownerCode)
        XCTAssertEqual(read.gatewayURL.absoluteString, "https://jika.example/push")
        XCTAssertEqual(read.guestCode, "JGI2.test")
        XCTAssertThrowsError(try KeyExchangeBridge.readInvite(issued.qr, mode: .registration))
        let body = try APNSGateway.decodeBase64URL(String(issued.qr.dropFirst(KeyExchangeMode.guest.qrPrefix.count)))
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        // The replacement gateway is accepted as a host here, so the owner's signature is what refuses it.
        try allowTestGateways("https://changed.example")
        for (key,value) in [("gateway","https://changed.example"),("guestCode","JGI2.replaced"),
                            ("seed",APNSGateway.base64URL(Curve25519.Signing.PrivateKey().rawRepresentation))] {
            var changed = fields
            changed[key] = value
            let qr = KeyExchangeMode.guest.qrPrefix + APNSGateway.base64URL(try JSONSerialization.data(withJSONObject: changed))
            XCTAssertThrowsError(try KeyExchangeBridge.readInvite(qr, mode: .guest), key) { assertUnreadable($0) }
        }
    }

    func testOnlyMatchingSignedNotificationConsumesTheInvitation() throws {
        let ticket = try invite(method: .code)
        let attempt = UUID()
        let request = try KeyExchangeBridge.request(invite: ticket, attempt: attempt, op: "channel-offer", identity: nil, frame: "YWJj")
        XCTAssertEqual(request.url?.path, "/exchange/notify")
        XCTAssertEqual(request.httpMethod, "POST")
        let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        var proof = try XCTUnwrap(wire["proof"] as? [String: String])
        let notice = try XCTUnwrap(KeyExchangeNotice(userInfo: ["x": proof, "frame":"YWJj"]))
        XCTAssertEqual(notice.attempt, attempt)
        XCTAssertTrue(ticket.accepts(notice))
        XCTAssertFalse(try invite().accepts(notice))
        XCTAssertNil(KeyExchangeNotice(userInfo: ["s":"PLS1.test"]))
        proof["signature"] = APNSGateway.base64URL(Data(repeating: 2, count: 64))
        XCTAssertFalse(ticket.accepts(try XCTUnwrap(KeyExchangeNotice(userInfo: ["x":proof, "frame":"YWJj"]))))
    }

    func testGuestCodeIsBoundToItsPurposeMethodAndExpiry() throws {
        let guestCode = try invite(mode: .guest, method: .code)
        let guestQR = try invite(mode: .guest)
        let registrationCode = try invite(mode: .registration, method: .code)
        let guestPrefix = "JIKA-GUEST1."
        let registrationPrefix = "JIKAC1."
        XCTAssertTrue(guestCode.qr.hasPrefix(guestPrefix))
        XCTAssertTrue(registrationCode.qr.hasPrefix(registrationPrefix))
        let parsed = try KeyExchangeBridge.readInvite(guestCode.qr, mode: .guest, method: .code)
        XCTAssertEqual(parsed.id, guestCode.id)
        XCTAssertEqual(parsed.guestCode, guestCode.guestCode)
        XCTAssertThrowsError(try KeyExchangeBridge.readInvite(guestCode.qr, mode: .guest, method: .code, now: parsed.expires)) {
            guard case APNSGatewayError.expired = $0 else { return XCTFail("Expected expired guest code, got \($0)") }
        }

        let guestBody = guestCode.qr.dropFirst(guestPrefix.count)
        let qrPrefix = KeyExchangeMode.guest.qrPrefix
        XCTAssertThrowsError(try KeyExchangeBridge.readInvite(guestCode.qr, mode: .registration, method: .code))
        XCTAssertThrowsError(try KeyExchangeBridge.readInvite(registrationPrefix + guestBody, mode: .registration, method: .code))
        XCTAssertThrowsError(try KeyExchangeBridge.readInvite(guestPrefix + registrationCode.qr.dropFirst(registrationPrefix.count),
                                                            mode: .guest, method: .code))
        XCTAssertThrowsError(try KeyExchangeBridge.readInvite(qrPrefix + guestBody, mode: .guest))
        XCTAssertThrowsError(try KeyExchangeBridge.readInvite(guestPrefix + guestQR.qr.dropFirst(qrPrefix.count), mode: .guest, method: .code))
    }

    func testTextInvitationCannotUseQRRouteAndApprovalsBindBothKeysAndAttempt() throws {
        let qr = try invite()
        let code = try invite(method: .code)
        XCTAssertThrowsError(try KeyExchangeBridge.readInvite(code.qr, mode: .registration))
        XCTAssertThrowsError(try KeyExchangeBridge.readInvite(qr.qr, mode: .registration, method: .code))
        XCTAssertThrowsError(try KeyExchangeBridge.readInvite("JKXR1." + code.qr.dropFirst("JIKAC1.".count), mode: .registration))
        XCTAssertThrowsError(try KeyExchangeBridge.readInvite("JIKAC1." + qr.qr.dropFirst("JKXR1.".count), mode: .registration, method: .code))
        XCTAssertThrowsError(try KeyExchangeBridge.readInvite(code.qr, mode: .guest, method: .code))
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let keys = Curve25519.Signing.PrivateKey().rawRepresentation + Curve25519.KeyAgreement.PrivateKey().rawRepresentation
        let client = try PairingIdentity(keyMaterial: keys, defaults: defaults, now: Date.init)
        let id = UUID()
        let check = try RegistrationFingerprintCheck(invite: code, attempt: id, requesterCode: client.pairingCode)
        let proof = try check.approval(by: client)
        XCTAssertNoThrow(try check.verify(proof, by: client.pairingCode))
        XCTAssertThrowsError(try check.verify(proof, by: code.ownerCode))
        let otherAttempt = try RegistrationFingerprintCheck(invite: code, attempt: UUID(), requesterCode: client.pairingCode)
        XCTAssertThrowsError(try otherAttempt.verify(proof, by: client.pairingCode))
        let otherPeer = try RegistrationFingerprintCheck(invite: code, attempt: id, requesterCode: qr.ownerCode)
        XCTAssertThrowsError(try otherPeer.verify(proof, by: client.pairingCode))

        // Both screens show 96 bits of the transcript as six groups, like registration through iCloud.
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(
            with: APNSGateway.decodeBase64URL(String(code.qr.dropFirst("JIKAC1.".count)))) as? [String: Any])
        let signature = try XCTUnwrap((fields["ticket"] as? [String: String])?["signature"])
        let transcript = ["JIKA/register/compare/v1", signature, code.id.uuidString.lowercased(), id.uuidString.lowercased(),
                          code.ownerCode, client.pairingCode].joined(separator: "\u{0}")
        let digest = Array(SHA256.hash(data: Data(transcript.utf8)).prefix(12))
        let expected = stride(from: 0, to: digest.count, by: 2).map { String(format: "%02X%02X", digest[$0], digest[$0 + 1]) }
        XCTAssertEqual(check.comparisonCode.split(separator: " ").map(String.init), expected)
        XCTAssertNotNil(check.comparisonCode.range(of: "^[0-9A-F]{4}( [0-9A-F]{4}){5}$", options: .regularExpression))
        XCTAssertNotEqual(otherAttempt.comparisonCode, check.comparisonCode)
        XCTAssertNotEqual(otherPeer.comparisonCode, check.comparisonCode)
    }

    func testInvitationNamingAnotherGatewayIsRefusedEvenWhenItsOwnerSignedIt() throws {
        let host = try device()
        let token = String(repeating: "af", count: 32)
        XCTAssertThrowsError(try KeyExchangeBridge.makeInvite(identity: host, token: token, environment: "sandbox",
                                                              gatewayURL: "https://gateway.example", mode: .registration)) {
            assertInvalidEndpoint($0)
        }
        for (mode, method, domain) in [(KeyExchangeMode.registration, KeyRegistrationMethod.qr, "JIKA/exchange/QR/v1"),
                                       (.registration, .code, "JIKA/exchange/code/v1"), (.guest, .qr, "JIKA/exchange/QR/v1"),
                                       (.guest, .code, "JIKA/exchange/guest-code/v1")] {
            // These carry a hosted gateway only as signed data. No request built here is sent.
            let hosted = try KeyExchangeBridge.makeInvite(identity: host, token: token, environment: "sandbox",
                                                          gatewayURL: APNSGateway.serviceURL(for: "sandbox"), mode: mode,
                                                          guestCode: mode == .guest ? "JGI2.test" : nil, method: method)
            let prefix = method.prefix(for: mode)
            let same = try reissue(hosted, by: host, prefix: prefix, domain: domain)
            XCTAssertEqual(try KeyExchangeBridge.readInvite(same, mode: mode, method: method).id, hosted.id)

            let elsewhere = try reissue(hosted, by: host, prefix: prefix, domain: domain, gateway: "https://gateway.example")
            XCTAssertThrowsError(try KeyExchangeBridge.readInvite(elsewhere, mode: mode, method: method), prefix) {
                assertInvalidEndpoint($0)
            }

            // Invitations signed by earlier versions name the legacy URL and are delivered by the hosted gateway.
            let legacy = try reissue(hosted, by: host, prefix: prefix, domain: domain,
                                     gateway: "https://jika-apns.jika-apns.workers.dev")
            let read = try KeyExchangeBridge.readInvite(legacy, mode: mode, method: method)
            XCTAssertEqual(read.gatewayURL.absoluteString, "https://jika-apns.jika-apns.workers.dev/push")
            let op = mode == .registration && method == .qr ? "enroll" : "channel-offer"
            let notify = try KeyExchangeBridge.request(invite: read, attempt: UUID(), op: op, identity: nil, frame: "YWJj")
            XCTAssertEqual(notify.url?.absoluteString, "https://jika-apns-dev.hideden.dev/exchange/notify")
        }
    }

    func testPushBootstrapTransfersLargeGuestFramesDirectlyAndRejectsSpoofedAnswers() async throws {
        let host = try device()
        let ticket = try KeyExchangeBridge.makeInvite(identity: host, token: String(repeating: "af", count: 32),
                                                      environment: "sandbox", gatewayURL: "https://jika-apns-dev.hideden.dev",
                                                      mode: .guest, guestCode: "JGI2.test", method: .code)
        let stun = try LoopbackSTUN()
        defer { stun.stop() }
        var hostJob: Task<KeyExchangeChannel, Error>?
        defer { hostJob?.cancel() }
        var destinations = [String]()
        func notification(_ request: URLRequest) throws -> [String: Any] {
            let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
            let proof = try XCTUnwrap(wire["proof"] as? [String: String])
            let result: [String: Any] = ["x": proof, "frame": try XCTUnwrap(wire["frame"] as? String)]
            XCTAssertLessThanOrEqual(try JSONSerialization.data(withJSONObject: result).count + 36, 4096)
            destinations.append(try XCTUnwrap(request.url?.host))
            return result
        }
        func receipt(_ request: URLRequest) throws -> HTTPURLResponse {
            try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: 200, httpVersion: nil, headerFields: nil))
        }
        let client = try await KeyExchangeBridge.openPhone(ticket, stunURL: stun.url,
            registration: (String(repeating: "ab", count: 32), "production", "dev.hideden.jika-mac"),
            submit: { request in
                let notice = try XCTUnwrap(KeyExchangeNotice(userInfo: notification(request)))
                hostJob = Task {
                    try await KeyExchangeBridge.openMac(ticket, notice: notice, identity: host, stunURL: stun.url, submit: { answer in
                        let actual = try notification(answer)
                        var forged = actual
                        var proof = try XCTUnwrap(actual["x"] as? [String: String])
                        proof["signature"] = APNSGateway.base64URL(Data(repeating: 0, count: 64))
                        forged["x"] = proof
                        XCTAssertFalse(KeyExchangeBridge.receive(forged))
                        XCTAssertTrue(KeyExchangeBridge.receive(actual))
                        XCTAssertFalse(KeyExchangeBridge.receive(actual))
                        return try receipt(answer)
                    })
                }
                return try receipt(request)
            })
        defer { client.close() }
        let job = try XCTUnwrap(hostJob)
        let server = try await job.value
        defer { server.close() }
        let largeOffer = String(repeating: "a", count: 192 * 1024)
        try await client.send(largeOffer)
        let forwarded = try await server.receive()
        XCTAssertEqual(forwarded, largeOffer)
        try await server.send("register.stored")
        let response = try await client.receive()
        XCTAssertEqual(response, "register.stored")
        XCTAssertEqual(destinations, ["jika-apns-dev.hideden.dev", "jika-apns.hideden.dev"])
    }

    func testFramesBindRoleAttemptAndSequenceWithoutDisclosingPeerKeys() throws {
        let seed = Curve25519.Signing.PrivateKey().rawRepresentation
        let attempt = UUID()
        func cipher(_ role: String, _ id: UUID = attempt) -> KeyExchangeCipher {
            KeyExchangeCipher(seed: seed, signature: "test-signed-ticket", attempt: id, role: role)
        }
        var sender = cipher("phone"), receiver = cipher("phone")
        var reflected = cipher("mac"), otherAttempt = cipher("phone", UUID())
        let first = try sender.seal("PLK1.test-public-key")
        let second = try sender.seal("commit")
        XCTAssertFalse(first.contains("PLK1"))
        XCTAssertThrowsError(try reflected.open(first))
        XCTAssertThrowsError(try otherAttempt.open(first))
        XCTAssertThrowsError(try receiver.open(second))
        XCTAssertEqual(try receiver.open(first), "PLK1.test-public-key")
        XCTAssertThrowsError(try receiver.open(first))
        XCTAssertEqual(try receiver.open(second), "commit")
    }
}
