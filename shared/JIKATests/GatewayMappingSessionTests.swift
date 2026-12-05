import XCTest
@testable import JIKA

@MainActor
final class GatewayMappingSessionTests: XCTestCase {
    private let candidate = "a=candidate:1 1 UDP 1 8.8.4.4 37000 typ srflx raddr 0.0.0.0 rport 0\r\n"
    private let lan = GatewayLANRoute(gateway: "192.168.2.1", localAddress: "192.168.2.10")

    func testOnlyMatchingPublicAddressCanSupplyOptionalPortHint() async throws {
        let session = GatewayMappingSession()
        let (responses, response) = AsyncStream<String>.makeStream()
        session.observePorts(for: STUNPortObservation.primaryURL) {
            var iterator = responses.makeAsyncIterator()
            return await iterator.next()
        }
        // Preparing the offer does not wait for the auxiliary response.
        XCTAssertEqual(session.prepare(candidate), ["8.8.4.4:37001", "8.8.4.4:37002", "8.8.4.4:37003"])
        XCTAssertFalse(session.hasPortDifferenceHint)
        response.yield("8.8.4.4")
        response.finish()
        let deadline = ContinuousClock.now + .seconds(2)
        while !session.hasPortDifferenceHint && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(session.hasPortDifferenceHint)
        _ = session.prepare(candidate.replacingOccurrences(of: "8.8.4.4", with: "8.8.8.8"))
        XCTAssertFalse(session.hasPortDifferenceHint)
        session.stop()
        _ = session.prepare(candidate)
        XCTAssertFalse(session.hasPortDifferenceHint)
    }

    func testDisabledAndCustomSTUNDoNotContactAuxiliaryService() async {
        let session = GatewayMappingSession()
        let unexpected = expectation(description: "Auxiliary service contacted")
        unexpected.isInverted = true
        for server in [nil, "", "stun:127.0.0.1:3478", "stun:stun.cloudflare.com.example:3478", "stun:stun.cloudflare.com:19302"] {
            session.observePorts(for: server) {
                unexpected.fulfill()
                return nil
            }
        }
        await fulfillment(of: [unexpected], timeout: 0.1)
    }

    func testPreparationDoesNotTouchNetworkAndOrdinaryConnectionNeverOpensPort() async {
        let session = GatewayMappingSession(route: { _ in XCTFail("Unexpected gateway lookup"); return nil },
                                            prove: { _,_ in XCTFail("Unexpected ICE probe"); return nil },
                                            allocate: { _,_,_,_ in XCTFail("Unexpected mapping"); return .unavailable })
        XCTAssertEqual(session.prepare(candidate), ["8.8.4.4:37001", "8.8.4.4:37002", "8.8.4.4:37003"])
        let collision = candidate + candidate.replacingOccurrences(of: "37000", with: "37001")
        XCTAssertEqual(GatewayMappingPlan.candidates(localSDP: collision).map(\.externalPort), [37002, 37003])
        XCTAssertEqual(GatewayMappingPlan.candidates(localSDP: collision + candidate.replacingOccurrences(of: "37000", with: "40000")).map(\.externalPort), [40001, 40002, 40003])
        session.didConnect()
        let opened = await session.open()
        XCTAssertFalse(opened)
        for invalid in [candidate.replacingOccurrences(of: "srflx", with: "host"),
                        candidate.replacingOccurrences(of: "8.8.4.4", with: "10.0.0.1"),
                        candidate.replacingOccurrences(of: "37000", with: "443"),
                        candidate.replacingOccurrences(of: "UDP", with: "tcp")] {
            XCTAssertTrue(GatewayMappingPlan.candidates(localSDP: invalid).isEmpty)
        }
    }

    func testGrantOutsideNegotiatedPrefixIsRemovedWithoutAnyFurtherRequests() async {
        let removed = expectation(description: "Unadvertised grant released")
        var attempts = [UInt16]()
        let session = GatewayMappingSession(route: { _ in self.lan }, prove: { sdp, address in
            XCTAssertEqual(sdp, self.candidate)
            XCTAssertEqual(address, self.lan.localAddress)
            return 50001
        }, allocate: { _, port, plan, _ in
            XCTAssertEqual(port, 50001)
            attempts.append(plan.externalPort)
            return .granted(GatewayPortLease(externalAddress: plan.address, externalPort: 37003, lifetime: 120,
                                             method: "test", renew: { XCTFail(); return false }, remove: { removed.fulfill() }))
        })
        _ = session.prepare(candidate)
        let opened = await session.open(candidateCount: 2)
        XCTAssertFalse(opened)
        await fulfillment(of: [removed], timeout: 2)
        XCTAssertEqual(attempts, [37001])
    }

