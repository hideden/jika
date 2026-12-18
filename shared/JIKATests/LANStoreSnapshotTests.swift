#if os(macOS)
import Darwin
import Network
import XCTest
@testable import JIKA

final class LANStoreSnapshotTests: XCTestCase {
    /// en0 is Wi-Fi and en1 Ethernet. awdl0 also reports the Wi-Fi type.
    private static let lanInterfaces: Set<String> = ["en0", "en1", "awdl0"]

    private func snapshot(_ store: [String: Any]) -> LANStoreSnapshot {
        LANStoreSnapshot(store) { Self.lanInterfaces.contains($0) }
    }

    private func link(_ name: String) -> String { "State:/Network/Interface/\(name)/Link" }
    private func airPort(_ name: String) -> String { "State:/Network/Interface/\(name)/AirPort" }
    private func service(_ id: String, _ family: String) -> String { "State:/Network/Service/\(id)/\(family)" }

    private func homeAirPort(ssid: String = "home-5G", bssid: [UInt8] = [0x0c, 0x83, 0xcc, 0, 0, 1],
                             power: Bool = true) -> [String: Any] {
        ["AWDLRealTimeMode": false, "AirPlay": false, "BSSID": Data(bssid), "BluetoothAudioInUse": false,
         "Busy": false, "BusyUI": false, "CHANNEL": 36, "Power Status": power, "SSID": Data(ssid.utf8),
         "SSID_STR": ssid, "SmartCCADesenseUSBPresence": false]
    }

    private func homeIPv4(router: String = "192.168.1.1", routerMAC: String = "0c:83:cc:00:00:02") -> [String: Any] {
        ["InterfaceName": "en0", "ConfirmedInterfaceName": "en0", "Addresses": ["192.168.1.20"],
         "SubnetMasks": ["255.255.255.0"], "Router": router, "ARPResolvedIPAddress": router,
         "ARPResolvedHardwareAddress": routerMAC,
         "NetworkSignature": "IPv4.Router=\(router);IPv4.RouterHardwareAddress=\(routerMAC)"]
    }

    /// The Mac at home on Wi-Fi, with system tunnels that carry no LAN.
    private var home: [String: Any] {
        var store: [String: Any] = [
            link("en0"): ["Active": true],
            airPort("en0"): homeAirPort(),
            link("en1"): ["Active": false],
            link("awdl0"): ["Active": true],
            service("WIFI", "IPv4"): homeIPv4(),
            service("WIFI", "IPv6"): ["InterfaceName": "en0", "Addresses": ["fe80::1c", "240d:f:c7d:9b00::1c"],
                                      "Router": "fe80::e83:ccff:fe66:6b30"],
        ]
        for unit in 0..<7 {
            store[service("SYSTEM-\(unit)", "IPv6")] = ["InterfaceName": "utun\(unit)", "Addresses": ["fe80::\(unit + 1)"],
                                                         "Router": "fe80::"]
        }
        return store
    }

    func testXcodeDeviceTunnelReconnectingKeepsTheSnapshot() {
        // As recorded on a Mac with a paired iPhone: every 30 to 65 seconds,
        // remotepairingd's tunnel over Wi-Fi detaches, then returns as a new
        // service with a new ULA prefix one to two seconds later.
        let base = snapshot(home)
        var store = home
        for cycle in 0..<3 {
            let tunnel = "TUNNEL-\(cycle)"
            store[service(tunnel, "IPv6")] = ["InterfaceName": "utun7", "Addresses": ["fd16:83ae:b4c\(cycle)::2"],
                                              "PrefixLength": [64], "Router": "fd16:83ae:b4c\(cycle)::"]
            XCTAssertEqual(snapshot(store), base, "cycle \(cycle) connected")
            store[service(tunnel, "IPv6")] = nil
            store[link("utun7")] = ["Detaching": true]
            XCTAssertEqual(snapshot(store), base, "cycle \(cycle) detaching")
            store[link("utun7")] = nil
            XCTAssertEqual(snapshot(store), base, "cycle \(cycle) detached")
        }
    }

