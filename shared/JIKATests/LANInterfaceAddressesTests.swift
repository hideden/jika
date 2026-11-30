import XCTest
@testable import JIKA

final class LANInterfaceAddressesTests: XCTestCase {
    func testOnlyWebKitICEAliasesCanBeLookedUp() {
        let label = "feed0001-5eed-42b6-a7c1-000000000001"
        let expected = label + ".local."
        XCTAssertEqual(LANInterfaceAddresses.iceHostName(label.uppercased() + ".LOCAL."), expected)
        XCTAssertEqual(LANInterfaceAddresses.iceHostName(label + ".local"), expected)
        for invalid in ["macbook.local", label + ".local.example", label + ".local..",
                        label + ".local\u{0}", "feed0001-5eed-12b6-a7c1-000000000001.local",
                        "feed0001-5eed-42b6-17c1-000000000001.local"] {
            XCTAssertNil(LANInterfaceAddresses.iceHostName(invalid))
        }
    }

    func testResolvedAliasRequiresExactlyOneAddressAssignedToThisDevice() {
        let local = LANInterfaceAddresses.Snapshot(lan: ["192.168.1.8", "3ffe:5eed:1:103::100", "fe80::a%en0"],
                                                   other: ["10.123.1.2"])
        XCTAssertEqual(local.selectedICEAddress(from: ["192.168.1.8"]), "192.168.1.8")
        XCTAssertEqual(local.selectedICEAddress(from: ["10.123.1.2"]), "10.123.1.2")
        XCTAssertEqual(local.selectedICEAddress(from: ["fe80::a"]), "fe80::a")
        XCTAssertTrue(local.onDevice.contains("3ffe:5eed:1:103::100"))
        XCTAssertEqual(local.selectedICEAddress(from: ["3ffe:5eed:1:103::100"]), "3ffe:5eed:1:103::100")
        XCTAssertNil(local.selectedICEAddress(from: []))
        XCTAssertNil(local.selectedICEAddress(from: ["192.168.1.2"]))
        XCTAssertNil(local.selectedICEAddress(from: ["192.168.1.8", "10.123.1.2"]))
        XCTAssertNil(local.selectedICEAddress(from: ["192.168.1.8", "192.168.1.2"]))
    }

