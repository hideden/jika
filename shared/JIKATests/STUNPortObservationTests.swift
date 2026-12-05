import Darwin
import Foundation
import XCTest
@testable import JIKA

final class STUNPortObservationTests: XCTestCase {
    private typealias Endpoint = STUNPortObservation.Endpoint
    private let cloudflare = Endpoint(ip: "1.1.1.1", port: 3478)
    private let google = Endpoint(ip: "8.8.8.8", port: 19302)

    func testRequiresTwoStableMappingsOnSamePublicIPv4() {
        let a = Endpoint(ip: "9.9.9.9", port: 47000)
        let b = Endpoint(ip: a.ip, port: 47001)
        let c = Endpoint(ip: a.ip, port: 47002)
        let other = Endpoint(ip: "8.8.4.4", port: b.port)
        let cases: [([Endpoint?], String?)] = [
            ([a, b, a, b], a.ip), ([a, a], nil), ([a, nil], nil), ([nil], nil),
            ([a, other], nil), ([a, b, c], nil), ([a, b, a, c], nil), ([a, b, a, nil], nil)
        ]
        for (responses, expected) in cases {
            var calls: [Endpoint] = []
            let result = STUNPortObservation.compare(primary: cloudflare, secondary: google) { endpoint in
                calls.append(endpoint)
                return responses[calls.count - 1]
            }
            XCTAssertEqual(result, expected)
            XCTAssertEqual(calls, Array([cloudflare, google, cloudflare, google].prefix(responses.count)))
        }
    }

    private static let transaction = Array(UInt8(1)...12)
    private static func reply(_ transaction: [UInt8], mappedPort: UInt16) -> [UInt8] {
        let port = mappedPort ^ 0x2112
        // XOR-MAPPED-ADDRESS for 9.9.9.9
        return [1, 1, 0, 12, 0x21, 0x12, 0xa4, 0x42] + transaction +
            [0, 0x20, 0, 8, 0, 1, UInt8(port >> 8), UInt8(truncatingIfNeeded: port), 0x28, 0x1b, 0xad, 0x4b]
    }

    func testInvalidResponsesGiveNoEvidence() {
        let id = Self.transaction
        let packet = Self.reply(id, mappedPort: 60000)
        XCTAssertEqual(STUNPortObservation.mapping(packet, transaction: id), Endpoint(ip: "9.9.9.9", port: 60000))
        XCTAssertNil(STUNPortObservation.mapping(packet, transaction: Array(id.reversed())))
        for (index, value): (Int, UInt8) in [(0, 0), (3, 8), (5, 0), (21, 1), (23, 32), (25, 2), (28, 0x21 ^ 127)] {
            var invalid = packet
            invalid[index] = value
            XCTAssertNil(STUNPortObservation.mapping(invalid, transaction: id))
        }
        var duplicate = packet + packet.suffix(12)
        duplicate[3] = 24
        XCTAssertNil(STUNPortObservation.mapping(duplicate, transaction: id))
        XCTAssertNil(STUNPortObservation.mapping(Self.reply(id, mappedPort: 0), transaction: id))
    }

    func testBothSTUNServicesObserveOneSocketAndRepliesMustComeFromRequestedServer() throws {
        let cloudflare = try LoopbackServer(mappedPort: 47000)
        let google = try LoopbackServer(mappedPort: 47001)
        defer { cloudflare.stop(); google.stop() }
        let worker = STUNPortObservation.Worker()
        XCTAssertEqual(worker.probe(source: "127.0.0.1", interface: if_nametoindex("lo0"),
                                    primary: cloudflare.endpoint, secondary: google.endpoint), "9.9.9.9")
        let sources = cloudflare.requestPorts + google.requestPorts
        XCTAssertEqual(sources.count, 4)
        XCTAssertEqual(Set(sources).count, 1)
        worker.cancel()
        XCTAssertNil(worker.probe(source: "127.0.0.1", interface: if_nametoindex("lo0"),
                                  primary: cloudflare.endpoint, secondary: google.endpoint))
        XCTAssertEqual(cloudflare.requestPorts.count, 2)
    }

    func testSilentSupplementReturnsNoHintWithinProbeDeadline() throws {
        let cloudflare = try LoopbackServer(mappedPort: 47000)
        let google = try LoopbackServer(mappedPort: nil)
        defer { cloudflare.stop(); google.stop() }
        let worker = STUNPortObservation.Worker()
        let start = ContinuousClock.now
        XCTAssertNil(worker.probe(source: "127.0.0.1", interface: if_nametoindex("lo0"),
                                  primary: cloudflare.endpoint, secondary: google.endpoint))
        XCTAssertLessThan(start.duration(to: .now), .seconds(2))
        XCTAssertEqual(cloudflare.requestPorts.count, 1)
        XCTAssertEqual(google.requestPorts, cloudflare.requestPorts)
    }

    /// Respond first from the wrong UDP port with this transaction's ID, then send the actual response.
    private final class LoopbackServer: @unchecked Sendable {
        let endpoint: Endpoint
        private let reader: DispatchSourceRead
        private let lock = NSLock()
        private var ports: [UInt16] = []
        var requestPorts: [UInt16] { lock.withLock { ports } }

        init(mappedPort: UInt16?) throws {
            let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            let decoy = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            guard fd >= 0, decoy >= 0 else {
                if fd >= 0 { close(fd) }
                if decoy >= 0 { close(decoy) }
                throw POSIXError(.ENOTSOCK)
            }
            var address = Endpoint(ip: "127.0.0.1", port: 0).socketAddress
            var size = socklen_t(MemoryLayout<sockaddr_in>.size)
            let bound = withUnsafeMutableBytes(of: &address) {
                let pointer = $0.baseAddress!.assumingMemoryBound(to: sockaddr.self)
                return Darwin.bind(fd, pointer, size) == 0 && getsockname(fd, pointer, &size) == 0
            }
            guard bound else { close(fd); close(decoy); throw POSIXError(.EADDRNOTAVAIL) }
            endpoint = Endpoint(ip: "127.0.0.1", port: UInt16(bigEndian: address.sin_port))
            reader = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .global(qos: .userInitiated))
            reader.setEventHandler { [weak self] in
                var request = [UInt8](repeating: 0, count: 20)
                var peer = sockaddr_in()
                var size = socklen_t(MemoryLayout<sockaddr_in>.size)
                let count = withUnsafeMutableBytes(of: &peer) { source in
                    request.withUnsafeMutableBytes {
                        recvfrom(fd, $0.baseAddress, $0.count, MSG_DONTWAIT, source.baseAddress!.assumingMemoryBound(to: sockaddr.self), &size)
                    }
                }
                guard count == 20, let self else { return }
                self.lock.withLock { self.ports.append(UInt16(bigEndian: peer.sin_port)) }
                guard let mappedPort else { return }
                for (socket, port) in [(decoy, UInt16(20000)), (fd, mappedPort)] {
                    let response = STUNPortObservationTests.reply(Array(request.suffix(12)), mappedPort: port)
                    withUnsafeBytes(of: peer) { address in
                        _ = response.withUnsafeBytes {
                            sendto(socket, $0.baseAddress, $0.count, 0, address.baseAddress!.assumingMemoryBound(to: sockaddr.self), size)
                        }
                    }
                }
            }
            reader.setCancelHandler { close(fd); close(decoy) }
            reader.resume()
        }

        func stop() { reader.cancel() }
    }
}
