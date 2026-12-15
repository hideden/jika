import WebKit
import XCTest
@testable import JIKA

@MainActor
final class GuestVideoBridgeTests: XCTestCase {
    private let queue = DispatchQueue(label: "dev.hideden.jika.tests.video")

    private func makeTransport() async throws -> Transport {
        let transport = Transport(videoQueue: queue)
        let deadline = ContinuousClock.now + .seconds(5)
        while transport.webView.isLoading && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        // Use the real WK message handler. Stub only the remote end of the calls.
        _ = try await transport.webView.evaluateJavaScript("""
            window.requests = 0;
            window.sent = [];
            window.jika.checkScreenScope = () => {};
            window.jika.requestGuestVideoKeyframe = () => { window.requests++; };
            window.jika.resetGuestVideo = () => { window.sent.push("reset"); };
            window.jika.sendGuestVideoPacket = (_, frame) => { window.sent.push(frame.packet); return "delivered"; };
            void 0;
            """)
        return transport
    }

    private func post(_ source: String, to transport: Transport) async throws {
        let processed = expectation(description: "WebKit messages reached the main actor")
        transport.onEvent = { if case .message("end") = $0 { processed.fulfill() } }
        defer { transport.onEvent = nil }
        let code = """
            const emit = (event, value, extra = {}) => window.webkit.messageHandlers.peerEvents.postMessage(
                {token: 0, screenID, event, value, ...extra});
            const video = (i, key = false) => emit("guestVideoPacket", btoa(String.fromCharCode(i)), {videoKeyFrame:key});
            """ + "\n" + source + "\nemit('message', 'end');"
        _ = try await transport.webView.callAsyncJavaScript(code,
            arguments: ["screenID": transport.registeredScreenID?.uuidString ?? ""], in: nil, contentWorld: .page)
        await fulfillment(of: [processed], timeout: 3)
    }

    func testAudioBypassesBlockedVideoAndFramesRemainOrdered() async throws {
        let transport = try await makeTransport()
        var frames = [UInt8]()
        let received = expectation(description: "All frames in order")
        received.expectedFulfillmentCount = 4
        transport.onGuestVideoPacket = { frames.append($0[0]); received.fulfill() }
        var audio: ScreenAudioPacket?
        transport.onScreenAudioPacket = { audio = $0 }
        queue.suspend()
        do {
            defer { queue.resume() }
            try await post("""
                video(1, true); video(2); video(3); video(4);
                emit("guestScreenAudioPacket", "/P/+", {audioRevision:0, audioSequence:7});
                """, to: transport)
            XCTAssertTrue(frames.isEmpty)
            XCTAssertEqual(audio?.sequence, 7)
            XCTAssertEqual(audio?.data, Data([0xfc, 0xff, 0xfe]))
        }
        await fulfillment(of: [received], timeout: 3)
        XCTAssertEqual(frames, [1, 2, 3, 4])
    }

    func testOverflowCoalescesRecoveryAndSkipsDependentFrames() async throws {
        let transport = try await makeTransport()
        var frames = [UInt8]()
        let recovered = expectation(description: "Resumed at new keyframe")
        transport.onGuestVideoPacket = {
            frames.append($0[0])
            if $0[0] == 102 { recovered.fulfill() }
        }
        queue.suspend()
        do {
            defer { queue.resume() }
            try await post("for (let i = 1; i <= 100; ++i) video(i, i === 1);", to: transport)
            let requests = try await transport.webView.evaluateJavaScript("window.requests")
            XCTAssertEqual(requests as? Int, 1)
            try await post("video(101, true); video(102);", to: transport)
        }
        await fulfillment(of: [recovered], timeout: 3)
        XCTAssertEqual(frames, [1, 101, 102])
    }

    func testResetRevocationDisconnectAndViewerChangesFencePendingFrames() async throws {
        let transport = try await makeTransport()
        for event in ["guestVideoReset", "guestScreenAvailable", "guestDisplayAsleep", "registeredScreenGrant",
                      "registeredScreenClosed", "disconnected", "failed", "newScreen", "replaceDecoder"] {
            let id = UUID()
            transport.registeredScreenID = id
            var frames = [UInt8]()
            let received = expectation(description: event)
            let receive: (Data) -> Void = {
                frames.append($0[0])
                if $0[0] == 3 { received.fulfill() }
            }
            transport.onGuestVideoPacket = receive
            queue.suspend()
            do {
                defer { queue.resume() }
                try await post("video(1, true); video(2);", to: transport)
                switch event {
                case "newScreen": transport.registeredScreenID = UUID()
                case "replaceDecoder":
                    transport.onGuestVideoPacket = nil
                    transport.onGuestVideoPacket = receive
                case "registeredScreenClosed": try await post("emit('registeredScreenClosed', screenID);", to: transport)
                case "guestDisplayAsleep": try await post("emit('guestDisplayAsleep', '1');", to: transport)
                case "guestScreenAvailable": try await post("emit('guestScreenAvailable', '0');", to: transport)
                default: try await post("emit('\(event)', '');", to: transport)
                }
                // Emulate the next valid keyframe after the boundary, using the same handler.
                try await post("video(3, true);", to: transport)
            }
            await fulfillment(of: [received], timeout: 3)
            XCTAssertEqual(frames, [3], event)
        }
    }

    func testResetAndCancellationWhilePreparingVideoNeverSendStaleBytes() async throws {
        let transport = try await makeTransport()
        let packet = Data(repeating: 0xab, count: GuestVideoPacket.maximumPacketBytes)
        for cancel in [false, true] {
            let started = expectation(description: "Preparing frame")
            queue.suspend()
            let send = Task { @MainActor in
                started.fulfill()
                return try await transport.sendGuestVideoPacket(packet)
            }
            do {
                defer { queue.resume() }
                await fulfillment(of: [started], timeout: 3)
                if cancel { send.cancel() } else { try await transport.resetGuestVideo() }
            }
            do {
                let result = try await send.value
                XCTAssertFalse(cancel)
                XCTAssertEqual(result, .waitingForKeyframe)
            } catch is CancellationError { XCTAssertTrue(cancel) }
        }
        let result = try await transport.sendGuestVideoPacket(Data([1, 2, 3, 4]))
        XCTAssertEqual(result, .delivered)
        let sent = try await transport.webView.evaluateJavaScript("window.sent")
        XCTAssertEqual(sent as? [String], ["reset", "AQIDBA=="])
    }
}