    func testUnregisteredAndCancelledLookupReturnNoAddress() async {
        let missing = UUID().uuidString + ".local"
        let missingIP = await LANInterfaceAddresses.resolvedICEHost(missing)
        XCTAssertNil(missingIP)
        let job = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return await LANInterfaceAddresses.resolvedICEHost(missing)
        }
        let cancelledIP = await job.value
        XCTAssertNil(cancelledIP)
    }

    func testExactWiredOrWiFiAddressHasARoomInSharedListButOtherInterfacesStayPrivate() {
        let lan = (1...12).map { "192.168.1." + String($0) }
        let global = "3ffe:5eed:1:103::100"
        let local = LANInterfaceAddresses.Snapshot(lan: lan + [global], other: ["10.123.1.2"])
        XCTAssertEqual(local.shareableLAN.count, LANInterfaceAddresses.limit)
        XCTAssertFalse(local.shareableLAN.contains(global))
        let withGlobal = local.shareableLAN(includingSelected: global)
        XCTAssertEqual(withGlobal.first, global)
        XCTAssertEqual(withGlobal.count, LANInterfaceAddresses.limit)
        XCTAssertEqual(Set(withGlobal).count, withGlobal.count)
        for ip in [nil, "10.123.1.2", "192.168.1.212", local.shareableLAN.first] {
            XCTAssertEqual(local.shareableLAN(includingSelected: ip), local.shareableLAN)
        }
    }

    func testLocalDiagnosticsCanShowCellularOrTunnelAddressWithoutSharingIt() {
        let onlyCellular = LANInterfaceAddresses.Snapshot(other: ["100.64.2.7", "fe80::5%utun1"])
        XCTAssertEqual(onlyCellular.onDevice, ["100.64.2.7"])
        XCTAssertTrue(onlyCellular.shareableLAN.isEmpty)

        let vpnAndLAN = LANInterfaceAddresses.Snapshot(lan: ["192.168.1.8"], other: ["10.0.0.6"])
        XCTAssertEqual(vpnAndLAN.onDevice, ["10.0.0.6", "192.168.1.8"])
        XCTAssertEqual(vpnAndLAN.shareableLAN, ["192.168.1.8"])
    }

    func testCellularIPv6StaysVisibleAlongsidePrivateIPv4AndBeyondSharedListLimit() {
        let lan = (1...10).map { "192.168.1.\($0)" }
        let cellular = ["10.172.61.48", "3ffe:5eed:1:102::103", "3ffe:5eed:1:102::100", "3ffe:5eed:1:102::100"]
        let sample = LANInterfaceAddresses.Snapshot(lan: lan, other: cellular)
        XCTAssertEqual(Set(sample.onDevice), Set(lan + cellular.prefix(3)))
        XCTAssertEqual(sample.onDevice, LANInterfaceAddresses.Snapshot(lan: lan.reversed(), other: cellular.reversed()).onDevice)
        XCTAssertEqual(sample.selectedICEAddress(from: ["3ffe:5eed:1:102::103"]), "3ffe:5eed:1:102::103")
        XCTAssertNil(sample.selectedICEAddress(from: ["3ffe:5eed:1:102::101"]))
        XCTAssertEqual(sample.shareableLAN(includingSelected: "3ffe:5eed:1:102::103"), LANInterfaceAddresses.validated(lan))
    }

    func testRouteSourceRejectsUnscopedLinkLocalReservedAndNonnumericDestinations() {
        for peer in ["localhost", "mac.local", "127.0.0.1", "224.0.0.1", "192.0.2.1", "169.254.1.2",
                     "::", "::1", "fe80::1%en0", "fe80::1", "ff02::1", "2001:db8::1", "[3ffe:5eed:1:102::100]:9000"] {
            XCTAssertNil(LANInterfaceAddresses.routeSource(to: peer, port: 9000), peer)
        }
        XCTAssertNil(LANInterfaceAddresses.routeSource(to: "10.1.2.3", port: 0))
    }

    func testRouteSourceForAddressOnThisDeviceIsCurrentlyAssigned() throws {
        let interfaces = LANInterfaceAddresses.current()
        let targets = interfaces.onDevice.filter { !$0.hasPrefix("fe80:") && !$0.hasPrefix("169.254.") }
        guard !targets.isEmpty else { throw XCTSkip("No routable interface address on this device") }
        let sources = targets.compactMap { LANInterfaceAddresses.routeSource(to: $0, port: 9000) }
        XCTAssertFalse(sources.isEmpty)
        XCTAssertTrue(Set(sources).isSubset(of: Set(interfaces.onDevice)))
    }

    func testLocalScopesAreCanonicalAndDoNotExposePeerInterfaceNames() {
        let addresses = ["FE80:0:0:0:0:0:0:1%en0", "fe80::1%2", "FdAA:0::8",
                         "192.168.4.100", "169.254.1.2", "172.31.2.4", "192.168.4.100", "10.1.2.3"]
        XCTAssertEqual(LANInterfaceAddresses.validated(addresses),
                       ["10.1.2.3", "172.31.2.4", "192.168.4.100", "fdaa::8", "169.254.1.2", "fe80::1"])
    }

    func testRejectsReservedNonUnicastAndMalformedAddresses() {
        let discarded = ["", "host.local", "0.0.0.0", "127.0.0.1", "192.0.2.1", "198.18.0.1",
                         "203.0.113.7", "224.0.0.1", "255.255.255.255", "::", "::1", "2002::1",
                         "2001:db8::1", "3fff::17", "ff02::1", "::ffff:192.168.1.1", "192.168.1.1%en0",
                         "192.168.1.1\u{0}.foo", "fc00::1%en0", "fe80::1%", "fe80::1%foo%bar",
                         "fe80::1%en\n0", "fe80::1%" + String(repeating: "x", count: 20)]
        XCTAssertEqual(LANInterfaceAddresses.validated(discarded), [])
    }

    func testPrefersSiteAddressesOnDualStackAndFallsBackOnGloballyAddressedLANs() {
        let global = ["3ffe:5eed:1:103::101", "3ffe:5eed:1:103::100", "192.0.1.103", "192.0.1.102", "fe80::1%en0"]
        XCTAssertEqual(LANInterfaceAddresses.validated(global), ["192.0.1.102", "3ffe:5eed:1:103::100", "fe80::1"])
        XCTAssertEqual(LANInterfaceAddresses.validated(global + ["100.127.255.254"]), ["100.127.255.254", "fe80::1"])
        XCTAssertEqual(LANInterfaceAddresses.validated(global + ["fd00::9"]), ["fd00::9", "fe80::1"])
        XCTAssertEqual(LANInterfaceAddresses.validated(["3ffe:5eed:1:103::100", "fe80::1"]), ["3ffe:5eed:1:103::100", "fe80::1"])
    }

    func testSelectionStaysBoundedAndDeterministicAcrossInterfaceOrder() {
        let addresses = (0..<24).map { "10.0.0.\($0 + 1)" }
        let first = LANInterfaceAddresses.validated(addresses)
        XCTAssertEqual(first.count, LANInterfaceAddresses.limit)
        XCTAssertEqual(first, LANInterfaceAddresses.validated(addresses.reversed()))
    }
}