    func testCancelledInFlightMappingCannotOutliveItsGeneration() async {
        let started = expectation(description: "Gateway received request")
        let removed = expectation(description: "Late grant released")
        var grant: CheckedContinuation<Void, Never>?
        let session = GatewayMappingSession(route: { _ in self.lan }, prove: { _,_ in 50002 },
                                            allocate: { _, _, plan, _ in
            await withCheckedContinuation { grant = $0; started.fulfill() }
            return .granted(GatewayPortLease(externalAddress: plan.address, externalPort: plan.externalPort, lifetime: 120,
                                    method: "test", renew: { XCTFail(); return false }, remove: { removed.fulfill() }))
        })
        _ = session.prepare(candidate)
        let opening = Task { await session.open() }
        await fulfillment(of: [started], timeout: 2)
        session.stop()
        grant?.resume()
        let opened = await opening.value
        XCTAssertFalse(opened)
        await fulfillment(of: [removed], timeout: 2)
    }

    func testLiveLeaseRenewedAndReleasedOnDisconnect() async {
        let renewed = expectation(description: "Connected session renewed its finite lease")
        let removed = expectation(description: "Disconnected session released it")
        let session = GatewayMappingSession(route: { _ in self.lan }, prove: { _,_ in 50003 }, allocate: { _, _, plan, _ in
            .granted(GatewayPortLease(externalAddress: plan.address, externalPort: plan.externalPort, lifetime: 1,
                             method: "test", renew: { renewed.fulfill(); return true }, remove: { removed.fulfill() }))
        })
        _ = session.prepare(candidate)
        let opened = await session.open()
        XCTAssertTrue(opened)
        session.didConnect()
        await fulfillment(of: [renewed], timeout: 2)
        session.stop()
        await fulfillment(of: [removed], timeout: 2)
    }

    func testCandidateCountAndTotalICELimit() {
        let session = GatewayMappingSession()
        let additional = (0..<62).map { "a=candidate:\($0) 1 udp 1 192.168.2.10 \(40000 + $0) typ host\r\n" }.joined()
        XCTAssertEqual(session.prepare(candidate + additional), ["8.8.4.4:37001"])
        XCTAssertEqual(session.prepare(candidate + candidate + additional), [])
        XCTAssertEqual(session.prepare(candidate.replacingOccurrences(of: "37000", with: "65535")),
                       ["8.8.4.4:65534", "8.8.4.4:65533", "8.8.4.4:65532"])
    }

    func testSequentialRefusalsStopAtFirstGrant() async {
        for winner in [1, 2] {
            var attempts = [UInt16]()
            var proofCount = 0
            let removed = expectation(description: "Only winning lease is removed")
            let session = GatewayMappingSession(route: { _ in self.lan }, prove: { _, _ in
                proofCount += 1
                return UInt16(51000 + winner)
            }, allocate: { _, _, plan, _ in
                attempts.append(plan.externalPort)
                guard attempts.count == winner + 1 else { return .unavailable }
                return .granted(GatewayPortLease(externalAddress: plan.address, externalPort: plan.externalPort,
                                                 lifetime: 120, method: "test", renew: { false },
                                                 remove: { removed.fulfill() }))
            })
            _ = session.prepare(candidate)
            let opened = await session.open(candidateCount: 3)
            XCTAssertTrue(opened)
            XCTAssertEqual(attempts, Array([37001, 37002, 37003].prefix(winner + 1)))
            XCTAssertEqual(proofCount, 1)
            session.stop()
            await fulfillment(of: [removed], timeout: 2)
        }
    }

