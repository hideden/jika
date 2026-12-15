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
    #if os(macOS)
    @Published private(set) var currentGateways: [LANGateway] = []
    #endif

    private struct Membership {
        let interface: NWInterface
        let ssid: String?
        #if os(macOS)
        let routers: [LANGateway]
        #endif
    }

    private let location = CLLocationManager()
    private var generation = 0
    private var sampling: Task<Void, Never>?
    private var roaming: Task<Void, Never>?
    #if os(macOS)
    private let wifi = CWWiFiClient()
    private var store: SCDynamicStore?
    private static let serviceIP = ["State:/Network/Service/.*/IPv4", "State:/Network/Service/.*/IPv6"]
    private static let watchedState = serviceIP + ["State:/Network/Interface/.*/Link", "State:/Network/Interface/.*/AirPort"]
    private var lanState = LANStoreSnapshot()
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
            MainActor.assumeIsolated { LANConnectionMonitor.shared.networkStateDidChange() }
        }, nil)
        if let store {
            lanState = currentLANState()
            if SCDynamicStoreSetNotificationKeys(store, nil, Self.watchedState as CFArray) {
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
        guard rules.isEnabled else { return false }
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
        #if os(macOS)
        // A router at the same IP can change without an NWPath event, and
        // a newly joined interface may not have a resolved neighbor yet.
        guard canReadSSID || rules.canReadGateways else { return }
        #else
        guard canReadSSID else { return }
        #endif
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
        #if os(macOS)
        if !currentGateways.isEmpty { currentGateways = [] }
        #endif
        guard rules.isEnabled else { return }
        Task { await refresh() }
    }

    #if os(macOS)
    /// Xcode's tunnel to a paired iPhone can reconnect every half minute with a new
    /// address and service. Invalidating on each change withdrew the Bonjour service,
    /// changed its port and cancelled offers in progress on the Wi-Fi interface.
    private func networkStateDidChange() {
        let state = currentLANState()
        guard state != lanState else { return }
        lanState = state
        invalidate()
    }

    private func currentLANState() -> LANStoreSnapshot {
        guard let store, let values = SCDynamicStoreCopyMultiple(store, nil, Self.watchedState as CFArray) as? [String: Any]
        else { return LANStoreSnapshot() }
        let broadcast = LANStoreSnapshot.broadcastInterfaces()
        return LANStoreSnapshot(values) { LANStoreSnapshot.lanInterface(named: $0, broadcast: broadcast) != nil }
    }
    #endif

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
            #if os(macOS)
            let gateways = Set(memberships.flatMap(\.routers)).sorted { ($0.ip, $0.mac) < ($1.ip, $1.mac) }
            let allowed = memberships.filter {
                rules.matches(type: $0.interface.type, ssid: $0.ssid, routers: $0.routers)
            }.map(\.interface)
            if currentGateways != gateways { currentGateways = gateways }
            #else
            let allowed = memberships.filter { rules.matchesSSID(type: $0.interface.type, ssid: $0.ssid) }.map(\.interface)
            #endif
            if !ssids.elementsEqual(currentSSIDs, by: { $0.utf8.elementsEqual($1.utf8) }) { currentSSIDs = ssids }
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
        var routers: [String: Set<String>] = [:]
        if rules.canReadGateways, let store,
           let states = SCDynamicStoreCopyMultiple(store, nil, Self.serviceIP as CFArray) as? [String: [String: Any]] {
            for state in states.values {
                guard let name = state[kSCPropInterfaceName as String] as? String,
                      let addresses = state[kSCPropNetIPv4Addresses as String] as? [String], !addresses.isEmpty,
                      let literal = state[kSCPropNetIPv4Router as String] as? String,
                      let ip = LANInterfaceAddresses.canonicalIP(literal) else { continue }
                // IPv4 and IPv6 service state both use InterfaceName, Addresses and Router.
                routers[name, default: []].insert(ip)
            }
        }
        let wifiNames = canReadSSID ? wifi.interfaceNames() ?? [] : []
        let broadcast = LANStoreSnapshot.broadcastInterfaces()
        return Set(routers.keys).union(wifiNames).sorted().compactMap { name in
            // The same interfaces decide which store changes invalidate the result.
            guard let interface = LANStoreSnapshot.lanInterface(named: name, broadcast: broadcast) else { return nil }
            let ssidBytes = canReadSSID && interface.type == .wifi ? wifi.interface(withName: name)?.ssidData() : nil
            let ssid = ssidBytes.flatMap { String(data: $0, encoding: .utf8) }
            let gateways = LANGatewayNeighbors.resolve(ips: routers[name, default: []], on: interface.index)
            return Membership(interface: interface, ssid: ssid, routers: gateways)
        }
        #else
        let path = wifiPath.currentPath
        guard path.status == .satisfied, path.usesInterfaceType(.wifi) else { return [] }
        let interfaces = path.availableInterfaces.filter { $0.type == .wifi }
        guard let interface = interfaces.first, interfaces.allSatisfy({ $0.index == interface.index }) else { return [] }
        let ssid = canReadSSID ? await NEHotspotNetwork.fetchCurrent()?.ssid : nil
        guard path == wifiPath.currentPath, !Task.isCancelled else { return [] }
        return [Membership(interface: interface, ssid: ssid)]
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

#if os(macOS)
/// The dynamic-store values that can change which LAN a Wi-Fi or wired Ethernet
/// interface reaches. LANConnectionMonitor discards its allowed interfaces only
/// when these change, so a tunnel or an unrelated interface leaves the Bonjour
/// service and the offers in progress alone.
struct LANStoreSnapshot: Equatable {
    /// The AirPort fields that identify the network or show whether the radio is on.
    /// The others (Busy, CHANNEL, Bluetooth audio, AWDL) follow scans and nearby devices.
    static let airPortNetworkFields: Set<String> = ["SSID", "SSID_STR", "BSSID", "Power Status"]

    private var values: [String: NSDictionary] = [:]

    init() {}

    /// `isLANInterface` tells which interfaces the allowed-LAN rules can match.
    init(_ store: [String: Any], isLANInterface: (String) -> Bool) {
        for (key, value) in store {
            guard let state = value as? [String: Any] else { continue }
            // State:/Network/Interface/<name>/Link or AirPort; State:/Network/Service/<id>/IPv4 or IPv6.
            let path = key.split(separator: "/", omittingEmptySubsequences: false)
            let name = path.count == 5 && path[2] == "Interface"
                ? String(path[3]) : state[kSCPropInterfaceName as String] as? String
            // A service that names no interface may still be on the LAN.
            guard name.map(isLANInterface) ?? true else { continue }
            values[key] = (path.last == "AirPort" ? state.filter { Self.airPortNetworkFields.contains($0.key) } : state) as NSDictionary
        }
    }

    /// A Wi-Fi or wired Ethernet interface that can share a LAN with the iPhone. A tunnel,
    /// such as Xcode's to a paired iPhone, reports the type of the interface it runs over,
    /// so the interface must also be listed in `broadcast`.
    static func lanInterface(named name: String, broadcast: Set<String>) -> NWInterface? {
        guard broadcast.contains(name), let interface = IPv6Address("ff02::1%\(name)")?.interface,
              interface.name == name, interface.type == .wifi || interface.type == .wiredEthernet else { return nil }
        return interface
    }

    /// Interfaces with a broadcast link layer. A point-to-point tunnel has none, and
    /// one that is detaching may no longer be listed at all.
    static func broadcastInterfaces() -> Set<String> {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let head else { return [] }
        defer { freeifaddrs(head) }
        var names = Set<String>()
        var cursor: UnsafeMutablePointer<ifaddrs>? = head
        while let node = cursor {
            if node.pointee.ifa_flags & UInt32(IFF_BROADCAST) != 0 { names.insert(String(cString: node.pointee.ifa_name)) }
            cursor = node.pointee.ifa_next
        }
        return names
    }
}
#endif
