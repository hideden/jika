import Darwin
import XCTest
@testable import JIKA

final class NATDiagnosisTests: XCTestCase {
    typealias Endpoint = STUNBinding.Endpoint
    private let a = Endpoint(ip: "1.1.1.1", port: 3478)
    private let b = Endpoint(ip: "8.8.8.8", port: 3478)
    private let aAlt = Endpoint(ip: "1.1.1.1", port: 3479)
    private let bAlt = Endpoint(ip: "8.8.8.8", port: 3479)
    private let publicIP = "9.9.9.9"
    private let tx = Array(UInt8(0)...11)

    private func mapped(_ port: UInt16) -> Endpoint { Endpoint(ip: publicIP, port: port) }

    func testFourDestinationsAndStableRevisits() {
        let cases: [(NATDiagnosis.Mapping, [UInt16])] = [
            (.independent, [2000, 2000, 2000, 2000]),
            (.address, [2000, 3000, 2000, 3000]),
            (.addressPort, [65439, 22833, 10721, 31302]),
            (.unknown, [2000, 2000, 5000, 5000]),
            (.unknown, [2000, 3000, 3000, 2000]),
            (.unknown, [2000, 3000, 4000, 2000]),
            (.unknown, [2000, 3000, 3000, 4000]),
            (.unknown, [2000, 3000, 2000, 4000])
        ]
        for (expected, ports) in cases {
            let values = ports.map(mapped)
            let actual = NATDiagnosis.classifyMapping(a: values[0], b: values[1], aAlt: values[2], bAlt: values[3],
                                                      repeatedA: values[0], repeatedB: values[1])
            XCTAssertEqual(actual, expected)
        }
        XCTAssertEqual(NATDiagnosis.classifyMapping(a: mapped(1), b: mapped(2), aAlt: mapped(3), bAlt: mapped(4),
                                                     repeatedA: mapped(99), repeatedB: mapped(2)), .unknown)
        XCTAssertEqual(NATDiagnosis.classifyMapping(a: mapped(1), b: b, aAlt: nil, bAlt: nil,
                                                     repeatedA: mapped(1), repeatedB: b), .differentIPs)
    }

    func testPacketEncodingAndAlternateAddressValidation() throws {
        XCTAssertEqual(STUNBinding.request(transaction: tx, change: .none).count, 20)
        let head: [UInt8] = [0,1,0,8,0x21,0x12,0xa4,0x42] + tx
        XCTAssertEqual(STUNBinding.request(transaction: tx, change: .port), head + [0,3,0,4,0,0,0,2])
        XCTAssertEqual(STUNBinding.request(transaction: tx, change: .both), head + [0,3,0,4,0,0,0,6])
        var data: [UInt8] = [1,1,0,36,0x21,0x12,0xa4,0x42] + tx
        data += [0,32,0,8,0,1,0x32,0x9a,0x28,0x1b,0xad,0x4b]
        data += [128,43,0,8,0,1,13,150,1,1,1,1]
        data += [128,44,0,8,0,1,13,151,8,8,8,8]
        let response = try XCTUnwrap(STUNBinding.parse(data, transaction: tx))
        XCTAssertEqual(response.mapped, mapped(5000))
        XCTAssertEqual(response.alternative(to: a), bAlt)
        XCTAssertNil(response.alternative(to: b))
        for i in 0..<data.count { XCTAssertNil(STUNBinding.parse(Array(data.prefix(i)), transaction: tx)) }
        XCTAssertNil(STUNBinding.parse(data, transaction: Array(tx.reversed())))
        var duplicate = data + data.suffix(12)
        duplicate[3] = 48
        XCTAssertNil(STUNBinding.parse(duplicate, transaction: tx))
        var malformed = data
        malformed[47] = 0 // empty attribute followed by invalid bytes
        XCTAssertNil(STUNBinding.parse(malformed, transaction: tx))
        data.replaceSubrange(52..<56, with: [192,168,1,1])
        XCTAssertNil(STUNBinding.parse(data, transaction: tx))
        XCTAssertEqual(STUNPortObservation.mapping(data, transaction: tx), mapped(5000))
        for alternate in [a, aAlt, mapped(3479), Endpoint(ip: b.ip, port: 80),
                          Endpoint(ip: "127.0.0.1", port: 3479), Endpoint(ip: "100.64.0.1", port: 3479)] {
            XCTAssertNil(STUNBinding(mapped: mapped(1), origin: a, other: alternate).alternative(to: a))
        }
    }

