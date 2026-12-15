import Foundation
import XCTest
@testable import JIKA

@MainActor
final class ScreenMicrophoneHostTests: XCTestCase {
    private final class Output: ScreenMicrophoneOutput {
        var onFailure: (() -> Void)?
        var packets: [ScreenAudioPacket] = []
        var started = false
        var stopped = false
        var delay: Duration = .zero
        func start() async throws {
            started = true
            if delay > .zero { try await Task.sleep(for: delay) }
        }
        func enqueue(_ packet: ScreenAudioPacket) { packets.append(packet) }
        func stop() { stopped = true }
    }

    func testDeviceStartsOnlyForValidMediaAndStopsAcceptingPacketsOnTeardown() async throws {
        guard #available(macOS 14.2, *) else { throw XCTSkip("Requires Core Audio taps") }
        var ready = 0
        let output = Output()
        let host = try XCTUnwrap(ScreenMicrophoneHost.reserve(
            onReady: { ready += 1 }, onFailure: { XCTFail("Unexpected termination: \($0)") }, device: output))
        defer { host.stop() }
        host.receive(ScreenAudioPacket(sequence: 0, data: Data(count: 639)))
        await Task.yield()
        XCTAssertFalse(output.started)
        let pcm = Data(repeating: 0x44, count: 640)
        for i in 1...16 { host.receive(ScreenAudioPacket(sequence: UInt32(i), data: pcm)) }
        let deadline = ContinuousClock.now + .seconds(2)
        while !output.started && .now < deadline { await Task.yield() }
        XCTAssertTrue(output.started)
        let packet = ScreenAudioPacket(sequence: 17, data: pcm)
        host.receive(packet)
        XCTAssertEqual(ready, 1)
        XCTAssertEqual(output.packets.map { $0.sequence }, Array(6...17).map(UInt32.init))
        XCTAssertTrue(output.packets.allSatisfy { $0.data == pcm })
        XCTAssertFalse(output.stopped)
        host.stop()
        host.receive(packet)
        XCTAssertTrue(output.stopped)
        XCTAssertEqual(output.packets.count, 12)
        XCTAssertNil(output.onFailure)
    }

    func testPacketsCannotKeepHungDeviceStartupAlive() async throws {
        guard #available(macOS 14.2, *) else { throw XCTSkip("Requires Core Audio taps") }
        let output = Output()
        output.delay = .seconds(30)
        var failure: String?
        let host = try XCTUnwrap(ScreenMicrophoneHost.reserve(
            onReady: { XCTFail("A hung device must not start receiving") },
            onFailure: { failure = $0 }, device: output))
        defer { host.stop() }
        let deadline = ContinuousClock.now + .seconds(7)
        var sequence: UInt32 = 0
        while failure == nil && .now < deadline {
            host.receive(ScreenAudioPacket(sequence: sequence, data: Data(count: 640)))
            sequence += 1
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertEqual(failure, "timeout")
        host.stop()
        XCTAssertTrue(output.stopped)
        XCTAssertTrue(output.packets.isEmpty)
    }
}
