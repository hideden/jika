import XCTest
@testable import JIKA

final class GatewayDatagramMapperTests: XCTestCase {
    // Session serializes these calls. Tests inspect the transcript after awaiting the operation.
    private final class Gateway: @unchecked Sendable {
        var requests = [[UInt8]]()
        let handler: ([UInt8]) -> [UInt8]?

        init(_ handler: @escaping ([UInt8]) -> [UInt8]?) { self.handler = handler }

        func attempt(suggestedAddress: String? = nil) async -> GatewayMappingAttempt {
            await GatewayDatagramMapper.attempt(localAddress: "192.168.1.5", internalPort: 40000,
                                              suggestedExternalPort: 40001, suggestedExternalAddress: suggestedAddress,
                                              lifetime: 120) { request, _ in
                self.requests.append(request)
                return self.handler(request)
            }
        }

        func open(suggestedAddress: String? = nil) async -> GatewayPortLease? {
            guard case .granted(let lease) = await attempt(suggestedAddress: suggestedAddress) else { return nil }
            return lease
        }
    }

    private static func pcpReply(_ request: [UInt8]) -> [UInt8] {
        var reply = Array(request.prefix(60))
        reply[1] |= 128
        for i in 8..<24 { reply[i] = 0 }
        if reply.count == 60 { reply.replaceSubrange(56..<60, with: [8, 8, 4, 4]) }
        return reply
    }

    func testPCPRenewAndRemoveTargetOnlyTheOriginalNonceAndUDPPort() async throws {
        let gateway = Gateway(Self.pcpReply)
        let opened = await gateway.open()
        let lease = try XCTUnwrap(opened)
        XCTAssertEqual(lease.method, "PCP")
        XCTAssertEqual(lease.externalAddress, "8.8.4.4")
        XCTAssertEqual(lease.externalPort, 40001)
        XCTAssertEqual(lease.lifetime, 120)

        let renewed = await lease.renew()
        XCTAssertTrue(renewed)
        await lease.remove()
        let afterRemoval = await lease.renew()
        XCTAssertFalse(afterRemoval)
        await lease.remove()

        XCTAssertEqual(gateway.requests.map(\.count), [24, 64, 64, 60])
        let create = gateway.requests[1], renew = gateway.requests[2], remove = gateway.requests[3]
        XCTAssertEqual(Array(create[4..<8]), [0, 0, 0, 120])
        XCTAssertEqual(Array(create[18..<24]), [255, 255, 192, 168, 1, 5])
        XCTAssertEqual(Array(create[36..<44]), [17, 0, 0, 0, 156, 64, 156, 65])
        XCTAssertEqual(Array(create[60..<64]), [2, 0, 0, 0])
        XCTAssertEqual(renew[24..<36], create[24..<36])
        XCTAssertEqual(Array(renew[56..<60]), [8, 8, 4, 4])
        XCTAssertEqual(remove[24..<36], create[24..<36])
        XCTAssertEqual(Array(remove[36..<44]), [17, 0, 0, 0, 156, 64, 0, 0])
        XCTAssertEqual(Array(remove[4..<8]), [0, 0, 0, 0])
    }

    func testNATPMPGetsPublicAddressAndDeletesOnlyTheRequestedUDPPort() async throws {
        let gateway = Gateway { request in
            if request.first == 2 { return [0, 128, 0, 1, 0, 0, 0, 4] }
            if request == [0, 0] { return [0, 128, 0, 0, 0, 0, 0, 4, 8, 8, 4, 4] }
            return [0, 129, 0, 0, 0, 0, 0, 4] + Array(request[4..<12])
        }
        let opened = await gateway.open()
        let lease = try XCTUnwrap(opened)
        XCTAssertEqual(lease.method, "NAT-PMP")
        XCTAssertEqual(lease.externalAddress, "8.8.4.4")
        XCTAssertEqual(lease.externalPort, 40001)
        await lease.remove()
        XCTAssertEqual(gateway.requests.count, 5)
        XCTAssertEqual(gateway.requests[2], [0, 1, 0, 0, 156, 64, 156, 65, 0, 0, 0, 120])
        XCTAssertEqual(gateway.requests[3], [0, 0])
        XCTAssertEqual(gateway.requests[4], [0, 1, 0, 0, 156, 64, 0, 0, 0, 0, 0, 0])
    }