    func testIPv6XorIncludesTheTransactionID() throws {
        let address: [UInt8] = [0x26,6,0x47,0,0x47,0,0,0,0,0,0,0,0,0,0x11,0x11]
        let cookie: [UInt8] = [0x21,0x12,0xa4,0x42]
        var bytes: [UInt8] = [1,1,0,24] + cookie + tx
        bytes += [0,32,0,20,0,2,0x32,0x9a]
        bytes += zip(address, cookie + tx).map { $0 ^ $1 }
        let result = try XCTUnwrap(STUNBinding.parse(bytes, transaction: tx))
        XCTAssertEqual(result.mapped, Endpoint(ip: "2606:4700:4700::1111", port: 5000))
        XCTAssertNil(STUNPortObservation.mapping(bytes, transaction: tx))
        bytes[25] = 1
        XCTAssertNil(STUNBinding.parse(bytes, transaction: tx))
    }

    func testMatchingInterfaceLookupOnBothAddressFamilies() throws {
        let loopback = if_nametoindex("lo0")
        XCTAssertNotEqual(loopback, 0)
        XCTAssertEqual(STUNPortObservation.Worker.interfaceIndex(for: "127.0.0.1"), loopback)
        XCTAssertEqual(STUNPortObservation.Worker.interfaceIndex(for: "::1"), loopback)
        XCTAssertNil(STUNPortObservation.Worker.interfaceIndex(for: "not-an-ip"))
    }

    func testBehaviorProbeKeepsFilteringOnOnePrimaryAndRecognizesAllNinePairs() throws {
        for mode in [NATDiagnosis.Mapping.independent, .address, .addressPort] {
            for filter in [NATDiagnosis.Filtering.independent, .address, .addressPort] {
                var mappingTargets = [Endpoint]()
                var filterSources = [Endpoint]()
                let result = STUNBehaviorTest.measure(primary: a, otherServer: { XCTFail(); return nil }, mapping: { target, expected, flag in
                    XCTAssertEqual(target, expected)
                    XCTAssertEqual(flag, .none)
                    let ipDelta = mode != .independent && target.ip == self.b.ip ? 10 : 0
                    let portDelta = mode == .addressPort && target.port == 3479 ? 1 : 0
                    mappingTargets.append(target)
                    return .binding(STUNBinding(mapped: self.mapped(UInt16(10100 + ipDelta + portDelta)),
                                                origin: expected, other: self.bAlt))
                }, filtering: { target, expected, change in
                    XCTAssertEqual(target, self.a)
                    filterSources.append(expected)
                    if change == .both && filter != .independent { return .timeout }
                    if change == .port && filter == .addressPort { return .timeout }
                    return .binding(STUNBinding(mapped: self.mapped(20200), origin: expected, other: self.bAlt))
                }, progress: { _ in })
                XCTAssertEqual(mappingTargets, [a,b,bAlt,aAlt,a,b])
                XCTAssertEqual(filterSources, [a,bAlt,aAlt,a])
                XCTAssertEqual(result?.mapping, mode)
                XCTAssertEqual(result?.filtering, filter)
            }
        }
    }

