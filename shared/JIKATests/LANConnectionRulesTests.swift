import Network
import XCTest
@testable import JIKA

final class LANConnectionRulesTests: XCTestCase {
    @MainActor
    func testLocalSignalingClassifiesTheInitiatorBeforeUsingReceiverPermissions() throws {
        let phone = try XCTUnwrap(HotspotICEAddresses(local: "172.20.10.2", peer: "172.20.10.1"))
        let neighbor = try XCTUnwrap(HotspotICEAddresses(local: "172.20.10.2", peer: "172.20.10.3"))
        let home = try XCTUnwrap(HotspotICEAddresses(local: "192.168.1.2", peer: "192.168.1.3"))
        let v6 = try XCTUnwrap(HotspotICEAddresses(local: "fd10::2", peer: "fd10::3"))

        XCTAssertEqual(HotspotSignaling.incomingRoute(requested: nil, addresses: phone, onHotspot: true), .hotspot)
        XCTAssertEqual(HotspotSignaling.incomingRoute(requested: nil, addresses: home, onHotspot: false), .sameNetwork)
        XCTAssertEqual(HotspotSignaling.legacyRoute(initiator: home.peer, receiver: home.local), .sameNetwork)
        XCTAssertNil(HotspotSignaling.incomingRoute(requested: .sameNetwork, addresses: phone, onHotspot: true))
        XCTAssertNil(HotspotSignaling.incomingRoute(requested: .hotspot, addresses: neighbor, onHotspot: true))
        XCTAssertNil(HotspotSignaling.incomingRoute(requested: nil, addresses: neighbor, onHotspot: true))
        XCTAssertEqual(HotspotSignaling.incomingRoute(requested: .sameNetwork, addresses: neighbor, onHotspot: true), .sameNetwork)
        XCTAssertNil(HotspotSignaling.incomingRoute(requested: nil, addresses: v6, onHotspot: true))
        for route in [LocalDirectRoute.hotspot, .sameNetwork] {
            let requested = HotspotSignaling.declaredRoute(HotspotSignaling.routeHeader(route))
            XCTAssertEqual(HotspotSignaling.incomingRoute(requested: requested, addresses: v6, onHotspot: true), route)
        }
        XCTAssertNil(HotspotSignaling.declaredRoute("unrecognized"))
        // Interface cost can differ between peers. The ordinary IPv4 LAN decision is based on the same endpoint addresses.
        XCTAssertEqual(HotspotSignaling.legacyRoute(initiator: home.peer, receiver: home.local),
                       HotspotSignaling.incomingRoute(requested: nil, addresses: home, onHotspot: false))
        XCTAssertNil(HotspotSignaling.legacyRoute(initiator: v6.peer, receiver: v6.local))
        XCTAssertNil(HotspotSignaling.incomingRoute(requested: nil, addresses: v6, onHotspot: false))
    }

    func testCurrentNetworkCanBeOfferedAgainAfterRemoval() throws {
        var rules = LANConnectionRules()
        let ssid = "Sample-5G"
        XCTAssertTrue(rules.canAddSSID(ssid))
        rules.addSSID(ssid)
        XCTAssertFalse(rules.canAddSSID(ssid))
        XCTAssertTrue(rules.canAddSSID("SAMPLE-5G"))
        rules.removeSSID(ssid)
        XCTAssertTrue(rules.canAddSSID(ssid))

        #if os(macOS)
        let gateway = try XCTUnwrap(LANGateway(ip: "fd10::a", mac: "42-01-02-03-04-A5"))
        XCTAssertTrue(rules.add(gateway))
        XCTAssertEqual(gateway.mac, "42:01:02:03:04:a5")
        let same = try XCTUnwrap(LANGateway(ip: " fd10:0:0:0::a ", mac: gateway.mac))
        XCTAssertFalse(rules.add(same))
        rules.remove(same)
        XCTAssertTrue(rules.add(gateway))
        #endif
    }

    func testDisabledOrEmptyRulesNeverAllowAConnection() throws {
        var rules = LANConnectionRules()
        rules.addSSID("Home")
        #if os(macOS)
        let gateway = try XCTUnwrap(LANGateway(ip: "192.168.1.1", mac: "42:00:00:00:00:01"))
        rules.add(gateway)
        rules.gatewayAccessGranted = true
        XCTAssertFalse(rules.canReadGateways)
        XCTAssertFalse(rules.matches(type: .wifi, ssid: "Home", routers: [gateway]))
        #endif
        XCTAssertFalse(rules.hasActiveRules)
        XCTAssertFalse(rules.matchesSSID(type: .wifi, ssid: "Home"))
        rules = LANConnectionRules()
        rules.isEnabled = true
        XCTAssertFalse(rules.hasActiveRules)
        XCTAssertFalse(rules.matchesSSID(type: .wifi, ssid: "Home"))
    }

