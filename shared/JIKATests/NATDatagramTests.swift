import Darwin
import XCTest
@testable import JIKA

/// No DNS, local network access, public probes or router requests. Two
/// loopback ports represent a server answering on the primary/alternate port.
final class NATDatagramTests: XCTestCase {
    private typealias Endpoint = STUNBinding.Endpoint

    private final class LocalSocket {
        let fd: Int32
        let endpoint: Endpoint

        init() throws {
            let descriptor = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            guard descriptor >= 0 else { throw POSIXError(.ENOTSOCK) }
            var addr = Endpoint(ip: "127.0.0.1", port: 0).socketAddress
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let ready = withUnsafeMutableBytes(of: &addr) { buffer in
                let sa = buffer.baseAddress!.assumingMemoryBound(to: sockaddr.self)
                return Darwin.bind(descriptor, sa, length) == 0 && getsockname(descriptor, sa, &length) == 0
            }
            guard ready else { close(descriptor); throw POSIXError(.EADDRNOTAVAIL) }
            fd = descriptor
            endpoint = Endpoint(ip: "127.0.0.1", port: UInt16(bigEndian: addr.sin_port))
        }

        deinit { close(fd) }

        func readRequest() -> [UInt8] {
            var events = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&events, 1, 1500) == 1 else { return [] }
            var bytes = [UInt8](repeating: 0, count: 48)
            let n = bytes.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, MSG_DONTWAIT) }
            return Array(bytes.prefix(max(0, n)))
        }

        func reply(_ bytes: [UInt8], to peer: Endpoint) {
            var target = peer.socketAddress
            let sent = withUnsafeBytes(of: &target) { addr in
                bytes.withUnsafeBytes {
                    sendto(fd, $0.baseAddress, $0.count, 0, addr.baseAddress!.assumingMemoryBound(to: sockaddr.self),
                           socklen_t(addr.count))
                }
            }
            XCTAssertEqual(sent, bytes.count)
        }
    }

    func testChangedPortMustUseExpectedSourceAndMatchingTransaction() throws {
        let primary = try LocalSocket(), alternate = try LocalSocket(), client = try LocalSocket()
        for useAlternate in [true, false] {
            let sent = expectation(description: "Loopback response sent")
            let origin = useAlternate ? alternate : primary
            DispatchQueue.global().async {
                defer { sent.fulfill() }
                let request = primary.readRequest()
                XCTAssertEqual(request.count, 28)
                guard request.count == 28 else { return }
                XCTAssertEqual(request.last, 2)
                var reply = Array(request.prefix(20))
                reply[0] = 1
                reply[3] = 12
                reply += [0,32,0,8,0,1,0x32,0x9a,0x28,0x1b,0xad,0x4b]
                var stale = reply
                stale[8] ^= 1
                primary.reply(stale, to: client.endpoint)
                origin.reply(reply, to: client.endpoint)
            }
            let probe = NATProbe.Session(worker: .init(timeout: 2))
            let result = probe.performBinding(client.fd, to: primary.endpoint, from: alternate.endpoint,
                                              change: .port, timeouts: [1])
            wait(for: [sent], timeout: 2)
            if useAlternate {
                XCTAssertEqual(result.binding?.mapped, Endpoint(ip: "9.9.9.9", port: 5000))
            } else if case .invalid = result {
                XCTAssertNil(result.binding)
            } else {
                XCTFail("A reply from the primary port must not be treated as loss")
            }
        }
    }

    func testTimeoutRetransmitsSameTransactionAndCancellationStopsNewRequests() throws {
        let primary = try LocalSocket(), client = try LocalSocket()
        let worker = STUNPortObservation.Worker(timeout: 2)
        let probe = NATProbe.Session(worker: worker)
        let reply = probe.performBinding(client.fd, to: primary.endpoint, from: primary.endpoint,
                                         change: .none, timeouts: [0.04, 0.08])
        guard case .timeout = reply else { return XCTFail("Missing response must time out") }
        let request = primary.readRequest()
        XCTAssertEqual(request.count, 20)
        XCTAssertEqual(primary.readRequest(), request)
        worker.cancel()
        let stopped = probe.performBinding(client.fd, to: primary.endpoint, from: primary.endpoint, change: .none)
        guard case .invalid = stopped else { return XCTFail("A cancelled probe must not measure a loss") }
        var pollfd = Darwin.pollfd(fd: primary.fd, events: Int16(POLLIN), revents: 0)
        XCTAssertEqual(poll(&pollfd, 1, 0), 0)
    }
}
