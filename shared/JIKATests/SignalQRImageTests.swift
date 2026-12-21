import CoreGraphics
import CryptoKit
#if os(iOS)
import SwiftUI
#endif
import Vision
import XCTest
@testable import JIKA

final class SignalQRImageTests: XCTestCase {
    #if os(iOS)
    @MainActor
    func testCameraViewportIsSquareAndCenteredInPortraitAndLandscape() throws {
        let cases: [(Int, Int, CGFloat?)] = [(393, 700, 280), (780, 330, 240), (180, 330, 280), (393, 700, nil)]
        for (width, height, limit) in cases {
            let reader = VStack(alignment: .leading, spacing: 0) {
                SignalQRReader(kind: .keyRegistration, cameraHeight: limit) { _, _ in }
            }
            .frame(width: CGFloat(width), height: CGFloat(height), alignment: .topLeading)
            .foregroundStyle(.white)
            .background(.white)
            let image = try XCTUnwrap(ImageRenderer(content: reader).cgImage)
            let bytes = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                               bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                               bitmapInfo: CGImageAlphaInfo.none.rawValue))
            bytes.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            let pixels = try XCTUnwrap(bytes.data).assumingMemoryBound(to: UInt8.self)
            var bounds = CGRect.null
            for y in 0..<height {
                for x in 0..<width where pixels[y * width + x] < 8 {
                    bounds = bounds.union(CGRect(x: x, y: y, width: 1, height: 1))
                }
            }
            XCTAssertEqual(bounds.width, min(CGFloat(width), limit ?? .infinity), accuracy: 1)
            XCTAssertEqual(bounds.height, bounds.width, accuracy: 1)
            XCTAssertEqual(bounds.midX, CGFloat(width) / 2, accuracy: 1)
        }
    }
    #endif

    @MainActor
    func testMacRegistrationAndGuestInvitesScanAsOneQR() throws {
        try allowTestGateways("https://jika-apns.example.workers.dev")
        let owner = try identity()
        let guest = try GuestIdentity.Host()
        // A development build adds its delivery topic to the signed ticket. Its guest invite is one QR version
        // denser than the shipped app's, so it is read here with a sharper simulated camera.
        let cases = [(APNSGateway.App.mac.rawValue, 512), (APNSGateway.App.mac.developmentTopic, 640)].flatMap { topic, camera in
            [(topic, camera, KeyExchangeMode.registration, SignalQR.Kind.keyRegistration), (topic, camera, .guest, .keyGuest)]
        }
        for (topic, camera, mode, kind) in cases {
            let invite = try KeyExchangeBridge.makeInvite(identity: owner, token: String(repeating: "ab", count: 32),
                                                          environment: "sandbox", gatewayURL: "https://jika-apns.example.workers.dev",
                                                          mode: mode, guestCode: mode == .guest ? guest.invitation.token : nil,
                                                          topic: topic)
            XCTAssertEqual(try SignalQR.frames(for: invite.qr, kind: kind).count, 1, "\(topic) \(mode)")
            let code = try scan(invite.qr, kind: kind, screenPixels: 960, cameraPixels: camera)
            XCTAssertEqual(try KeyExchangeBridge.readInvite(code, mode: mode).id, invite.id)
            XCTAssertThrowsError(try KeyExchangeBridge.readInvite(code, mode: mode == .guest ? .registration : .guest))
        }
    }

    @MainActor
    func testCombinedInvitationFitsOneQRCodeAndPreservesBothSignatures() throws {
        let owner = try identity()
        let token = APNSGateway.hexToken(Curve25519.Signing.PrivateKey().publicKey.rawRepresentation)
        for url in [SignalingServer.official, try SignalingServer.endpoint("home.example.org:8443")] {
            let card = try SignalingCard(identity: owner, endpoint: url, key: .init())
            let old = try HandshakeInvite.issue(identity: owner, card: card)
            for method in [KeyRegistrationMethod.qr, .code] {
                let invitation = try HandshakeInvite.issue(identity: owner, card: card,
                    push: (token, "sandbox", APNSGateway.App.mac.developmentTopic), method: method)
                let frames = try SignalQR.frames(for: invitation.code, kind: .handshake)
                let fallback = try XCTUnwrap(invitation.push)
                XCTAssertGreaterThan(invitation.code.utf8.count, old.code.utf8.count)
                XCTAssertLessThan(invitation.code.utf8.count, fallback.qr.utf8.count)
                var registration = SignalQR.Assembler(kind: .keyRegistration)
                XCTAssertEqual(try registration.addRegistration(XCTUnwrap(frames.first)), invitation.code)
                XCTAssertEqual(frames.count, 1)
                let read = try scan(invitation.code, kind: .handshake, screenPixels: 864, cameraPixels: 512)
                let parsed = try HandshakeInvite(code: read)
                XCTAssertEqual(parsed.card, card)
                let push = try XCTUnwrap(parsed.push)
                XCTAssertEqual(push.expires, parsed.expires)
                XCTAssertEqual(push.ownerCode, parsed.owner)
                XCTAssertEqual(push.method, method)
                XCTAssertEqual(try KeyExchangeBridge.readInvite(push.qr, mode: .registration, method: method).id, fallback.id)
                XCTAssertEqual(push.supportsBilateralPush, method == .qr)
                XCTAssertEqual(push.supportsDirectChannel, method == .code)
                XCTAssertEqual(push.gatewayURL.absoluteString, "https://jika-apns-dev.hideden.dev/push")
                XCTAssertThrowsError(try HandshakeInvite(code: read, now: parsed.expires))
            }
        }
    }

    @MainActor
    func testRegistrationScannerAcceptsEitherFormatButNeverMixesInvitations() throws {
        let owner = try identity()
        let card = try SignalingCard(identity: owner, endpoint: SignalingServer.official, key: .init())
        let invitation = try HandshakeInvite.issue(identity: owner, card: card,
            push: (String(repeating: "ab", count: 256), "sandbox", APNSGateway.App.mac.developmentTopic))
        let combined = try SignalQR.frames(for: invitation.code, kind: .handshake)
        let old = try XCTUnwrap(invitation.push).qr
        let legacy = try SignalQR.frames(for: old, kind: .keyRegistration)
        XCTAssertGreaterThan(combined.count, 1)
        XCTAssertGreaterThan(legacy.count, 1)
        var scanner = SignalQR.Assembler(kind: .keyRegistration)
        let guest = SignalQR.Kind.keyGuest.prefix + "AAAA"
        XCTAssertThrowsError(try scanner.addRegistration(guest))
        XCTAssertNil(try scanner.addRegistration(XCTUnwrap(combined.first)))
        XCTAssertThrowsError(try scanner.addRegistration(XCTUnwrap(legacy.first)))
        XCTAssertEqual(try combined.dropFirst().compactMap { try scanner.addRegistration($0) }, [invitation.code])
        var second = SignalQR.Assembler(kind: .keyRegistration)
        XCTAssertEqual(try legacy.compactMap { try second.addRegistration($0) }, [old])
    }

    @MainActor
    func testHandshakeInvitationAtMacDisplayScale() throws {
        let owner = try identity()
        for url in [SignalingServer.official, try SignalingServer.endpoint("home.example.org:8443")] {
            let card = try SignalingCard(identity: owner, endpoint: url, key: .init())
            let invitation = try HandshakeInvite.issue(identity: owner, card: card)
            XCTAssertEqual(try SignalQR.frames(for: invitation.code, kind: .handshake).count, 1)
            let read = try scan(invitation.code, kind: .handshake, screenPixels: 532, cameraPixels: 420)
            XCTAssertEqual(try HandshakeInvite(code: read).card, card)
            var server = SignalQR.Assembler(kind: .signalServer)
            XCTAssertThrowsError(try server.add(read))
            var push = SignalQR.Assembler(kind: .keyRegistration)
            XCTAssertThrowsError(try push.add(read))
        }
    }

    @MainActor
    func testSignalingSettingsScanAsOneSignedQRForBothKindsOfServer() throws {
        let owner = try identity(), caller = try identity()
        try caller.pair(with: owner.pairingCode)
        for url in [SignalingServer.official, try SignalingServer.endpoint("my-signal.example.org:8443")] {
            let card = try SignalingCard(identity: owner, endpoint: url, key: .init())
            let token = try card.encode(by: owner)
            XCTAssertEqual(try SignalQR.frames(for: token, kind: .signalServer).count, 1)
            let code = try scan(token, kind: .signalServer, screenPixels: 608, cameraPixels: 420)
            XCTAssertEqual(try SignalingCard.read(code, identity: caller).card, card)
            var registration = SignalQR.Assembler(kind: .keyRegistration)
            XCTAssertThrowsError(try registration.add(code))
        }
    }

    @MainActor
    func testPushPairingQRsSurviveCameraDecodingInBothDirections() throws {
        try allowTestGateways("https://jika-apns.example.workers.dev")
        let phone = try identity()
        let mac = try identity()
        let phoneToken = String(repeating: "ab", count: 32)
        let macToken = String(repeating: "cd", count: 32)
        let phoneQR = try APNSGateway.phoneQR(identity: phone, token: phoneToken, environment: "sandbox")
        let registration = try APNSGateway.acceptPhoneQR(scan(phoneQR, kind: .pushPhone), identity: mac,
                                                          token: macToken, environment: "sandbox",
                                                          gatewayURL: "https://jika-apns.example.workers.dev")
        let reply = try XCTUnwrap(registration.replyQR)
        XCTAssertGreaterThan(try SignalQR.frames(for: reply, kind: .pushMac).count, 1)
        let result = try APNSGateway.acceptMacQR(scan(reply, kind: .pushMac), identity: phone,
                                                 token: phoneToken, environment: "sandbox")
        XCTAssertEqual(result.peerCode, mac.pairingCode)
        XCTAssertEqual(registration.peerCode, phone.pairingCode)
    }

    @MainActor
    func testVisionReadsBothAuthenticatedTransfersFromDisplayedFrames() throws {
        let phone = try identity()
        let mac = try identity()
        try phone.pair(with: mac.pairingCode)
        try mac.pair(with: phone.pairingCode)

        let candidate = "a=candidate:1 1 UDP 1000 192.0.2.1 54321 typ host\r\n"
        let offerSDP = "v=0\r\n" + String(repeating: candidate, count: 20)
        let answerSDP = offerSDP + "a=setup:active\r\n"
        let offer = try phone.makeOffer(sdp: offerSDP)
        let scannedOffer = try scan(offer.token, kind: .offer)
        let received = try mac.readOffer(scannedOffer)
        XCTAssertEqual(received.sdp, offerSDP)
        let answer = try mac.makeAnswer(sdp: answerSDP, for: received.id)
        let scannedAnswer = try scan(answer, kind: .answer)
        XCTAssertEqual(try phone.readAnswer(scannedAnswer, for: offer.id), answerSDP)
    }

    @MainActor
    func testGuestExchangeDecodesSingleFramesAtPhoneDisplayScale() throws {
        let host = try GuestIdentity.Host()
        let invitationToken = try scan(host.invitation.token, kind: .guestInvitation, screenPixels: 900, cameraPixels: 300)
        let invitation = try GuestIdentity.readInvitation(invitationToken)
        let viewer = try GuestIdentity.Viewer(invitation: invitation)
        let offerSDP = guestDescription(setup: "actpass")
        let offer = try viewer.makeOffer(sdp: offerSDP)
        let scannedOffer = try scan(offer, kind: .guestOffer, screenPixels: 900, cameraPixels: 300)
        XCTAssertEqual(try host.readOffer(scannedOffer).sdp, offerSDP)
        let answerSDP = guestDescription(setup: "active")
        let answer = try host.makeAnswer(sdp: answerSDP)
        let scannedAnswer = try scan(answer, kind: .guestAnswer, screenPixels: 900, cameraPixels: 300)
        XCTAssertEqual(try viewer.readAnswer(scannedAnswer), answerSDP)
    }

    @MainActor
    private func identity() throws -> PairingIdentity {
        let name = "JIKA.qrImageTest." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: name) }
        let key = Curve25519.Signing.PrivateKey().rawRepresentation + Curve25519.KeyAgreement.PrivateKey().rawRepresentation
        return try PairingIdentity(keyMaterial: key, defaults: defaults, now: Date.init)
    }

    private func scan(_ token: String, kind: SignalQR.Kind, screenPixels: Int? = nil, cameraPixels: Int? = nil) throws -> String {
        let frames = try SignalQR.frames(for: token, kind: kind)
        if kind.isGuest { XCTAssertEqual(frames.count, 1) }
        var assembler = SignalQR.Assembler(kind: kind)
        var received: String?
        for frame in frames.reversed() {
            let raster = try XCTUnwrap(SignalQRImage.make(frame: frame))
            let size = screenPixels ?? raster.width * 4
            let codeSize = (size / raster.width) * raster.width
            let display = try resample(raster, size: size, inset: (size - codeSize) / 2, interpolation: .none)
            let image = try cameraPixels.map { try resample(display, size: $0, interpolation: .medium) } ?? display
            let request = makeQRBarcodeRequest()
            try VNImageRequestHandler(cgImage: image).perform([request])
            let decoded = try XCTUnwrap(request.results?.first?.payloadStringValue)
            XCTAssertEqual(decoded, frame)
            received = try assembler.add(decoded)
        }
        return try XCTUnwrap(received)
    }

    private func resample(_ image: CGImage, size: Int, inset: Int = 0, interpolation: CGInterpolationQuality) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                                              bytesPerRow: size, space: CGColorSpaceCreateDeviceGray(),
                                              bitmapInfo: CGImageAlphaInfo.none.rawValue))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: size, height: size))
        context.interpolationQuality = interpolation
        context.draw(image, in: CGRect(x: inset, y: inset, width: size - 2 * inset, height: size - 2 * inset))
        return try XCTUnwrap(context.makeImage())
    }

    private func guestDescription(setup: String) -> String {
        [
            "v=0", "o=- 2754720366326789909 2 IN IP4 127.0.0.1", "s=-", "t=0 0",
            "a=group:BUNDLE 0", "a=extmap-allow-mixed", "a=msid-semantic: WMS",
            "m=application 58912 UDP/DTLS/SCTP webrtc-datachannel", "c=IN IP4 198.51.100.39",
            "a=candidate:2488283430 1 udp 2122260223 192.0.2.197 58912 typ host generation 0 network-id 1",
            "a=candidate:1120780610 1 udp 1686052607 198.51.100.39 58912 typ srflx raddr 192.0.2.197 rport 58912 generation 0 network-id 1",
            "a=candidate:76458010 1 udp 2122202367 2001:db8:19d:f0::211 58912 typ host generation 0 network-id 2",
            "a=ice-ufrag:3H82", "a=ice-pwd:dO0Xb6Tmce74iLEZMXh6Hr2w", "a=ice-options:trickle",
            "a=fingerprint:sha-256 05:F9:B2:22:4D:6D:5F:A8:A4:30:C1:EC:29:14:4A:80:64:03:DE:B6:05:FC:86:53:DB:09:E3:43:16:70:D8:69",
            "a=setup:\(setup)", "a=mid:0", "a=sctp-port:5000", "a=max-message-size:262144", ""
        ].joined(separator: "\r\n")
    }
}