    func testSSIDRequiresTheExactBytesOnWiFi() {
        var rules = LANConnectionRules()
        rules.isEnabled = true
        XCTAssertTrue(rules.addSSID("Home "))
        XCTAssertFalse(rules.addSSID("Home "))
        XCTAssertTrue(rules.addSSID("Café"))
        XCTAssertTrue(rules.matchesSSID(type: .wifi, ssid: "Home "))
        for ssid in [nil, "Office", "home ", "Home", "Cafe\u{301}"] {
            XCTAssertFalse(rules.matchesSSID(type: .wifi, ssid: ssid))
        }
        XCTAssertFalse(rules.matchesSSID(type: .wiredEthernet, ssid: "Home "))
        XCTAssertFalse(rules.addSSID(String(repeating: "é", count: 17)))
        XCTAssertFalse(rules.addSSID("Home\n"))
        rules.removeSSID("Home ")
        XCTAssertFalse(rules.matchesSSID(type: .wifi, ssid: "Home "))
    }

    #if os(macOS)
    func testGatewayRequiresUsableNumericAddresses() {
        for ip in ["router.local", "10.0.0.0/8", "127.0.0.1", "0.0.0.0", "224.0.0.1", "fe80::1%en0"] {
            XCTAssertNil(LANGateway(ip: ip, mac: "42:01:02:03:04:05"), ip)
        }
        for mac in ["", "00:00:00:00:00:00", "02:00:00:00:00:00", "ff:ff:ff:ff:ff:ff",
                    "01:00:5e:00:00:01", "42:01:02:03:04", "42:01:02:03:04:zz"] {
            XCTAssertNil(LANGateway(ip: "192.168.1.1", mac: mac), mac)
        }
    }

    func testNeighborLookupUsesOnlyTheRequestedIPAndInterface() throws {
        // Darwin RTM_GET records for an ARP entry and a scoped IPv6 neighbor.
        func record(index: UInt8, destination: [UInt8], mac: [UInt8]) -> [UInt8] {
            var bytes = [UInt8](repeating: 0, count: 92)
            bytes[2...4] = [5, 4, index]
            bytes[8...9] = [5, 4] // RTF_UP | RTF_HOST | RTF_LLINFO
            bytes[12] = 3
            bytes += destination
            bytes += [20, UInt8(AF_LINK), index, 0, 6, 3, 6, 0, 101, 110, 48] + mac + [0, 0, 0]
            bytes[0] = UInt8(bytes.count)
            return bytes
        }
        let ipv4: [UInt8] = [16, UInt8(AF_INET), 0, 0, 192, 168, 1, 1] + Array(repeating: 0, count: 8)
        var ipv6 = [UInt8](repeating: 0, count: 28)
        ipv6[0...1] = [28, UInt8(AF_INET6)]
        ipv6[8...11] = [0xfe, 0x80, 0, 4]
        ipv6[23] = 1
        let mac: [UInt8] = [0x42, 1, 2, 3, 4, 5]
        let table = record(index: 3, destination: ipv4, mac: [0x42, 9, 8, 7, 6, 5])
            + record(index: 4, destination: ipv4, mac: mac)
            + record(index: 4, destination: ipv6, mac: mac)
        let targets: Set<String> = ["192.168.1.1", "fe80::1"]
        let expected = try targets.map { try XCTUnwrap(LANGateway(ip: $0, mac: "42:01:02:03:04:05")) }
        XCTAssertEqual(Set(table.withUnsafeBytes { LANGatewayNeighbors.parse($0, ips: targets, on: 4) }), Set(expected))
        XCTAssertTrue(table.withUnsafeBytes { LANGatewayNeighbors.parse($0, ips: ["10.0.0.1"], on: 4) }.isEmpty)
        XCTAssertTrue(table.withUnsafeBytes { LANGatewayNeighbors.parse($0, ips: targets, on: 5) }.isEmpty)
        XCTAssertTrue(Array(table.dropLast()).withUnsafeBytes { LANGatewayNeighbors.parse($0, ips: targets, on: 4) }.isEmpty)
    }

