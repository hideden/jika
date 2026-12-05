import Foundation
import Network

#if os(macOS)
struct LANGateway: Codable, Hashable {
    let ip: String
    let mac: String

    init?(ip: String, mac: String) {
        let literal = ip.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = mac.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: ":").split(separator: ":", omittingEmptySubsequences: false)
        let bytes = parts.compactMap { part -> UInt8? in
            guard part.utf8.count == 2, part.allSatisfy(\.isHexDigit) else { return nil }
            return UInt8(part, radix: 16)
        }
        guard !literal.contains("%"), let ip = LANInterfaceAddresses.canonicalIP(literal),
              parts.count == 6, bytes.count == 6, bytes[0] & 1 == 0,
              bytes.contains(where: { $0 != 0 }), bytes != [2, 0, 0, 0, 0, 0] else { return nil }
        self.ip = ip
        self.mac = bytes.map { String(format: "%02x", $0) }.joined(separator: ":")
    }

    var displayName: String { "\(ip) · \(mac)" }
}

#endif

struct LANConnectionRules: Codable, Equatable {
    var isEnabled = false
    private(set) var ssids: [String] = []
    static let key = "connection.allowedLANs"

    init() {}

    #if os(macOS)
    var gatewayAccessGranted = false
    private(set) var gateways: [LANGateway] = []
    private(set) var legacyGatewayIPs: [String] = []
    var canReadGateways: Bool { isEnabled && gatewayAccessGranted }

    private enum CodingKeys: String, CodingKey {
        case isEnabled, gatewayAccessGranted, ssids
        case legacyGatewayIPs = "gateways"
        case gateways = "gatewayIdentities"
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        isEnabled = try values.decode(Bool.self, forKey: .isEnabled)
        ssids = try values.decode([String].self, forKey: .ssids)
        legacyGatewayIPs = try values.decodeIfPresent([String].self, forKey: .legacyGatewayIPs) ?? []
        gatewayAccessGranted = try values.decodeIfPresent(Bool.self, forKey: .gatewayAccessGranted) ?? false
        for saved in try values.decodeIfPresent([LANGateway].self, forKey: .gateways) ?? [] {
            if let gateway = LANGateway(ip: saved.ip, mac: saved.mac) { add(gateway) }
        }
    }

    #endif

    static func == (lhs: Self, rhs: Self) -> Bool {
        #if os(macOS)
        guard lhs.gatewayAccessGranted == rhs.gatewayAccessGranted, lhs.gateways == rhs.gateways,
              lhs.legacyGatewayIPs == rhs.legacyGatewayIPs else { return false }
        #endif
        return lhs.isEnabled == rhs.isEnabled && lhs.ssids.elementsEqual(rhs.ssids, by: { $0.utf8.elementsEqual($1.utf8) })
    }

    var hasActiveRules: Bool {
        #if os(macOS)
        if canReadGateways && !gateways.isEmpty { return true }
        #endif
        return isEnabled && !ssids.isEmpty
    }

    static func load(from defaults: UserDefaults) -> Self {
        guard let data = defaults.data(forKey: key),
              let rules = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        return rules
    }

    func save(in defaults: UserDefaults) {
        let wasEnabled = Self.load(from: defaults).isEnabled
        guard let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: Self.key)
        if wasEnabled != isEnabled {
            NotificationCenter.default.post(name: .connectionRoutesChanged, object: defaults)
        }
    }

    private func containsSSID(_ value: String) -> Bool {
        ssids.contains { $0.utf8.elementsEqual(value.utf8) }
    }

    func canAddSSID(_ value: String) -> Bool {
        (1...32).contains(value.utf8.count) &&
            !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) && !containsSSID(value)
    }

    @discardableResult
    mutating func addSSID(_ value: String) -> Bool {
        guard canAddSSID(value) else { return false }
        ssids.append(value)
        return true
    }

    mutating func removeSSID(_ value: String) {
        ssids.removeAll { $0.utf8.elementsEqual(value.utf8) }
    }

    func matchesSSID(type: NWInterface.InterfaceType, ssid: String?) -> Bool {
        guard isEnabled, type == .wifi, let ssid else { return false }
        return containsSSID(ssid)
    }

    #if os(macOS)
    @discardableResult
    mutating func add(_ gateway: LANGateway) -> Bool {
        guard !gateways.contains(gateway) else { return false }
        gateways.append(gateway)
        removeLegacyGateway(ip: gateway.ip)
        return true
    }

    mutating func remove(_ gateway: LANGateway) { gateways.removeAll { $0 == gateway } }
    mutating func removeLegacyGateway(ip: String) { legacyGatewayIPs.removeAll { $0 == ip } }

    func matches(type: NWInterface.InterfaceType, ssid: String?, routers: [LANGateway]) -> Bool {
        if matchesSSID(type: type, ssid: ssid) { return true }
        guard canReadGateways, type == .wifi || type == .wiredEthernet else { return false }
        return routers.contains(where: gateways.contains)
    }
    #endif
}
