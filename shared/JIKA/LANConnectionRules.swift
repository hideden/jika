import Foundation
import Network

struct LANConnectionRules: Codable, Equatable {
    enum Mode: String, Codable, CaseIterable {
        case ssid, gateway
    }

    var isEnabled = false
    var mode = Mode.ssid
    private(set) var ssids: [String] = []
    private(set) var gateways: [String] = []

    private static let key = "connection.allowedLANs"

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.isEnabled == rhs.isEnabled && lhs.mode == rhs.mode && lhs.gateways == rhs.gateways &&
            lhs.ssids.elementsEqual(rhs.ssids, by: { $0.utf8.elementsEqual($1.utf8) })
    }

    static func load(from defaults: UserDefaults) -> Self {
        guard let data = defaults.data(forKey: key),
              let rules = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        return rules
    }

    func save(in defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.key) }
    }

    static func normalized(_ value: String, for mode: Mode) -> String? {
        switch mode {
        case .ssid:
            // Spaces, case, and the original Unicode byte sequence are all significant.
            guard (1...32).contains(value.utf8.count),
                  !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
            return value
        case .gateway:
            let literal = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !literal.contains("%") else { return nil }
            return LANInterfaceAddresses.canonicalIP(literal)
        }
    }

    func valueToAdd(_ value: String, for mode: Mode) -> String? {
        guard let value = Self.normalized(value, for: mode) else { return nil }
        let entries = mode == .ssid ? ssids : gateways
        return entries.contains { $0.utf8.elementsEqual(value.utf8) } ? nil : value
    }

    @discardableResult
    mutating func add(_ value: String, for mode: Mode) -> Bool {
        guard let value = valueToAdd(value, for: mode) else { return false }
        switch mode {
        case .ssid:
            ssids.append(value)
        case .gateway:
            gateways.append(value)
        }
        return true
    }

    mutating func remove(_ value: String, for mode: Mode) {
        switch mode {
        case .ssid: ssids.removeAll { $0.utf8.elementsEqual(value.utf8) }
        case .gateway: gateways.removeAll { $0 == value }
        }
    }

    func matches(type: NWInterface.InterfaceType, ssid: String?, routers: [String]) -> Bool {
        guard isEnabled else { return false }
        switch mode {
        case .ssid:
            guard type == .wifi, let ssid, Self.normalized(ssid, for: .ssid) != nil else { return false }
            return ssids.contains { $0.utf8.elementsEqual(ssid.utf8) }
        case .gateway:
            #if os(iOS)
            guard type == .wifi else { return false }
            #else
            guard type == .wifi || type == .wiredEthernet else { return false }
            #endif
            return routers.contains { router in
                guard let ip = Self.normalized(router, for: .gateway) else { return false }
                return gateways.contains(ip)
            }
        }
    }
}