    func testSSIDOrOneCompleteGatewayPairOnItsSupportedInterface() throws {
        var rules = LANConnectionRules()
        rules.isEnabled = true
        rules.addSSID("Office")
        let home = try XCTUnwrap(LANGateway(ip: "192.168.1.1", mac: "42:00:00:00:00:01"))
        let other = try XCTUnwrap(LANGateway(ip: "10.0.0.1", mac: "42:00:00:00:00:02"))
        rules.add(home)
        rules.add(other)
        let sameIP = try XCTUnwrap(LANGateway(ip: home.ip, mac: other.mac))
        let sameMAC = try XCTUnwrap(LANGateway(ip: other.ip, mac: home.mac))

        XCTAssertFalse(rules.canReadGateways)
        XCTAssertFalse(rules.matches(type: .wifi, ssid: nil, routers: [home]))
        XCTAssertTrue(rules.matches(type: .wifi, ssid: "Office", routers: []))
        rules.gatewayAccessGranted = true
        XCTAssertTrue(rules.canReadGateways)
        XCTAssertTrue(rules.matches(type: .wifi, ssid: "Office", routers: [sameIP]))
        XCTAssertTrue(rules.matches(type: .wifi, ssid: nil, routers: [other]))
        XCTAssertTrue(rules.matches(type: .wifi, ssid: "Others", routers: [home]))
        XCTAssertFalse(rules.matches(type: .wifi, ssid: nil, routers: []))
        XCTAssertFalse(rules.matches(type: .wifi, ssid: "Others", routers: [sameIP, sameMAC]))
        XCTAssertFalse(rules.matches(type: .cellular, ssid: "Office", routers: [home]))
        XCTAssertFalse(rules.matches(type: .wiredEthernet, ssid: "Office", routers: [sameIP]))
        XCTAssertTrue(rules.matches(type: .wiredEthernet, ssid: nil, routers: [home]))
        rules.gatewayAccessGranted = false
        XCTAssertFalse(rules.matches(type: .wifi, ssid: nil, routers: [home]))
        XCTAssertTrue(rules.matches(type: .wifi, ssid: "Office", routers: []))
    }

    #endif

    func testConfigurationPersistsInLocalPreferences() throws {
        let name = "JIKA.allowedLAN.test." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        var rules = LANConnectionRules.load(from: defaults)
        XCTAssertFalse(rules.isEnabled)
        rules.isEnabled = true
        #if os(macOS)
        rules.gatewayAccessGranted = true
        rules.add(try XCTUnwrap(LANGateway(ip: "10.0.0.254", mac: "42:00:00:00:00:01")))
        #endif
        rules.addSSID("Home")
        rules.save(in: defaults)
        XCTAssertEqual(LANConnectionRules.load(from: defaults), rules)
    }

    #if os(macOS)
    func testOlderPreferencesKeepBothListsRegardlessOfTheirSelectedMode() throws {
        let name = "JIKA.allowedLAN.test." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        for previousMode in ["ssid", "gateway"] {
            let stored = """
                {"isEnabled":true,"mode":"\(previousMode)","ssids":["Office"],"gateways":["192.168.1.1"]}
                """
            defaults.set(Data(stored.utf8), forKey: LANConnectionRules.key)
            var rules = LANConnectionRules.load(from: defaults)
            XCTAssertEqual(rules.ssids, ["Office"])
            XCTAssertEqual(rules.legacyGatewayIPs, ["192.168.1.1"])
            XCTAssertTrue(rules.gateways.isEmpty)
            XCTAssertFalse(rules.canReadGateways)
            XCTAssertTrue(rules.matches(type: .wifi, ssid: "Office", routers: []))
            let gateway = try XCTUnwrap(LANGateway(ip: "192.168.1.1", mac: "42:00:00:00:00:01"))
            rules.gatewayAccessGranted = true
            XCTAssertFalse(rules.matches(type: .wifi, ssid: nil, routers: [gateway]))
            rules.add(gateway)
            XCTAssertTrue(rules.legacyGatewayIPs.isEmpty)
            XCTAssertTrue(rules.matches(type: .wifi, ssid: nil, routers: [gateway]))
            rules.save(in: defaults)
            XCTAssertEqual(LANConnectionRules.load(from: defaults), rules)
        }
    }
    #else
    func testPhoneWithPreviouslyRegisteredGatewaysUsesOnlyWiFiNames() throws {
        let stored = """
            {"isEnabled":true,"mode":"gateway","ssids":[],"gateways":["192.168.1.1"],
             "gatewayAccessGranted":true,"gatewayIdentities":[{"ip":"192.168.1.1","mac":"42:00:00:00:00:01"}]}
            """
        var rules = try JSONDecoder().decode(LANConnectionRules.self, from: Data(stored.utf8))
        XCTAssertFalse(rules.hasActiveRules)
        XCTAssertFalse(rules.matchesSSID(type: .wifi, ssid: "Office"))
        rules.addSSID("Office")
        XCTAssertTrue(rules.hasActiveRules)
        XCTAssertTrue(rules.matchesSSID(type: .wifi, ssid: "Office"))
        XCTAssertFalse(rules.matchesSSID(type: .wiredEthernet, ssid: "Office"))
        XCTAssertFalse(rules.matchesSSID(type: .wifi, ssid: nil))
    }
    #endif
}
