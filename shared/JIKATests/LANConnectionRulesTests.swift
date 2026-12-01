import Network
import XCTest
@testable import JIKA

final class LANConnectionRulesTests: XCTestCase {
    func testCurrentNetworkCanBeOfferedAgainAfterRemoval() {
        var rules = LANConnectionRules()
        let ssid = "Sample-5G"
        XCTAssertEqual(rules.valueToAdd(ssid, for: .ssid), ssid)
        rules.add(ssid, for: .ssid)
        XCTAssertNil(rules.valueToAdd(ssid, for: .ssid))
        XCTAssertEqual(rules.valueToAdd("SAMPLE-5G", for: .ssid), "SAMPLE-5G")
        rules.remove(ssid, for: .ssid)
        XCTAssertEqual(rules.valueToAdd(ssid, for: .ssid), ssid)

        rules.add("fd10::a", for: .gateway)
        XCTAssertNil(rules.valueToAdd("fd10:0:0:0::a", for: .gateway))
        rules.remove("fd10::a", for: .gateway)
        XCTAssertEqual(rules.valueToAdd("fd10:0:0:0::a", for: .gateway), "fd10::a")
    }

    func testDisabledOrEmptyRulesNeverAllowAConnection() {
        var rules = LANConnectionRules()
        XCTAssertFalse(rules.isEnabled)
        rules.add("Home", for: .ssid)
        XCTAssertFalse(rules.matches(type: .wifi, ssid: "Home", routers: []))
        rules.isEnabled = true
        rules.remove("Home", for: .ssid)
        XCTAssertFalse(rules.matches(type: .wifi, ssid: "Home", routers: []))
    }

    func testSSIDRequiresTheExactBytesOnWiFiAndCannotFallBackToTheRouter() {
        var rules = LANConnectionRules()
        rules.isEnabled = true
        XCTAssertTrue(rules.add("Home ", for: .ssid))
        XCTAssertFalse(rules.add("Home ", for: .ssid))
        XCTAssertTrue(rules.add("Café", for: .ssid))
        XCTAssertTrue(rules.add("192.168.1.1", for: .gateway))
        XCTAssertTrue(rules.matches(type: .wifi, ssid: "Home ", routers: []))
        for ssid in [nil, "Office", "home ", "Home", "Cafe\u{301}"] {
            XCTAssertFalse(rules.matches(type: .wifi, ssid: ssid, routers: ["192.168.1.1"]))
        }
        XCTAssertFalse(rules.matches(type: .wiredEthernet, ssid: "Home ", routers: []))
        XCTAssertFalse(rules.add(String(repeating: "é", count: 17), for: .ssid))
        XCTAssertFalse(rules.add("Home\n", for: .ssid))
        rules.remove("Home ", for: .ssid)
        XCTAssertFalse(rules.matches(type: .wifi, ssid: "Home ", routers: []))
    }

    func testGatewayRequiresNumericAddressOnTheActualSupportedInterface() {
        var rules = LANConnectionRules()
        rules.isEnabled = true
        rules.mode = .gateway
        rules.add("Home", for: .ssid)
        XCTAssertTrue(rules.add(" fd10:0:0:0::a ", for: .gateway))
        XCTAssertEqual(rules.gateways, ["fd10::a"])
        for invalid in ["router.local", "10.0.0.0/8", "127.0.0.1", "0.0.0.0", "224.0.0.1", "fe80::1%en0"] {
            XCTAssertFalse(rules.add(invalid, for: .gateway))
        }
        XCTAssertTrue(rules.matches(type: .wifi, ssid: nil, routers: ["fd10::a"]))
        XCTAssertFalse(rules.matches(type: .wifi, ssid: "Home", routers: ["fd10::b"]))
        XCTAssertFalse(rules.matches(type: .cellular, ssid: nil, routers: ["fd10::a"]))
        #if os(macOS)
        XCTAssertTrue(rules.matches(type: .wiredEthernet, ssid: nil, routers: ["fd10::a"]))
        #else
        XCTAssertFalse(rules.matches(type: .wiredEthernet, ssid: nil, routers: ["fd10::a"]))
        #endif
    }

    func testConfigurationPersistsInLocalPreferences() throws {
        let name = "JIKA.allowedLAN.test." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        var rules = LANConnectionRules.load(from: defaults)
        XCTAssertFalse(rules.isEnabled)
        rules.isEnabled = true
        rules.mode = .gateway
        rules.add("10.0.0.254", for: .gateway)
        rules.add("Home", for: .ssid)
        rules.save(in: defaults)
        XCTAssertEqual(LANConnectionRules.load(from: defaults), rules)
    }
}
