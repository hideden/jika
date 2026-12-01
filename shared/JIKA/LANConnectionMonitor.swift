import Combine
import CoreLocation
import Foundation
import Network
#if os(macOS)
import CoreWLAN
import SystemConfiguration
#else
import NetworkExtension
#endif

@MainActor
final class LANConnectionMonitor: NSObject, ObservableObject, CLLocationManagerDelegate {
    static let shared = LANConnectionMonitor()

    @Published var rules: LANConnectionRules {
        didSet {
            guard oldValue != rules else { return }
            invalidate()
            rules.save(in: .standard)
            configureMonitoring()
        }
    }
    @Published private(set) var allowedInterfaces: [NWInterface] = []
    @Published private(set) var currentSSIDs: [String] = []
    @Published private(set) var currentGateways: [String] = []

    private struct Membership {
        let interface: NWInterface
        let ssid: String?
        let routers: [String]
    }

    private let location = CLLocationManager()
    private var generation = 0
    private var sampling: Task<Void, Never>?
    private var roaming: Task<Void, Never>?
    #if os(macOS)
    private let wifi = CWWiFiClient()
    private var store: SCDynamicStore?
    private static let serviceIP = ["State:/Network/Service/.*/IPv4", "State:/Network/Service/.*/IPv6"]
    private var observesSSID = false
    #else
    private let wifiPath = NWPathMonitor(requiredInterfaceType: .wifi)
    @Published private var receivedWiFiPath = false
    #endif

