import Foundation

/// The only values retained by the UI. Never persist or copy a STUN endpoint,
/// interface identifier, gateway address or the contents of a response.
struct NATDiagnosis: Equatable, Sendable {
    enum Mapping: String, CaseIterable, Sendable {
        case independent = "EIM"
        case address = "ADM"
        case addressPort = "APDM"
        /// Two ordinary STUN servers saw repeatable differences. No port-only test.
        case dependent = "DM"
        case differentIPs = "IP"
        case unknown = "X"
    }

    enum Filtering: String, CaseIterable, Sendable {
        case independent = "EIF"
        case address = "ADF"
        case addressPort = "APDF"
        case unknown = "X"
    }

    struct Gateway: Equatable, Sendable {
        var upnp = false
        var pcp = false
        var natPMP = false
        var differentWAN = false

        var code: String {
            let flags = (upnp ? "U" : "") + (pcp ? "P" : "") + (natPMP ? "N" : "") + (differentWAN ? "W" : "")
            return flags.isEmpty ? "0" : flags
        }
    }

    enum Stage: Sendable { case ipv4, mapping, filtering, ipv6, gateway }

    var ipv4 = false
    var ipv6 = false
    var mapping: Mapping = .unknown
    var filtering: Filtering = .unknown
    var gateway: Gateway?
    var routeChanged = false

    /// J1 is shared with nat-check.html. X = not measured, 0 = no reply.
    var code: String {
        let families = (ipv4 ? "4" : "") + (ipv6 ? "6" : "")
        return ["J1", mapping.rawValue, filtering.rawValue, families.isEmpty ? "0" : families, gateway?.code ?? "X"]
            .joined(separator: "-")
    }

    enum Summary {
        case open, addressOnly, strict, varies, partial, v6Only, noResponse, changed
    }

    var summary: Summary {
        if routeChanged { return .changed }
        guard ipv4 else { return ipv6 ? .v6Only : .noResponse }
        switch (mapping, filtering) {
        case (.unknown, _), (.independent, .unknown): return .partial
        case (.independent, .independent): return .open
        case (.independent, .address): return .addressOnly
        case (.independent, .addressPort): return .strict
        default: return .varies
        }
    }

    typealias Endpoint = STUNPortObservation.Endpoint

    /// Observations from one bound socket. Require both IPs to agree on
    /// whether changing just the destination port changes the mapping.
    static func classifyMapping(a: Endpoint, b: Endpoint, aAlt: Endpoint?, bAlt: Endpoint?,
                                repeatedA: Endpoint, repeatedB: Endpoint) -> Mapping {
        guard a == repeatedA, b == repeatedB else { return .unknown }
        guard a.ip == b.ip else { return .differentIPs }
        guard let aAlt, let bAlt else { return a == b ? .unknown : .dependent }
        guard aAlt.ip == a.ip, bAlt.ip == a.ip else { return .differentIPs }
        if a == aAlt && b == bAlt { return a == b ? .independent : .address }
        // Crossed equalities (A:p == B:q) can be port reuse or a collision.
        // Require four distinct ports before reporting APDM.
        if Set([a.port, b.port, aAlt.port, bAlt.port]).count == 4 { return .addressPort }
        return .unknown
    }

    /// A missing change response is meaningful only with positive controls.
    /// A server that ignores CHANGE-REQUEST is not evidence of a strict NAT.
    enum Observation: Equatable { case received, timedOut, invalid }
    static func classifyFiltering(changedBoth: Observation, changedPort: Observation,
                                  controlsPassed: Bool) -> Filtering {
        guard controlsPassed else { return .unknown }
        switch (changedBoth, changedPort) {
        case (.received, .received): return .independent
        case (.timedOut, .received): return .address
        case (.timedOut, .timedOut): return .addressPort
        default: return .unknown
        }
    }
}
