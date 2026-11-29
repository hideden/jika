import Foundation

enum JIKAProtocolVersion {
    // Protocol changes during development up to the JIKA 1.0 release use v1.
    static let current = 1
    static let supported = [current]

    enum Failure: LocalizedError, Equatable {
        case updateLocal, updatePeer, invalidNegotiation

        var errorDescription: String? {
            switch self {
            case .updateLocal: return L("接続先は新しい通信方式を使用しています。この端末のJIKAをアップデートしてください。")
            case .updatePeer: return L("接続先の通信方式が古いため接続できません。相手の端末のJIKAをアップデートしてください。")
            case .invalidNegotiation: return L("通信バージョンの情報が正しくないため、接続を中断しました。")
            }
        }
    }

    // Peers released before negotiation spoke protocol 1 and omitted these fields.
    static func negotiate(_ remote: [Int]?, local: [Int] = supported) throws -> Int {
        let remote = remote ?? [1]
        guard let localMax = local.max(), let remoteMax = remote.max(),
              valid(local), valid(remote) else { throw Failure.invalidNegotiation }
        let available = Set(local)
        if let selected = remote.filter(available.contains).max() { return selected }
        throw remoteMax > localMax ? Failure.updateLocal : Failure.updatePeer
    }

    @discardableResult
    static func validateSelection(_ value: Int?, offered: [Int]? = nil, local: [Int] = supported) throws -> Int {
        let selected = try negotiate([value ?? 1], local: local)
        let offer = offered ?? local
        guard valid(offer), offer.contains(selected) else { throw Failure.invalidNegotiation }
        return selected
    }

    static func valid(_ versions: [Int]) -> Bool {
        // The browser peer decodes JSON numbers as JavaScript safe integers.
        !versions.isEmpty && versions.allSatisfy { (1...9_007_199_254_740_991).contains($0) }
            && Set(versions).count == versions.count
    }
}
