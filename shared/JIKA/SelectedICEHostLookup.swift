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
        let lookup = LocalICERecordQuery()
        let records: Set<String> = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in lookup.start(name, continuation) }
        } onCancel: {
            Task { @MainActor in lookup.finish([]) }
        }
        guard !Task.isCancelled, !records.isEmpty else { return nil }
        return current().selectedICEAddress(from: records)
    }
}

/// WebKit registers one numeric address for each ICE alias. Ask only for this device's
/// authoritative records. A peer or DNS server on the network cannot answer this lookup.
@MainActor
private final class LocalICERecordQuery {
    private var service: DNSServiceRef?
    private var continuation: CheckedContinuation<Set<String>, Never>?
    private var addresses = Set<String>()

    func start(_ name: String, _ continuation: CheckedContinuation<Set<String>, Never>) {
        self.continuation = continuation
        guard !Task.isCancelled else { return finish([]) }
        let status = DNSServiceQueryRecord(&service, DNSServiceFlags(kDNSServiceFlagsReturnIntermediates),
                                           kDNSServiceInterfaceIndexLocalOnly, name, UInt16(kDNSServiceType_ANY),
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