    func testWiFiActivityOnTheSameNetworkKeepsTheSnapshot() {
        var activity = homeAirPort()
        activity["Busy"] = true
        activity["BusyUI"] = true
        activity["CHANNEL"] = 149
        activity["BluetoothAudioInUse"] = true
        activity["AWDLRealTimeMode"] = true
        activity["AutoJoinTimestamp"] = Date(timeIntervalSince1970: 1_800_000_000)
        var store = home
        store[airPort("en0")] = activity
        XCTAssertEqual(snapshot(store), snapshot(home))
    }

    func testChangesThatCanMoveALANInterfaceToAnotherNetworkDiscardTheSnapshot() {
        let base = snapshot(home)
        func assertDiscards(_ change: String, _ edit: (inout [String: Any]) -> Void) {
            var store = home
            edit(&store)
            XCTAssertNotEqual(snapshot(store), base, change)
        }
        assertDiscards("Wi-Fi joined another network") { $0[self.airPort("en0")] = self.homeAirPort(ssid: "cafe") }
        assertDiscards("Wi-Fi moved to another access point") {
            $0[self.airPort("en0")] = self.homeAirPort(bssid: [0x0c, 0x83, 0xcc, 0, 0, 9])
        }
        assertDiscards("Wi-Fi turned off") { $0[self.airPort("en0")] = self.homeAirPort(power: false) }
        assertDiscards("Wi-Fi link went down") { $0[self.link("en0")] = ["Active": false] }
        assertDiscards("Wi-Fi interface went away") {
            $0[self.link("en0")] = nil
            $0[self.airPort("en0")] = nil
        }
        assertDiscards("another router took the same address") {
            $0[self.service("WIFI", "IPv4")] = self.homeIPv4(routerMAC: "0c:83:cc:00:00:99")
        }
        assertDiscards("DHCP moved to another router") {
            $0[self.service("WIFI", "IPv4")] = self.homeIPv4(router: "192.168.11.1")
        }
        assertDiscards("Wi-Fi service went away") { $0[self.service("WIFI", "IPv4")] = nil }
        assertDiscards("Ethernet joined a LAN") {
            $0[self.link("en1")] = ["Active": true]
            $0[self.service("WIRED", "IPv4")] = ["InterfaceName": "en1", "Addresses": ["10.0.0.5"], "Router": "10.0.0.1"]
        }
        assertDiscards("a Wi-Fi type interface other than en0 changed") { $0[self.link("awdl0")] = ["Active": false] }
        assertDiscards("a service named no interface") {
            $0[self.service("UNNAMED", "IPv4")] = ["Addresses": ["10.0.0.5"], "Router": "10.0.0.1"]
        }
    }

    func testOnlyBroadcastWiFiAndEthernetInterfacesAreLANInterfaces() throws {
        // remotepairingd's utun reports the Wi-Fi type of the interface it runs over,
        // and it is point-to-point. A detaching interface may no longer be listed.
        var head: UnsafeMutablePointer<ifaddrs>?
        XCTAssertEqual(getifaddrs(&head), 0)
        defer { freeifaddrs(head) }
        var flags = [String: UInt32]()
        var cursor = head
        while let node = cursor {
            flags[String(cString: node.pointee.ifa_name)] = node.pointee.ifa_flags
            cursor = node.pointee.ifa_next
        }
        let broadcast = LANStoreSnapshot.broadcastInterfaces()
        XCTAssertEqual(broadcast, Set(flags.filter { $0.value & UInt32(IFF_BROADCAST) != 0 }.keys))
        for (name, flag) in flags where flag & UInt32(IFF_POINTOPOINT) != 0 || flag & UInt32(IFF_LOOPBACK) != 0 {
            XCTAssertNil(LANStoreSnapshot.lanInterface(named: name, broadcast: broadcast), name)
        }
        XCTAssertNil(LANStoreSnapshot.lanInterface(named: "jika-missing0", broadcast: ["jika-missing0"]))

        let lan = try XCTUnwrap(broadcast.sorted().first { LANStoreSnapshot.lanInterface(named: $0, broadcast: broadcast) != nil },
                                "This Mac has no Wi-Fi or Ethernet interface")
        XCTAssertNil(LANStoreSnapshot.lanInterface(named: lan, broadcast: broadcast.subtracting([lan])))
    }
}
#endif