    private override init() {
        rules = .load(from: .standard)
        super.init()
        location.delegate = self
        #if os(macOS)
        wifi.delegate = self
        // The singleton owns the store for its lifetime. DHCP and link changes can
        // arrive even when a path continues to use the same numbered interface.
        store = SCDynamicStoreCreate(nil, "JIKA allowed LANs" as CFString, { _, _, _ in
            MainActor.assumeIsolated { LANConnectionMonitor.shared.invalidate() }
        }, nil)
        if let store {
            let patterns = Self.serviceIP + ["State:/Network/Interface/.*/Link", "State:/Network/Interface/.*/AirPort"]
            if SCDynamicStoreSetNotificationKeys(store, nil, patterns as CFArray) {
                SCDynamicStoreSetDispatchQueue(store, .main)
            }
        }
        #else
        wifiPath.pathUpdateHandler = { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if !self.receivedWiFiPath { self.receivedWiFiPath = true }
                self.invalidate()
            }
        }
        wifiPath.start(queue: .main)
        #endif
        configureMonitoring()
        invalidate()
    }

    private var canReadSSID: Bool {
        guard rules.isEnabled, rules.mode == .ssid else { return false }
        #if os(macOS)
        return location.authorizationStatus == .authorizedAlways
        #else
        return [.authorizedAlways, .authorizedWhenInUse].contains(location.authorizationStatus)
            && location.accuracyAuthorization == .fullAccuracy
        #endif
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        // CLLocationManager delivers delegate calls on its creating thread (main).
        MainActor.assumeIsolated {
            configureMonitoring()
            invalidate()
        }
    }

    private func configureMonitoring() {
        roaming?.cancel()
        roaming = nil
        #if os(macOS)
        if canReadSSID != observesSSID {
            if canReadSSID {
                observesSSID = (try? wifi.startMonitoringEvent(with: .ssidDidChange)) != nil
            } else {
                try? wifi.stopMonitoringEvent(with: .ssidDidChange)
                observesSSID = false
            }
        }
        #endif
        // NWPath need not change when the access point switches to a different SSID.
        // This also covers systems where CoreWLAN does not deliver roam events.
        guard canReadSSID else { return }
        roaming = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                await self?.refresh()
            }
        }
    }

    private func invalidate() {
        generation &+= 1
        sampling?.cancel()
        sampling = nil
        if !allowedInterfaces.isEmpty { allowedInterfaces = [] }
        if !currentSSIDs.isEmpty { currentSSIDs = [] }
        if !currentGateways.isEmpty { currentGateways = [] }
        guard rules.isEnabled else { return }
        Task { await refresh() }
    }

    func refresh() async {
        guard rules.isEnabled else { return }
        #if os(iOS)
        if !receivedWiFiPath {
            // currentPath starts out unsatisfied, even when the phone is already on Wi-Fi.
            await withTaskGroup(of: Void.self) { group in
                group.addTask { @MainActor in
                    for await ready in self.$receivedWiFiPath.values where ready { return }
                }
                group.addTask { try? await Task.sleep(for: .milliseconds(500)) }
                await group.next()
                group.cancelAll()
            }
            guard rules.isEnabled, receivedWiFiPath, !Task.isCancelled else { return }
        }
        #endif
        if let sampling { await sampling.value; return }
        let revision = generation
        let task = Task {
            let memberships = await memberships()
            guard revision == generation, !Task.isCancelled else { return }
            var ssids: [String] = []
            for ssid in memberships.compactMap(\.ssid) where !ssids.contains(where: { $0.utf8.elementsEqual(ssid.utf8) }) {
                ssids.append(ssid)
            }
            let gateways = Set(memberships.flatMap(\.routers)).sorted()
            let allowed = memberships.filter {
                rules.matches(type: $0.interface.type, ssid: $0.ssid, routers: $0.routers)
            }.map(\.interface)
            if !ssids.elementsEqual(currentSSIDs, by: { $0.utf8.elementsEqual($1.utf8) }) { currentSSIDs = ssids }
            if currentGateways != gateways { currentGateways = gateways }
            if allowedInterfaces != allowed { allowedInterfaces = allowed }
            sampling = nil
        }
        sampling = task
        await task.value
    }

    /// Re-read the actual SSID or router before each new Bonjour lookup/accept.
    func permits(_ interface: NWInterface) async -> Bool {
        let revision = generation
        await refresh()
        return revision == generation && rules.isEnabled && !Task.isCancelled
            && allowedInterfaces.contains { $0.index == interface.index && $0.name == interface.name }
    }

    private func memberships() async -> [Membership] {
        #if os(macOS)
        guard let store,
              let states = SCDynamicStoreCopyMultiple(store, nil, Self.serviceIP as CFArray) as? [String: [String: Any]] else { return [] }
        var routers: [String: Set<String>] = [:]
        for state in states.values {
            guard let name = state[kSCPropInterfaceName as String] as? String,
                  let addresses = state[kSCPropNetIPv4Addresses as String] as? [String], !addresses.isEmpty else { continue }
            // The two IP entities both use Addresses and Router; their interface
            // names identify which physical link actually uses this default gateway.
            if routers[name] == nil { routers[name] = [] }
            if let literal = state[kSCPropNetIPv4Router as String] as? String,
               let ip = LANInterfaceAddresses.canonicalIP(literal) {
                routers[name, default: []].insert(ip)
            }
        }
        return routers.keys.sorted().compactMap { name in
            guard let interface = IPv6Address("ff02::1%\(name)")?.interface,
                  interface.name == name, interface.type == .wifi || interface.type == .wiredEthernet else { return nil }
            let ssidBytes = canReadSSID && interface.type == .wifi ? wifi.interface(withName: name)?.ssidData() : nil
            let ssid = ssidBytes.flatMap { String(data: $0, encoding: .utf8) }
            return Membership(interface: interface, ssid: ssid, routers: routers[name, default: []].sorted())
        }
        #else
        let path = wifiPath.currentPath
        guard path.status == .satisfied, path.usesInterfaceType(.wifi) else { return [] }
        let interfaces = path.availableInterfaces.filter { $0.type == .wifi }
        guard let interface = interfaces.first, interfaces.allSatisfy({ $0.index == interface.index }) else { return [] }
        let ssid = canReadSSID ? await NEHotspotNetwork.fetchCurrent()?.ssid : nil
        guard path == wifiPath.currentPath else { return [] }
        let routers: [String] = path.gateways.compactMap { endpoint in
            guard case let .hostPort(host, _) = endpoint,
                  host.interface == nil || host.interface?.index == interface.index else { return nil }
            let bytes: Data
            let family: Int32
            switch host {
            case .ipv4(let address): (bytes, family) = (address.rawValue, AF_INET)
            case .ipv6(let address): (bytes, family) = (address.rawValue, AF_INET6)
            default: return nil
            }
            var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            guard bytes.withUnsafeBytes({ inet_ntop(family, $0.baseAddress, &buffer, socklen_t(buffer.count)) != nil })
            else { return nil }
            return LANInterfaceAddresses.canonicalIP(String(cString: buffer))
        }
        return [Membership(interface: interface, ssid: ssid, routers: routers)]
        #endif
    }
}

#if os(macOS)
extension LANConnectionMonitor: CWEventDelegate {
    nonisolated func ssidDidChangeForWiFiInterface(withName interfaceName: String) {
        Task { @MainActor in invalidate() }
    }
}
#endif