    func testOnlyNegotiatedPrefixCanBeTriedAndInvalidCountsDoNotWrite() async {
        var attempts = [UInt16]()
        let session = GatewayMappingSession(route: { _ in self.lan }, prove: { _, _ in 51004 },
                                            allocate: { _, _, plan, _ in
            attempts.append(plan.externalPort)
            return .unavailable
        })
        _ = session.prepare(candidate)
        for count in [-1, 0, 4] {
            let opened = await session.open(candidateCount: count)
            XCTAssertFalse(opened)
        }
        XCTAssertTrue(attempts.isEmpty)
        let opened = await session.open()
        XCTAssertFalse(opened)
        XCTAssertEqual(attempts, [37001])
    }

    func testRouterChosenThirdAdvertisedPortIsKeptWithoutAnotherRequest() async {
        var attempts = [UInt16]()
        let removed = expectation(description: "Router-selected port is released")
        let session = GatewayMappingSession(route: { _ in self.lan }, prove: { _, _ in 51005 }, allocate: { _, _, plan, _ in
            attempts.append(plan.externalPort)
            return .granted(GatewayPortLease(externalAddress: plan.address, externalPort: 37003, lifetime: 120,
                                             method: "NAT-PMP", renew: { false }, remove: { removed.fulfill() }))
        })
        _ = session.prepare(candidate)
        let opened = await session.open(candidateCount: 3)
        XCTAssertTrue(opened)
        XCTAssertEqual(attempts, [37001])
        session.stop()
        await fulfillment(of: [removed], timeout: 2)
    }

    func testUncertainWritePreventsSecondRuleEvenOnImmediateSocketReuse() async {
        var attempts = [UInt16]()
        func newSession() -> GatewayMappingSession {
            GatewayMappingSession(route: { _ in self.lan }, prove: { _, _ in 51006 }, allocate: { _, _, plan, _ in
                attempts.append(plan.externalPort)
                return .uncertain
            })
        }
        for _ in 0..<2 {
            let session = newSession()
            _ = session.prepare(candidate)
            let opened = await session.open(candidateCount: 3)
            XCTAssertFalse(opened)
            session.stop()
        }
        XCTAssertEqual(attempts, [37001])
    }

    func testICEConnectingDuringFirstRequestSuppressesLaterCandidatesAndProtocols() async {
        var attempts = [UInt16]()
        var decision: CheckedContinuation<GatewayMappingAttempt, Never>?
        let requested = expectation(description: "First attempt sent")
        let session = GatewayMappingSession(route: { _ in self.lan }, prove: { _, _ in 51007 }, allocate: { _, _, plan, mayContinue in
            attempts.append(plan.externalPort)
            let answer = await withCheckedContinuation { decision = $0; requested.fulfill() }
            XCTAssertFalse(mayContinue())
            return answer
        })
        _ = session.prepare(candidate)
        let opening = Task { await session.open(candidateCount: 3) }
        await fulfillment(of: [requested], timeout: 2)
        session.iceConnected()
        decision?.resume(returning: .unavailable)
        let opened = await opening.value
        XCTAssertFalse(opened)
        XCTAssertEqual(attempts, [37001])
    }

    func testICEConnectingDuringWinningGrantRetainsLeaseUntilChannelVerification() async {
        var resume: CheckedContinuation<Void, Never>?
        let requested = expectation(description: "Request started")
        let renewed = expectation(description: "Only verified channel renews")
        let removed = expectation(description: "Winner released on close")
        let session = GatewayMappingSession(route: { _ in self.lan }, prove: { _, _ in 51008 }, allocate: { _, _, plan, _ in
            await withCheckedContinuation { resume = $0; requested.fulfill() }
            return .granted(GatewayPortLease(externalAddress: plan.address, externalPort: plan.externalPort,
                                             lifetime: 1, method: "test", renew: { renewed.fulfill(); return true },
                                             remove: { removed.fulfill() }))
        })
        _ = session.prepare(candidate)
        let opening = Task { await session.open(candidateCount: 3) }
        await fulfillment(of: [requested], timeout: 2)
        session.iceConnected()
        resume?.resume()
        let opened = await opening.value
        XCTAssertTrue(opened)
        session.didConnect()
        session.iceConnected() // A delayed bridge event cannot undo verification.
        await fulfillment(of: [renewed], timeout: 2)
        session.stop()
        await fulfillment(of: [removed], timeout: 2)
    }
}