    func testDoNotTreatUnsupportedOrIncompleteTestsAsBlocking() {
        let partial = STUNBehaviorTest.measure(primary: a, otherServer: { self.b }, mapping: { target, _, _ in
            .binding(STUNBinding(mapped: self.mapped(target == self.a ? 3000 : 4000)))
        }, filtering: { _,_,_ in XCTFail("no alternate address"); return .invalid }, progress: { _ in })
        XCTAssertEqual(partial?.mapping, .dependent)
        XCTAssertEqual(partial?.filtering, .unknown)
        for missing in [aAlt,bAlt] {
            let incomplete = STUNBehaviorTest.measure(primary: a, otherServer: { nil }, mapping: { target, _, _ in
                if target == missing { return .timeout }
                return .binding(STUNBinding(mapped: self.mapped(3000), origin: target, other: self.bAlt))
            }, filtering: { _,_,_ in XCTFail("failed positive control"); return .invalid }, progress: { _ in })
            XCTAssertEqual(incomplete?.filtering, .unknown)
            XCTAssertEqual(incomplete?.mapping, .unknown)
        }
        for fault in ["ignore change","wrong origin","unstable mapping","error","lost control"] {
            var count = 0
            let incomplete = STUNBehaviorTest.measure(primary: a, otherServer: { nil }, mapping: { target, _, _ in
                .binding(STUNBinding(mapped: self.mapped(3000), origin: target, other: self.bAlt))
            }, filtering: { target, expected, flag in
                count += 1
                if fault == "error" && flag != .none { return .invalid }
                if fault == "lost control" && count == 4 { return .timeout }
                let port: UInt16 = fault == "unstable mapping" && count == 4 ? 4200 : 4100
                let origin = fault == "ignore change" ? target : (fault == "wrong origin" && flag == .both ? self.aAlt : expected)
                return .binding(STUNBinding(mapped: self.mapped(port), origin: origin, other: self.bAlt))
            }, progress: { _ in })
            XCTAssertEqual(incomplete?.filtering, .unknown, fault)
        }
        XCTAssertEqual(NATDiagnosis.classifyFiltering(changedBoth: .received, changedPort: .timedOut, controlsPassed: true), .unknown)
        XCTAssertEqual(NATDiagnosis.classifyFiltering(changedBoth: .timedOut, changedPort: .timedOut, controlsPassed: false), .unknown)
    }

    func testGatewayDiagnosticsOnlyUseReadOnlyOpcodes() {
        let status = GatewayDatagramMapper.queryStatus(localAddress: "192.168.1.20", external: "9.9.9.9") { packet, _ in
            if packet == [0,0] { return [0,128,0,0,0,0,0,1,10,1,2,3] }
            let prefix: [UInt8] = [2] + Array(repeating: 0, count: 17)
            XCTAssertEqual(packet, prefix + [255,255,192,168,1,20])
            return [2,128] + [UInt8](repeating: 0, count: 22)
        }
        XCTAssertTrue(status.pcp)
        XCTAssertTrue(status.natPMP)
        XCTAssertTrue(status.differentWAN)
        XCTAssertFalse(status.upnp)
        let unconfirmed = GatewayDatagramMapper.queryStatus(localAddress: "10.0.0.2", external: publicIP) { _,_ in [0,128] }
        XCTAssertEqual(unconfirmed.code, "0")
    }

    func testAnonymousCodeIncludesOnlyCategories() {
        XCTAssertEqual(NATDiagnosis().code, "J1-X-X-0-X")
        XCTAssertEqual(NATDiagnosis(ipv6: true).summary, .v6Only)
        XCTAssertEqual(NATDiagnosis(routeChanged: true).summary, .changed)
        let result = NATDiagnosis(ipv4: true, ipv6: true, mapping: .independent, filtering: .independent,
                                  gateway: .init(upnp: true, pcp: true, natPMP: true, differentWAN: true))
        XCTAssertEqual(result.code, "J1-EIM-EIF-46-UPNW")
        XCTAssertEqual(result.summary, .open)
        XCTAssertFalse(result.code.contains("."))
        let office = NATDiagnosis(ipv4: true, mapping: .addressPort, filtering: .addressPort)
        XCTAssertEqual(office.code, "J1-APDM-APDF-4-X")
        XCTAssertEqual(office.summary, .varies)
    }

    func testCancellationBeforeDNSIsImmediate() {
        let worker = STUNPortObservation.Worker(timeout: 10)
        worker.cancel()
        let result = NATProbe.Session(worker: worker).measure(progress: { _ in })
        XCTAssertEqual(result, NATDiagnosis())
    }
}