    func testNATPMPDoesNotDeleteAfterGatewayChangesOrAddressCheckTimesOut() async throws {
        for newAddress in [[1, 1, 1, 1] as [UInt8], nil] {
            var addressQueries = 0
            let gateway = Gateway { request in
                if request.first == 2 { return nil }
                if request == [0, 0] {
                    addressQueries += 1
                    guard let ip = addressQueries == 1 ? [8, 8, 4, 4] : newAddress else { return nil }
                    return [0, 128, 0, 0, 0, 0, 0, 4] + ip
                }
                return [0, 129, 0, 0, 0, 0, 0, 4] + Array(request[4..<12])
            }
            let opened = await gateway.open()
            let lease = try XCTUnwrap(opened)
            await lease.remove()
            XCTAssertEqual(gateway.requests.map(\.count), [24, 2, 12, 2])
            XCTAssertEqual(gateway.requests.last, [0, 0])
        }
    }

    func testPCPMapsWhenGatewayDoesNotImplementOptionalPreferFailure() async throws {
        let gateway = Gateway { request in
            var reply = Self.pcpReply(request)
            if request.count == 64 { reply[3] = 5 }
            return reply
        }
        let opened = await gateway.open(suggestedAddress: "8.8.4.4")
        let lease = try XCTUnwrap(opened)
        await lease.remove()
        XCTAssertEqual(gateway.requests.map(\.count), [24, 64, 60, 60])
        XCTAssertEqual(Array(gateway.requests[1][56..<60]), [8, 8, 4, 4])
        XCTAssertEqual(Array(gateway.requests[1].prefix(60)), gateway.requests[2])
    }

    func testPCPRejectsForeignNonceOrExcessiveLifetimeAndSendsScopedDeletion() async {
        for field in [24, 4] {
            let gateway = Gateway { request in
                var response = Self.pcpReply(request)
                if request.count == 64 { response[field] ^= 1 }
                return response
            }
            let opened = await gateway.open()
            XCTAssertNil(opened)
            XCTAssertEqual(gateway.requests.map(\.count), [24, 64, 60])
            XCTAssertEqual(gateway.requests[1][24..<36], gateway.requests[2][24..<36])
        }
    }

    func testNATPMPDoesNotMapBehindAnotherPrivateRouter() async {
        let gateway = Gateway { request in
            request == [0, 0] ? [0, 128, 0, 0, 0, 0, 0, 4, 100, 64, 0, 1] : nil
        }
        let opened = await gateway.open()
        XCTAssertNil(opened)
        XCTAssertEqual(gateway.requests.map(\.count), [24, 2])
    }

    func testOnlyAnExplicitMappingRejectionAllowsTryingAnotherPort() async {
        let rejected = Gateway { packet in
            var reply = Self.pcpReply(packet)
            if packet.count == 64 { reply[3] = 11 } // CANNOT_PROVIDE_EXTERNAL
            return reply
        }
        guard case .unavailable = await rejected.attempt() else { return XCTFail("Expected explicit refusal") }
        XCTAssertEqual(rejected.requests.map(\.count), [24, 64])

        for badReply in [nil, [2, 129] as [UInt8]?] {
            let ambiguous = Gateway { packet in packet.count == 64 ? badReply : Self.pcpReply(packet) }
            guard case .uncertain = await ambiguous.attempt() else { return XCTFail("Lost grant must stop retries") }
            XCTAssertEqual(ambiguous.requests.map(\.count), [24, 64, 60])
        }
    }
}
