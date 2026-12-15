import Foundation

/// IPv4 behavior discovery, separate from the live ICE session. The caller
/// supplies a different, unconnected UDP socket for each exchange function.
enum STUNBehaviorTest {
    typealias Endpoint = STUNBinding.Endpoint
    enum Reply {
        case binding(STUNBinding)
        case timeout
        case invalid

        var binding: STUNBinding? {
            guard case .binding(let value) = self else { return nil }
            return value
        }
    }
    typealias Exchange = (_ destination: Endpoint, _ expectedSource: Endpoint, _ change: STUNBinding.Change) -> Reply

    struct Result {
        let publicAddress: String
        var mapping: NATDiagnosis.Mapping = .unknown
        var filtering: NATDiagnosis.Filtering = .unknown
    }

    static func measure(primary a: Endpoint, otherServer: () -> Endpoint?,
                        mapping send: Exchange, filtering check: Exchange,
                        progress: (NATDiagnosis.Stage) -> Void) -> Result? {
        guard let first = send(a, a, .none).binding else { return nil }
        var result = Result(publicAddress: first.mapped.ip)
        progress(.mapping)
        let alternate = first.alternative(to: a)
        let second = alternate.map { Endpoint(ip: $0.ip, port: a.port) } ?? otherServer()
        guard let b = second, b.ip != a.ip, let firstB = send(b, b, .none).binding else { return result }
        let aAlt = alternate.map { Endpoint(ip: a.ip, port: $0.port) }
        let otherB = alternate.flatMap { send($0, $0, .none).binding }
        let otherA = aAlt.flatMap { send($0, $0, .none).binding }
        guard let repeatA = send(a, a, .none).binding,
              let repeatB = send(b, b, .none).binding else { return result }
        result.mapping = NATDiagnosis.classifyMapping(a: first.mapped, b: firstB.mapped,
            aAlt: otherA?.mapped, bAlt: otherB?.mapped, repeatedA: repeatA.mapped, repeatedB: repeatB.mapped)

        // The alternate sources must work for ordinary Bindings. Do not infer
        // restrictive filtering just because a server or its second IP is down.
        guard let alternate, let aAlt, otherA?.origin == aAlt, otherB?.origin == alternate,
              repeatA.alternative(to: a) == alternate, repeatA.mapped == first.mapped,
              repeatB.mapped == firstB.mapped else { return result }

        progress(.filtering)
        guard let baseline = check(a, a, .none).binding, baseline.alternative(to: a) == alternate,
              baseline.mapped.ip == first.mapped.ip else { return result }
        func change(_ flag: STUNBinding.Change, from source: Endpoint) -> NATDiagnosis.Observation {
            switch check(a, source, flag) {
            case .binding(let response):
                return response.origin == source && response.mapped == baseline.mapped ? .received : .invalid
            case .timeout: return .timedOut
            case .invalid: return .invalid
            }
        }
        let both = change(.both, from: alternate)
        let port = change(.port, from: aAlt)
        let control = check(a, a, .none).binding
        result.filtering = NATDiagnosis.classifyFiltering(changedBoth: both, changedPort: port,
            controlsPassed: control?.alternative(to: a) == alternate && control?.mapped == baseline.mapped)
        return result
    }
}
