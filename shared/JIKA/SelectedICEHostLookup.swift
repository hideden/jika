import Foundation
import dnssd

extension LANInterfaceAddresses {
    static func iceHostName(_ value: String) -> String? {
        guard (42...43).contains(value.utf8.count) else { return nil }
        let name = (value.hasSuffix(".") ? String(value.dropLast()) : value).lowercased()
        guard name.hasSuffix(".local") else { return nil }
        let label = String(name.dropLast(6))
        guard let uuid = UUID(uuidString: label), uuid.uuidString.lowercased() == label,
              uuid.uuid.6 >> 4 == 4, uuid.uuid.8 >> 6 == 2 else { return nil }
        return name + "."
    }

    @MainActor
    static func resolvedICEHost(_ candidate: String) async -> String? {
        guard let name = iceHostName(candidate), !Task.isCancelled else { return nil }
        let records = await localICERecords(name, type: UInt16(kDNSServiceType_ANY))
        return current().selectedICEAddress(from: records)
    }

    @MainActor
    static func directICEHost(_ candidate: String, expected: String) async -> String? {
        guard let name = iceHostName(candidate), !Task.isCancelled else { return nil }
        // Ask for the actual RR types. An empty ANY response need not mean that
        // mDNSResponder has no A/AAAA record for the WebKit host name.
        async let ipv4 = localICERecords(name, type: UInt16(kDNSServiceType_A))
        async let ipv6 = localICERecords(name, type: UInt16(kDNSServiceType_AAAA))
        let records = await ipv4.union(ipv6)
        guard !Task.isCancelled else { return nil }
        let ip = records.count == 1 ? records.first.flatMap(canonicalIP) : nil
        // expected was taken from the active TCP socket and its interface was
        // verified. Bridge interfaces need not pass the diagnostics UI's
        // IFF_RUNNING / interface-type filtering on every iOS release.
        let match = ip == expected
        let family = ip.map { $0.contains(":") ? "v6" : "v4" } ?? "none"
        let interface = ip.map(interfaceCategory) ?? (records.isEmpty ? "missing" : "multiple")
        GuestDiagnostics.record("direct.ice.dns scope=local family=\(family) interface=\(interface) match=\(match ? 1 : 0)")
        return match ? expected : nil
    }

    static func interfaceCategory(_ ip: String) -> String {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let head else { return "unknown" }
        defer { freeifaddrs(head) }
        var entry: UnsafeMutablePointer<ifaddrs>? = head
        while let node = entry {
            entry = node.pointee.ifa_next
            guard let name = node.pointee.ifa_name, let address = node.pointee.ifa_addr,
                  [AF_INET, AF_INET6].contains(Int32(address.pointee.sa_family)) else { continue }
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0,
                  canonicalIP(String(cString: buffer)) == ip else { continue }
            let nameString = String(cString: name)
            if nameString.hasPrefix("bridge") { return "bridge" }
            if nameString.hasPrefix("pdp_ip") { return "cellular" }
            if nameString.hasPrefix("utun") { return "tunnel" }
            if nameString.hasPrefix("en") { return "ethernet-or-wifi" }
            return "other"
        }
        return "unassigned"
    }

    @MainActor
    private static func localICERecords(_ name: String, type: UInt16) async -> Set<String> {
        let lookup = LocalICERecordQuery()
        let records: Set<String> = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in lookup.start(name, type: type, continuation) }
        } onCancel: {
            Task { @MainActor in lookup.finish([]) }
        }
        return Task.isCancelled ? [] : records
    }
}

/// WebKit registers one numeric address for each ICE alias. Ask only for this device's
/// authoritative records. A peer or DNS server on the network cannot answer this lookup.
@MainActor
private final class LocalICERecordQuery {
    private var service: DNSServiceRef?
    private var continuation: CheckedContinuation<Set<String>, Never>?
    private var addresses = Set<String>()

    func start(_ name: String, type: UInt16, _ continuation: CheckedContinuation<Set<String>, Never>) {
        self.continuation = continuation
        guard !Task.isCancelled else { return finish([]) }
        let status = DNSServiceQueryRecord(&service, DNSServiceFlags(kDNSServiceFlagsReturnIntermediates),
                                           kDNSServiceInterfaceIndexLocalOnly, name, type,
                                           UInt16(kDNSServiceClass_IN), { _, flags, _, error, _, type, _, length, data, _, context in
            guard let context else { return }
            let query = Unmanaged<LocalICERecordQuery>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated {
                guard error == kDNSServiceErr_NoError else { return query.finish([]) }
                let family: Int32?
                switch (Int(type), Int(length)) {
                case (kDNSServiceType_A, 4): family = AF_INET
                case (kDNSServiceType_AAAA, 16): family = AF_INET6
                default: family = nil
                }
                var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                if let family, let data, inet_ntop(family, data, &buffer, socklen_t(buffer.count)) != nil {
                    let ip = String(cString: buffer)
                    if flags & DNSServiceFlags(kDNSServiceFlagsAdd) != 0 { query.addresses.insert(ip) }
                    else { query.addresses.remove(ip) }
                }
                if flags & DNSServiceFlags(kDNSServiceFlagsMoreComing) == 0 { query.finish(query.addresses) }
            }
        }, Unmanaged.passUnretained(self).toOpaque())
        guard status == kDNSServiceErr_NoError, let service,
              DNSServiceSetDispatchQueue(service, .main) == kDNSServiceErr_NoError else { return finish([]) }
        // Retain the callback context until completion or timeout. Local-only queries normally
        // return a positive or negative answer immediately, even without a network connection.
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(700)) { self.finish([]) }
    }

    func finish(_ result: Set<String>) {
        guard let continuation else { return }
        self.continuation = nil
        if let service {
            DNSServiceRefDeallocate(service)
            self.service = nil
        }
        continuation.resume(returning: result)
    }
}
