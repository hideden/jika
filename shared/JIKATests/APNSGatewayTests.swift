import CryptoKit
import Security
import XCTest
@testable import JIKA

private final class GatewayRateLimitResponse: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let response = HTTPURLResponse(url: request.url!, statusCode: 429, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "text/html"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let html = "<html>" + String(repeating: "Rate limited. ", count: 100) + "</html>"
        client?.urlProtocol(self, didLoad: Data(html.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class GatewayAcceptedResponse: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let headers = ["apns-id": "A958AFEC-2093-4FD3-B5C5-B14210DD5986", "apns-unique-id": "delivery/log+id="]
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"accepted":true}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@MainActor
final class RegistrationTestSocket: RegistrationChannel, GuestExchangeChannel {
    let attempt: UUID
    let inbound: AsyncStream<String>
    let outbound: AsyncStream<String>.Continuation

    init(_ attempt: UUID, inbound: AsyncStream<String>, outbound: AsyncStream<String>.Continuation) {
        self.attempt = attempt
        self.inbound = inbound
        self.outbound = outbound
    }

    func send(_ value: String) async throws {
        guard case .enqueued = outbound.yield(value) else { throw APNSGatewayError.invalidResponse }
    }

    func receive() async throws -> String {
        for await message in inbound { return message }
        throw APNSGatewayError.invalidResponse
    }

    func close() { outbound.finish() }
}

extension XCTestCase {
    /// Fixtures name placeholder hosts, so no request a test builds can address a hosted gateway.
    /// The app accepts the listed ones until the test ends. Without this call the shipped list applies.
    func allowTestGateways(_ gateways: String...) throws {
#if DEBUG
        for gateway in gateways {
            APNSGateway.testEndpoints.insert(try APNSGateway.endpointURL(gateway).absoluteString)
        }
        addTeardownBlock { APNSGateway.testEndpoints.removeAll() }
#endif
    }
}

@MainActor
final class APNSGatewayTests: XCTestCase {
    let phoneToken = String(repeating: "4a", count: 32)
    let macToken = String(repeating: "b7", count: 32)
    let endpoint = "https://jika-apns.example.workers.dev"
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testLargeEdgeRateLimitPagePreservesHTTPStatusForPushAndInviteNotifications() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [GatewayRateLimitResponse.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        for path in ["/push", "/exchange/notify"] {
            var request = URLRequest(url: try XCTUnwrap(URL(string: endpoint + path)))
            request.httpMethod = "POST"
            do {
                try await APNSGateway.sendRequest(request, using: session)
                XCTFail("Expected rate limit for \(path)")
            } catch APNSGatewayError.gateway(let status, let reason) {
                XCTAssertEqual(status, 429)
                XCTAssertNil(reason)
            }
        }
    }

    private func device() throws -> PairingIdentity {
        let suite = UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { prefs.removePersistentDomain(forName: suite) }
        let keys = Curve25519.Signing.PrivateKey().rawRepresentation + Curve25519.KeyAgreement.PrivateKey().rawRepresentation
        return try PairingIdentity(keyMaterial: keys, defaults: prefs, now: { self.now })
    }

    private func pairing(gateway: String? = nil, macEnvironment: String = "sandbox") throws -> (phone: PairingIdentity, mac: PairingIdentity, toMac: APNSRoute, toPhone: APNSRoute, reply: String) {
        try allowTestGateways(endpoint)
        let phone = try device(), mac = try device()
        let first = try APNSGateway.phoneQR(identity: phone, token: phoneToken, environment: "sandbox")
        let result = try APNSGateway.acceptPhoneQR(first, identity: mac, token: macToken, environment: macEnvironment, gatewayURL: gateway ?? endpoint,
                                                  topic: macEnvironment == "production" ? APNSGateway.App.mac.rawValue : APNSGateway.macTopic)
        let reply = try XCTUnwrap(result.replyQR)
        let final = try APNSGateway.acceptMacQR(reply, identity: phone, token: phoneToken, environment: "sandbox")
        XCTAssertEqual(final.peerCode, mac.pairingCode)
        XCTAssertEqual(result.peerCode, phone.pairingCode)
        XCTAssertTrue(phone.registeredPeerFingerprints.isEmpty)
        XCTAssertTrue(mac.registeredPeerFingerprints.isEmpty)
        try phone.pair(with: final.peerCode)
        try mac.pair(with: result.peerCode)
        return (phone, mac, final.route, result.route, reply)
    }

    func testInstalledBundleIsTheLocalAPNsTopic() {
        #if os(macOS)
        XCTAssertEqual(Bundle.main.bundleIdentifier, APNSGateway.macTopic)
        #else
        XCTAssertEqual(Bundle.main.bundleIdentifier, APNSGateway.phoneTopic)
        #endif
    }

    func testDevelopmentInvitePreservesLegacyRoleAndBindsActualDeliveryTopic() throws {
        let host = try device()
        let mac = APNSGateway.App.mac, phone = APNSGateway.App.phone
        let invite = try KeyExchangeBridge.makeInvite(identity: host, token: macToken, environment: "sandbox",
                                                     gatewayURL: APNSGateway.serviceURL(for: "sandbox"), mode: .registration,
                                                     topic: mac.developmentTopic)
        let request = try KeyExchangeBridge.request(invite: invite, attempt: UUID(), op: "enroll", identity: nil, frame: "YWJj")
        let wire = try object(XCTUnwrap(request.httpBody))
        let envelope = try XCTUnwrap(wire["ticket"] as? [String: String])
        let ticket = try object(decode(XCTUnwrap(envelope["body"])))
        XCTAssertEqual(ticket["topic"] as? String, mac.rawValue) // Value expected by previously released clients.
        XCTAssertEqual(ticket["deliveryTopic"] as? String, mac.developmentTopic)
        XCTAssertEqual(invite.topic, mac.developmentTopic)
        XCTAssertEqual(request.url?.host, "jika-apns-dev.hideden.dev")
        XCTAssertNil(APNSGateway.App(topic: mac.rawValue, environment: "production", deliveryTopic: mac.developmentTopic))
        XCTAssertNil(APNSGateway.App(topic: mac.rawValue, environment: "sandbox", deliveryTopic: phone.developmentTopic))
        XCTAssertNil(APNSGateway.App(topic: phone.developmentTopic, environment: "production"))
        XCTAssertEqual(APNSGateway.App(topic: mac.rawValue, environment: "sandbox"), .mac)
    }

    func testDiagnosticDestinationMatchesOnlyTheSignedOutgoingGrant() throws {
        let pair = try pairing()
        let local = try XCTUnwrap(APNSGateway.diagnosticDestinationID(token: macToken, environment: "sandbox"))
        XCTAssertNotNil(local.range(of: "^[0-9a-f]{16}$", options: .regularExpression))
        XCTAssertEqual(APNSGateway.diagnosticDestinationID(for: pair.toMac, identity: pair.phone), local)
        XCTAssertNotEqual(APNSGateway.diagnosticDestinationID(token: macToken, environment: "production"), local)
        XCTAssertNotEqual(APNSGateway.diagnosticDestinationID(token: phoneToken, environment: "sandbox"), local)
        XCTAssertNil(APNSGateway.diagnosticDestinationID(token: "zz", environment: "sandbox"))
        XCTAssertNil(APNSGateway.diagnosticDestinationID(token: macToken, environment: "invalid"))
        XCTAssertNil(APNSGateway.diagnosticDestinationID(for: pair.toPhone, identity: pair.mac))
        XCTAssertNil(APNSGateway.diagnosticDestinationID(for: pair.toMac, identity: try device()))

        var fields = try object(JSONEncoder().encode(pair.toMac))
        var grant = try XCTUnwrap(fields["grant"] as? [String: String])
        grant["signature"] = APNSGateway.base64URL(Data(repeating: 0, count: 64))
        fields["grant"] = grant
        let tampered = try JSONDecoder().decode(APNSRoute.self, from: JSONSerialization.data(withJSONObject: fields))
        XCTAssertNil(APNSGateway.diagnosticDestinationID(for: tampered, identity: pair.phone))
    }

    func testGatewayTraceCorrelatesTheNotificationDestinationAndAppleReceipt() async throws {
        let pair = try pairing()
        let offer = try pair.phone.makeOffer(sdp: "v=0")
        let before = DebugLogStore.shared.entries.last?.id ?? 0
        let request = try APNSGateway.pushRequest(offer.token, expires: offer.deadline, route: pair.toMac, identity: pair.phone, now: now)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [GatewayAcceptedResponse.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        _ = try await APNSGateway.sendRequest(request, using: session)

        let lines = DebugLogStore.shared.entries.filter { $0.id > before }.map(\.line)
        let prepared = try XCTUnwrap(lines.first { $0.contains("push.gateway.prepared operation=offer") })
        let requestID = try XCTUnwrap(prepared.split(separator: " ").first { $0.hasPrefix("requestID=") })
        let receipt = try XCTUnwrap(lines.first { $0.contains("push.gateway.accepted \(requestID) ") })
        let destination = try XCTUnwrap(APNSGateway.diagnosticDestinationID(token: macToken, environment: "sandbox"))
        XCTAssertTrue(prepared.contains("destination=\(destination.uppercased()) topic=\(APNSGateway.macTopic) environment=sandbox"))
        XCTAssertTrue(receipt.contains("apnsID=A958AFEC-2093-4FD3-B5C5-B14210DD5986"))
        #if DEBUG
        XCTAssertTrue(receipt.contains("deliveryID=delivery/log+id="))
        #endif
        XCTAssertFalse(lines.contains { $0.contains(macToken) || $0.contains(offer.token) })
    }

    func testVerifiedOffersRequestMacBannersInBothEnvironmentsAndLimitDiagnosticsToDebugSandbox() throws {
        for (gateway, environment) in [(try APNSGateway.serviceURL(for: "sandbox"), "sandbox"), (endpoint, "sandbox"),
                                       (try APNSGateway.serviceURL(for: "production"), "production")] {
            let pair = try pairing(gateway: gateway, macEnvironment: environment)
            let offer = try pair.phone.makeOffer(sdp: "v=0")
            let request = try APNSGateway.pushRequest(offer.token, expires: offer.deadline, route: pair.toMac, identity: pair.phone, now: now)
            XCTAssertNil(request.value(forHTTPHeaderField: "Cloudflare-Workers-Version-Overrides"))
            let wire = try object(XCTUnwrap(request.httpBody))
            let signedFields = try object(decode(XCTUnwrap((wire["request"] as? [String: String])?["body"])))
            XCTAssertEqual(signedFields["presentation"] as? String, "connection-alert-v1")
            XCTAssertEqual(signedFields["senderName"] as? String, DeviceDisplayName.current)
#if DEBUG
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-JIKA-Diagnostics"), environment == "sandbox" ? "apns-delivery-v1" : nil)
#else
            XCTAssertNil(request.value(forHTTPHeaderField: "X-JIKA-Diagnostics"))
#endif
        }
    }

    func testOnlyTheHostedGatewaysAndTheExactLegacyEndpointCarryRequests() throws {
        let old = "https://jika-apns.jika-apns.workers.dev"
        let development = try APNSGateway.endpointURL(APNSGateway.serviceURL(for: "sandbox"))
        let production = try APNSGateway.endpointURL(APNSGateway.serviceURL(for: "production"))
        XCTAssertEqual(development.absoluteString, "https://jika-apns-dev.hideden.dev/push")
        XCTAssertEqual(production.absoluteString, "https://jika-apns.hideden.dev/push")
        for hosted in [development, production] {
            XCTAssertTrue(APNSGateway.isFirstParty(hosted))
            XCTAssertEqual(try APNSGateway.transportEndpoint(hosted, environment: "sandbox"), hosted)
        }
        // Routes and QR data signed by earlier versions keep this URL. Only its transport changes.
        let legacy = try APNSGateway.endpointURL(old)
        XCTAssertTrue(APNSGateway.isFirstParty(legacy))
        XCTAssertEqual(try APNSGateway.transportEndpoint(legacy, environment: "sandbox"), development)
        XCTAssertEqual(try APNSGateway.transportEndpoint(legacy, environment: "production"), production)
        for url in [old + ".example", old + ":8443", "https://jika-apns.hideden.dev.example",
                    "https://jika-apns-dev.hideden.dev:8443", "https://hideden.dev", endpoint] {
            let signed = try APNSGateway.endpointURL(url)
            XCTAssertFalse(APNSGateway.isFirstParty(signed), url)
            XCTAssertThrowsError(try APNSGateway.transportEndpoint(signed, environment: "sandbox"), url) {
                guard case APNSGatewayError.invalidURL = $0 else { return XCTFail("Expected an invalid endpoint, got \($0)") }
            }
        }
        XCTAssertThrowsError(try APNSGateway.serviceURL(for: ""))
    }

    func testPairingRepliesAndSavedRoutesNamingAnotherGatewayAreRefused() throws {
        let phone = try device(), mac = try device()
        let other = "https://gateway.example"
        func reply(gateway: String) throws -> String {
            let qr = try APNSGateway.phoneQR(identity: phone, token: phoneToken, environment: "sandbox")
            return try XCTUnwrap(APNSGateway.acceptPhoneQR(qr, identity: mac, token: macToken, environment: "sandbox",
                                                           gatewayURL: gateway).replyQR)
        }
        func assertInvalidEndpoint(_ error: Error, file: StaticString = #filePath, line: UInt = #line) {
            guard case APNSGatewayError.invalidURL = error else {
                return XCTFail("Expected an invalid endpoint, got \(error)", file: file, line: line)
            }
        }
        // The Mac's signature is valid here. Only the gateway it names is not one of ours.
        XCTAssertThrowsError(try APNSGateway.acceptMacQR(reply(gateway: other), identity: phone, token: phoneToken,
                                                         environment: "sandbox")) { assertInvalidEndpoint($0) }

        let saved = try APNSGateway.acceptMacQR(reply(gateway: "https://jika-apns.jika-apns.workers.dev"), identity: phone,
                                                token: phoneToken, environment: "sandbox").route
        XCTAssertEqual(saved.gatewayURL.absoluteString, "https://jika-apns.jika-apns.workers.dev/push")
        try phone.pair(with: mac.pairingCode)
        let offer = try phone.makeOffer(sdp: "v=0")
        let request = try APNSGateway.pushRequest(offer.token, expires: offer.deadline, route: saved, identity: phone, now: now)
        XCTAssertEqual(request.url?.absoluteString, "https://jika-apns-dev.hideden.dev/push")

        var fields = try object(JSONEncoder().encode(saved))
        fields["gatewayURL"] = other + "/push"
        let redirected = try JSONDecoder().decode(APNSRoute.self, from: JSONSerialization.data(withJSONObject: fields))
        XCTAssertEqual(redirected.gatewayURL.host, "gateway.example")
        XCTAssertThrowsError(try APNSGateway.pushRequest(offer.token, expires: offer.deadline, route: redirected,
                                                         identity: phone, now: now)) { assertInvalidEndpoint($0) }
    }

    func testBothAPNsTopicsCarrySignedRepliesToTheInitiatorsOwnEnvironment() throws {
        for topic in [APNSGateway.macTopic, APNSGateway.phoneTopic] {
            let host = try device(), client = try device()
            let invite = try KeyExchangeBridge.makeInvite(identity: host, token: macToken, environment: "production",
                                                         gatewayURL: APNSGateway.serviceURL(for: "production"), mode: .registration,
                                                         topic: APNSGateway.App.mac.rawValue)
            let attempt = UUID()
            let local = (token: phoneToken, environment: "sandbox")
            let hello = try APNSGateway.enrollmentHello(identity: client, invite: invite, attempt: attempt,
                                                        local: local, topic: topic)
            let reply = try APNSGateway.enrollmentReply(to: hello, identity: host, invite: invite, attempt: attempt,
                                                        macToken: macToken, environment: "production", bilateral: true)
            let outgoing = try APNSGateway.registeredRoute(from: reply.message, identity: client, invite: invite,
                                                          attempt: attempt, local: local)
            XCTAssertEqual(try outgoing.direction, .outgoing)
            XCTAssertEqual(try reply.route.direction, .incoming)
            try host.pair(with: client.pairingCode)
            try client.pair(with: host.pairingCode)
            let offer = try client.makeOffer(sdp: "offer")
            let offerRequest = try APNSGateway.pushRequest(offer.token, expires: offer.deadline,
                                                           route: outgoing, identity: client, now: now)
            try validate(offerRequest, owner: host, sender: client, token: macToken, topic: APNSGateway.App.mac.rawValue,
                         signal: offer.token, expiry: offer.deadline, endpoint: "https://jika-apns.hideden.dev/push",
                         environment: "production")
            XCTAssertThrowsError(try host.readOffer(offer.token, allowedFingerprints: []))
            let accepted = try host.readOffer(offer.token, allowedFingerprints: [client.fingerprint])
            let answer = try host.makeAnswer(sdp: "answer", for: accepted.id)
            let expires = Date.now.addingTimeInterval(90)
            let request = try APNSGateway.bilateralReplyRequest(answer, session: accepted.id, expires: expires,
                                                                 route: reply.route, identity: host)
            try validate(request, owner: client, sender: host, token: phoneToken, topic: topic,
                         signal: answer, expiry: expires, endpoint: "https://jika-apns-dev.hideden.dev/push",
                         environment: "sandbox")
            let wire = try object(XCTUnwrap(request.httpBody))
            let grant = try XCTUnwrap(wire["grant"] as? [String: String])
            let dest = try object(decode(XCTUnwrap(grant["body"])))
            XCTAssertEqual(dest["deliveryTopic"] as? String ?? dest["topic"] as? String, topic)
            XCTAssertEqual(dest["purpose"] as? String, "bilateral-answer")
            XCTAssertEqual(dest["macAlerts"] as? Bool, topic == APNSGateway.macTopic ? true : nil)
            XCTAssertEqual(dest["token"] as? String, phoneToken)
            let signed = try XCTUnwrap(wire["request"] as? [String: String])
            let body = try XCTUnwrap(signed["body"])
            let fields = try object(decode(body))
            XCTAssertEqual(fields["kind"] as? String, "answer")
            XCTAssertEqual(fields["presentation"] as? String, topic == APNSGateway.macTopic ? "mac-reply-alert-v1" : nil)
            XCTAssertEqual(fields["session"] as? String, accepted.id.uuidString.lowercased())
            XCTAssertEqual(fields["grant"] as? String, grant["signature"])
            XCTAssertEqual(try client.readAnswer(XCTUnwrap(fields["signal"] as? String), for: accepted.id), "answer")
            XCTAssertThrowsError(try APNSGateway.bilateralReplyRequest(answer, session: accepted.id, expires: expires,
                                                                        route: outgoing, identity: client))
            XCTAssertThrowsError(try APNSGateway.bilateralReplyRequest(answer, session: accepted.id, expires: .distantPast,
                                                                        route: reply.route, identity: host))
            try host.forgetPeer()
            XCTAssertThrowsError(try APNSGateway.bilateralReplyRequest(answer, session: accepted.id, expires: expires,
                                                                        route: reply.route, identity: host))
        }
    }

    func testLivePushSetupRequiresTheSameRegisteredSessionPeerAndDirection() throws {
        let host = try device(), caller = try device(), unrelated = try device()
        let revision = UUID()
        try host.pairByInvitation(with: caller.pairingCode, revision: revision, direction: .incoming)
        try caller.pairByInvitation(with: host.pairingCode, revision: revision, direction: .outgoing)
        let offer = try caller.makeOffer(sdp: "offer")
        _ = try host.readOffer(offer.token)
        let response = try host.makeAnswer(sdp: "answer", for: offer.id)
        _ = try caller.readAnswer(response, for: offer.id)
        let keys = try XCTUnwrap(host.verifiedSignalingKeys)
        let registration = try XCTUnwrap(host.browserDataStoreIdentifier(for: caller.fingerprint))
        let code = try host.connectedPeerCode(keys, registration: registration, outgoing: false)
        XCTAssertEqual(code, caller.pairingCode)
        XCTAssertThrowsError(try host.connectedPeerCode(keys, registration: registration, outgoing: true))
        XCTAssertThrowsError(try host.connectedPeerCode(keys, registration: UUID(), outgoing: false))
        typealias Setup = APNSGateway.ConnectedSetup
        let current = Setup(offer: offer.id, challenge: UUID(), request: UUID())
        let viewer: KeyExchangeBridge.Registration = (phoneToken, "sandbox", APNSGateway.phoneTopic)
        let receiver: KeyExchangeBridge.Registration = (macToken, "production", APNSGateway.App.mac.rawValue)
        let request = try current.seal(by: caller, to: host.pairingCode, local: viewer, repliesOnly: true)
        XCTAssertFalse(request.contains(phoneToken))
        let incoming = try current.open(request, by: host, from: code, local: receiver, hosting: true)
        XCTAssertEqual(try incoming.direction, .incoming)
        XCTAssertEqual(incoming.gatewayURL, try APNSGateway.endpointURL(APNSGateway.serviceURL(for: "sandbox")))
        let reply = try current.seal(by: host, to: code, local: receiver, repliesOnly: false)
        let outgoing = try current.open(reply, by: caller, from: host.pairingCode, local: viewer, hosting: false)
        XCTAssertEqual(try outgoing.direction, .outgoing)
        XCTAssertEqual(outgoing.gatewayURL, try APNSGateway.endpointURL(APNSGateway.serviceURL(for: "production")))
        XCTAssertTrue(outgoing.matchesLocal(token: phoneToken, environment: "sandbox"))
        for old in [Setup(offer: UUID(), challenge: current.challenge, request: current.request),
                    Setup(offer: offer.id, challenge: UUID(), request: current.request),
                    Setup(offer: offer.id, challenge: current.challenge, request: UUID())] {
            XCTAssertThrowsError(try old.open(request, by: host, from: code, local: receiver, hosting: true))
            XCTAssertThrowsError(try old.open(reply, by: caller, from: host.pairingCode, local: viewer, hosting: false))
        }
        XCTAssertThrowsError(try current.open(reply, by: caller, from: unrelated.pairingCode, local: viewer, hosting: false))
        XCTAssertThrowsError(try current.open(request, by: host, from: code, local: receiver, hosting: false))
        XCTAssertThrowsError(try current.open(request + "X", by: host, from: code, local: receiver, hosting: true))
        XCTAssertThrowsError(try current.seal(by: caller, to: host.pairingCode, local: viewer, repliesOnly: false))
        try host.forgetPeer(caller.fingerprint, announceToAccount: true)
        XCTAssertThrowsError(try host.connectedPeerCode(keys, registration: registration, outgoing: false))
        XCTAssertThrowsError(try host.pairByInvitation(with: code, revision: revision, direction: .incoming))
        try host.pairByInvitation(with: code, revision: UUID(), direction: .incoming)
        XCTAssertThrowsError(try host.connectedPeerCode(keys, registration: registration, outgoing: false))
    }

    func testEnrollmentGrantMustMatchTheInvitingHostAndRoundTripsThroughStorage() throws {
        let host = try device(), client = try device(), another = try device()
        let invite = try KeyExchangeBridge.makeInvite(identity: host, token: macToken, environment: "production",
                                                      gatewayURL: "https://jika-apns.jika-apns.workers.dev", mode: .registration, method: .code,
                                                      topic: APNSGateway.App.mac.rawValue)
        let local = (token: phoneToken, environment: "sandbox")
        let attempt = UUID()
        let hello = try APNSGateway.enrollmentHello(identity: client, invite: invite, attempt: attempt, local: local)
        let reply = try APNSGateway.enrollmentReply(to: hello, identity: host, invite: invite, attempt: attempt,
                                                    macToken: macToken, environment: "production", bilateral: true)
        let envelope = try object(Data(reply.message.utf8))
        var response = try object(decode(XCTUnwrap(envelope["body"] as? String)))
        let helloEnvelope = try object(Data(hello.utf8))
        let helloFields = try object(decode(XCTUnwrap(helloEnvelope["body"] as? String)))
        XCTAssertEqual(helloFields["supportedProtocolVersions"] as? [Int], JIKAProtocolVersion.supported)
        XCTAssertEqual(response["protocolVersion"] as? Int, JIKAProtocolVersion.current)
        let grant = try XCTUnwrap(response["grant"] as? [String: String])
        var destination = try object(decode(XCTUnwrap(grant["body"])))

        func sign(_ fields: [String: Any], purpose: APNSGateway.SignaturePurpose) throws -> [String: String] {
            let body = APNSGateway.base64URL(try JSONSerialization.data(withJSONObject: fields))
            return ["body": body, "signature": APNSGateway.base64URL(try host.signPushBody(body, purpose: purpose))]
        }
        func readRoute(owner: String?) throws -> APNSRoute {
            destination["owner"] = owner
            response["grant"] = try sign(destination, purpose: .grant)
            let signed = try sign(response, purpose: .enrollmentReply)
            let message = String(decoding: try JSONSerialization.data(withJSONObject: signed), as: UTF8.self)
            return try APNSGateway.registeredRoute(from: message, identity: client, invite: invite, attempt: attempt, local: local)
        }
        XCTAssertThrowsError(try readRoute(owner: another.apnsOwnerPublicKey))
        response["protocolVersion"] = JIKAProtocolVersion.current + 1
        XCTAssertThrowsError(try readRoute(owner: host.apnsOwnerPublicKey)) {
            XCTAssertEqual($0 as? JIKAProtocolVersion.Failure, .updateLocal)
        }
        response["protocolVersion"] = nil
        let legacy = try readRoute(owner: nil)
        try client.pair(with: host.pairingCode)
        let restored = try JSONDecoder().decode(APNSRoute.self, from: JSONEncoder().encode(legacy))
        let offer = try client.makeOffer(sdp: "v=0")
        let post = try APNSGateway.pushRequest(offer.token, expires: offer.deadline, route: restored,
                                               identity: client, now: now)
        XCTAssertEqual(post.url?.absoluteString, "https://jika-apns.hideden.dev/push")
        XCTAssertNil(post.value(forHTTPHeaderField: "X-JIKA-Diagnostics"))
    }

    func testRegistrationMessagesAreBoundToInvitationAttemptIdentityAndMode() throws {
        try allowTestGateways(endpoint)
        let mac = try device(), phone = try device(), another = try device()
        func issue() throws -> KeyExchangeInvite {
            try KeyExchangeBridge.makeInvite(identity: mac, token: macToken, environment: "sandbox",
                                             gatewayURL: endpoint, mode: .registration, guestCode: nil)
        }
        let invite = try issue(), anotherInvite = try issue()
        let local = (token: phoneToken, environment: "sandbox")
        let attempt = UUID()
        let hello = try APNSGateway.enrollmentHello(identity: phone, invite: invite, attempt: attempt, local: local)
        XCTAssertThrowsError(try KeyExchangeBridge.readInvite(invite.qr, mode: .guest))
        XCTAssertThrowsError(try APNSGateway.enrollmentReply(to: hello, identity: mac, invite: invite, attempt: UUID(),
                                                             macToken: macToken, environment: "sandbox", bilateral: true))
        XCTAssertThrowsError(try APNSGateway.enrollmentReply(to: hello, identity: mac, invite: anotherInvite, attempt: attempt,
                                                             macToken: macToken, environment: "sandbox", bilateral: true))
        let reply = try APNSGateway.enrollmentReply(to: hello, identity: mac, invite: invite, attempt: attempt,
                                                   macToken: macToken, environment: "sandbox", bilateral: true)
        XCTAssertThrowsError(try APNSGateway.registeredRoute(from: reply.message, identity: another, invite: invite, attempt: attempt, local: local))
        XCTAssertThrowsError(try APNSGateway.registeredRoute(from: reply.message, identity: phone, invite: invite, attempt: UUID(), local: local))
        XCTAssertThrowsError(try APNSGateway.registeredRoute(from: reply.message, identity: phone, invite: anotherInvite, attempt: attempt, local: local))
    }

    func testBilateralEnrollmentRequiresClientAPNsBeforeSending() async throws {
        let hostKey = try device(), clientKey = try device()
        let suite = UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let host = SessionModel(role: .mac, identityProvider: { hostKey }, cloudStore: TestCloudMailbox(),
                                cloudPreferences: prefs, pushRouteStore: TestPushRoutes())
        let phone = SessionModel(role: .phone, identityProvider: { clientKey }, cloudStore: TestCloudMailbox(),
                                 cloudPreferences: prefs, pushRouteStore: TestPushRoutes(), sendRegistrationPush: { _ in
            XCTFail("A device without a return address must not start enrollment")
        })
        host.updatePushDeviceToken(Data(repeating: 7, count: 32))
        host.issueMacRegistrationQR()
        let joined = await phone.joinMacRegistrationQR(try XCTUnwrap(host.pushPairingQR))
        XCTAssertFalse(joined)
        XCTAssertTrue(clientKey.registeredPeerFingerprints.isEmpty)
        XCTAssertNotNil(phone.registrationError)
    }

    func testBilateralQRRegistersBothPeersByPushAndIgnoresSpoofedOrLateReplies() async throws {
        try await exerciseBilateralQR(exchangeEnabled: true)
    }

    func testBilateralQRWorksWithExchangeServerAndICloudDisabled() async throws {
        try await exerciseBilateralQR(exchangeEnabled: false)
    }

    private func exerciseBilateralQR(exchangeEnabled: Bool) async throws {
        let macEnvironment = APNSGateway.macTopic == APNSGateway.App.mac.rawValue ? "production" : "sandbox"
        let inviteURL = try APNSGateway.serviceURL(for: macEnvironment) + "/exchange/notify"
        let macKey = try device(), phoneKey = try device()
        let service = "jika.tests.bilateral." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: service))
        defer { defaults.removePersistentDomain(forName: service) }
        if !exchangeEnabled {
            ConnectionRoute.signaling.setEnabled(false, in: defaults)
            ConnectionRoute.icloud.setEnabled(false, in: defaults)
        }
        let macRoutes = TestPushRoutes(), phoneRoutes = TestPushRoutes()
        weak var recipient: SessionModel?
        var replyPayload: [String: Any] = [:]
        var notice: KeyExchangeNotice?
        var submitted = 0
        let forbidSocket: SessionModel.OpenRegistration = { _, _, _ in
            XCTFail("APNs QR enrollment opened a WebSocket")
            throw CancellationError()
        }
        let mac = SessionModel(role: .mac, identityProvider: { macKey }, cloudStore: TestCloudMailbox(),
                               cloudPreferences: defaults, pushRouteStore: macRoutes, openRegistration: forbidSocket,
                               sendRegistrationPush: { request in
            submitted += 1
            XCTAssertEqual(request.url?.absoluteString, "https://jika-apns-dev.hideden.dev/push")
            let wire = try self.object(XCTUnwrap(request.httpBody))
            let grant = try self.object(self.decode(XCTUnwrap((wire["grant"] as? [String: String])?["body"])))
            XCTAssertEqual(grant["purpose"] as? String, "bilateral-answer")
            XCTAssertEqual(grant["owner"] as? String, phoneKey.apnsOwnerPublicKey)
            XCTAssertEqual(grant["sender"] as? String, macKey.apnsOwnerPublicKey)
            XCTAssertEqual(grant["token"] as? String, self.phoneToken)
            let fields = try self.object(self.decode(XCTUnwrap((wire["request"] as? [String: String])?["body"])))
            XCTAssertEqual(fields["kind"] as? String, "enrollment-reply")
            replyPayload = ["kind": try XCTUnwrap(fields["kind"]), "session": try XCTUnwrap(fields["session"]),
                            "s": try XCTUnwrap(fields["signal"])]
            let target = try XCTUnwrap(recipient)
            var invalid = replyPayload
            invalid["s"] = "AA"
            let forged = await target.receiveBilateralRegistration(invalid)
            XCTAssertFalse(forged)
            let handled = await target.receiveBilateralRegistration(replyPayload)
            XCTAssertEqual(handled, submitted == 1)
            if submitted == 1 && !handled { target.cancelKeyRegistration() }
        })
        let phone = SessionModel(role: .phone, identityProvider: { phoneKey }, cloudStore: TestCloudMailbox(),
                                 cloudPreferences: defaults, pushRouteStore: phoneRoutes, openRegistration: forbidSocket,
                                 sendRegistrationPush: { request in
            XCTAssertEqual(request.url?.absoluteString, inviteURL)
            let body = try XCTUnwrap(request.httpBody)
            let wire = try self.object(body)
            let frame = try XCTUnwrap(wire["frame"] as? String)
            let proof = try XCTUnwrap(wire["proof"] as? [String: String])
            XCTAssertNil(KeyExchangeNotice(userInfo: ["frame": frame + "A", "x": proof]))
            let info: [String: Any] = ["frame": frame, "x": proof, "aps": ["content-available": 1]]
            XCTAssertLessThanOrEqual(try JSONSerialization.data(withJSONObject: info).count, 4096)
            let delivered = try XCTUnwrap(KeyExchangeNotice(userInfo: info))
            notice = delivered
            await mac.receiveRegistrationNotice(delivered)
            if !mac.registrationComplete { throw APNSGatewayError.invalidResponse }
        })
        if !exchangeEnabled {
            XCTAssertFalse(mac.canRegisterByHandshake)
            XCTAssertFalse(phone.canRegisterByHandshake)
        }
        recipient = phone
        mac.updatePushDeviceToken(Data(repeating: 0xb7, count: 32), environment: macEnvironment)
        phone.updatePushDeviceToken(Data(repeating: 0x4a, count: 32), environment: "sandbox")
        mac.issueMacRegistrationQR()
        let joined = await phone.joinMacRegistrationQR(try XCTUnwrap(mac.pushPairingQR))
        XCTAssertTrue(joined, phone.registrationError ?? "")
        XCTAssertTrue(mac.registrationComplete, mac.registrationError ?? "")
        let toMac = try XCTUnwrap(phoneRoutes.route(for: macKey.fingerprint, direction: .outgoing))
        let toPhone = try XCTUnwrap(macRoutes.route(for: phoneKey.fingerprint, direction: .incoming))
        XCTAssertTrue(toMac.usesBilateralPush)
        XCTAssertTrue(toPhone.usesBilateralPush)
        XCTAssertTrue(toMac.matchesLocal(token: phoneToken, environment: "sandbox"))
        XCTAssertTrue(toPhone.matchesLocal(token: macToken, environment: macEnvironment))
        XCTAssertEqual(mac.registeredPeerFingerprints, [phoneKey.fingerprint])
        XCTAssertEqual(phone.registeredPeerFingerprints, [macKey.fingerprint])
        XCTAssertEqual(phone.rememberedDisplayName(for: macKey.fingerprint), DeviceDisplayName.current)
        let late = await phone.receiveBilateralRegistration(replyPayload)
        XCTAssertFalse(late)
        await mac.receiveRegistrationNotice(try XCTUnwrap(notice))
        XCTAssertEqual(submitted, 2)
        ConnectionRoute.apns.setEnabled(false, in: defaults)
        mac.connectionRoutesDidChange()
        await mac.receiveRegistrationNotice(try XCTUnwrap(notice))
        ConnectionRoute.apns.setEnabled(true, in: defaults)
        mac.connectionRoutesDidChange()
        await mac.receiveRegistrationNotice(try XCTUnwrap(notice))
        mac.updatePushDeviceToken(Data(repeating: 0xb7, count: 32), environment: macEnvironment)
        await mac.receiveRegistrationNotice(try XCTUnwrap(notice))
        XCTAssertEqual(submitted, 2)
        XCTAssertEqual(mac.registeredPeerFingerprints, [phoneKey.fingerprint])
        let offer = try phoneKey.makeOffer(sdp: "v=0")
        let received = try macKey.readOffer(offer.token)
        let answer = try macKey.makeAnswer(sdp: "v=0", for: received.id)
        let request = try APNSGateway.bilateralReplyRequest(answer, session: received.id, expires: .now.addingTimeInterval(60),
                                                           route: toPhone, identity: macKey)
        let wire = try object(XCTUnwrap(request.httpBody))
        let fields = try object(decode(XCTUnwrap((wire["request"] as? [String: String])?["body"])))
        XCTAssertEqual(fields["kind"] as? String, "answer")
        XCTAssertEqual(fields["session"] as? String, offer.id.uuidString.lowercased())
        XCTAssertEqual(try phoneKey.readAnswer(XCTUnwrap(fields["signal"] as? String), for: received.id), "v=0")
        XCTAssertThrowsError(try APNSGateway.bilateralReplyRequest(String(repeating: "a", count: 4097), session: received.id,
                                                                  expires: .now.addingTimeInterval(60), route: toPhone, identity: macKey))
    }

    private func object(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func decode(_ value: String) throws -> Data {
        let s = value.replacingOccurrences(of: "_", with: "/").replacingOccurrences(of: "-", with: "+")
        return try XCTUnwrap(Data(base64Encoded: s + String(repeating: "=", count: (4 - s.count % 4) % 4)))
    }

    private func validate(_ http: URLRequest, owner: PairingIdentity, sender: PairingIdentity,
                          token: String, topic: String, signal: String, expiry: Date, endpoint: String, environment: String) throws {
        XCTAssertEqual(http.url?.absoluteString, endpoint)
        XCTAssertEqual(http.httpMethod, "POST")
        let root = try object(XCTUnwrap(http.httpBody))
        let grant = try XCTUnwrap(root["grant"] as? [String: String])
        let request = try XCTUnwrap(root["request"] as? [String: String])
        for (envelope, signer, domain) in [(grant, owner, "jika.push.grant.v1."), (request, sender, "jika.push.request.v1.")] {
            let key = try PairingIdentity.pushVerifier(for: signer.pairingCode)
            let signed = Data((domain + (try XCTUnwrap(envelope["body"]))).utf8)
            XCTAssertTrue(try key.isValidSignature(decode(XCTUnwrap(envelope["signature"])), for: signed))
        }
        let destination = try object(decode(XCTUnwrap(grant["body"])))
        XCTAssertEqual(destination["sender"] as? String, sender.apnsOwnerPublicKey)
        XCTAssertEqual(destination["token"] as? String, token)
        XCTAssertEqual(destination["deliveryTopic"] as? String ?? destination["topic"] as? String, topic)
        XCTAssertEqual(destination["environment"] as? String, environment)
        let message = try object(decode(XCTUnwrap(request["body"])))
        XCTAssertEqual(message["signal"] as? String, signal)
        XCTAssertEqual(message["grant"] as? String, grant["signature"])
        XCTAssertEqual(message["expires"] as? Int, Int(expiry.timeIntervalSince1970))
        if topic == "dev.hideden.jika-ios" {
            XCTAssertNil(message["presentation"])
            XCTAssertNil(message["senderName"])
        }
    }

    func testPairingReplyChecksSignatureRequesterAndNotificationRegistration() throws {
        let p = try pairing()
        let fields = p.reply.split(separator: ".")
        var signature = Array(try decode(String(fields[2])))
        signature[12] ^= 64
        let broken = fields[0] + "." + fields[1] + "." + APNSGateway.base64URL(Data(signature))
        XCTAssertThrowsError(try APNSGateway.acceptMacQR(String(broken), identity: p.phone, token: phoneToken, environment: "sandbox"))
        XCTAssertThrowsError(try APNSGateway.acceptMacQR(p.reply, identity: device(), token: phoneToken, environment: "sandbox"))
        XCTAssertThrowsError(try APNSGateway.acceptMacQR(p.reply, identity: p.phone, token: macToken, environment: "sandbox"))
        XCTAssertThrowsError(try APNSGateway.acceptMacQR(p.reply, identity: p.phone, token: phoneToken, environment: "production"))
        XCTAssertTrue(p.toMac.matchesLocal(token: phoneToken, environment: "sandbox"))
        XCTAssertFalse(p.toPhone.matchesLocal(token: phoneToken, environment: "sandbox"))
    }

    func testPushRejectsExpirySizeAndRemovedPair() throws {
        let p = try pairing()
        let offer = try p.phone.makeOffer(sdp: "offer")
        XCTAssertThrowsError(try APNSGateway.pushRequest(offer.token, expires: now, route: p.toMac, identity: p.phone, now: now))
        let oversized = "PLS1." + Data(repeating: 4, count: 3200).base64EncodedString()
        XCTAssertThrowsError(try APNSGateway.pushRequest(oversized, expires: offer.deadline, route: p.toMac, identity: p.phone, now: now))
        try p.phone.forgetPeer()
        XCTAssertThrowsError(try APNSGateway.pushRequest(offer.token, expires: offer.deadline, route: p.toMac, identity: p.phone, now: now))
        XCTAssertThrowsError(try APNSGateway.endpointURL("http://gateway.test"))
        XCTAssertThrowsError(try APNSGateway.endpointURL("https://secret@gateway.test"))
    }

    func testKeychainPersistsAndReplacesRoutesAcrossStoreInstances() throws {
        let pair = try pairing()
        let service = "dev.hideden.jika.tests.apns." + UUID().uuidString
        let store = APNSRouteStore(service: service)
        let fingerprint = pair.toMac.peerFingerprint
        defer { try? store.remove(for: fingerprint) }
        XCTAssertNil(try store.route(for: fingerprint, direction: .outgoing))
        try store.save(pair.toMac)
        let reopened = APNSRouteStore(service: service)
        let saved = try XCTUnwrap(reopened.route(for: fingerprint, direction: .outgoing))
        XCTAssertEqual(saved.gatewayURL, pair.toMac.gatewayURL)
        XCTAssertTrue(saved.matchesLocal(token: phoneToken, environment: "sandbox"))
        let newToken = String(repeating: "ef", count: 32)
        let qr = try APNSGateway.phoneQR(identity: pair.phone, token: newToken, environment: "sandbox")
        let reply = try APNSGateway.acceptPhoneQR(qr, identity: pair.mac, token: macToken,
                                                  environment: "sandbox", gatewayURL: endpoint)
        let next = try APNSGateway.acceptMacQR(XCTUnwrap(reply.replyQR), identity: pair.phone,
                                                token: newToken, environment: "sandbox")
        try store.save(next.route)
        XCTAssertTrue(try XCTUnwrap(reopened.route(for: fingerprint, direction: .outgoing)).matchesLocal(token: newToken, environment: "sandbox"))
        try reopened.remove(for: fingerprint)
        XCTAssertNil(try store.route(for: fingerprint, direction: .outgoing))
    }

    func testLegacyKeychainRoutesAreReadByDestinationTopicAndRemovedWithNewGrants() throws {
        let pair = try pairing()
        let service = "dev.hideden.jika.tests.legacy." + UUID().uuidString
        let store = APNSRouteStore(service: service)
        // These two-QR grants both carry a local token hash. Earlier versions keyed items by fingerprint alone.
        for (legacy, expected, opposite) in [(pair.toMac, APNSRoute.Direction.outgoing, APNSRoute.Direction.incoming),
                                              (pair.toPhone, .incoming, .outgoing)] {
            let id = legacy.peerFingerprint
            defer { try? store.remove(for: id) }
            let item: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                kSecAttrAccount as String: id, kSecUseDataProtectionKeychain as String: true,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
                kSecValueData as String: try JSONEncoder().encode(legacy)
            ]
            XCTAssertEqual(SecItemAdd(item as CFDictionary, nil), errSecSuccess)
            XCTAssertNotNil(try store.route(for: id, direction: expected))
            XCTAssertNil(try store.route(for: id, direction: opposite))
            try store.save(legacy)
            try store.remove(for: id, direction: opposite)
            XCTAssertNotNil(try store.route(for: id, direction: expected))
            try store.remove(for: id, direction: expected)
            XCTAssertNil(try store.route(for: id, direction: expected))
        }
    }
}
