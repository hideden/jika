import CryptoKit
import Foundation

/// Optical framing for a sealed signaling token. The recipient authenticates the reassembled token.
enum SignalQR {
    enum Kind: String {
        case offer, answer, guestInvitation, guestOffer, guestAnswer, pushPhone, pushMac, keyRegistration, keyGuest, signalServer, handshake

        var title: String {
            switch self {
            case .offer: "Offer"
            case .answer: "Answer"
            case .guestInvitation: L("guest.invitation.title")
            case .guestOffer: L("guest.connection.request")
            case .guestAnswer: L("guest.connection.reply")
            case .pushPhone: L("pairing.iphone.title")
            case .pushMac: L("pairing.mac.title")
            case .keyRegistration: L("pairing.mac.title")
            case .keyGuest: L("guest.invitation.title")
            case .signalServer: L("signal.settings.title")
            case .handshake: L("handshake.invitation")
            }
        }

        var prefix: String {
            switch self {
            case .offer, .answer: "PLS1."
            case .guestInvitation: "JGI2."
            case .guestOffer: "JGO2."
            case .guestAnswer: "JGA2."
            case .pushPhone: "JIPA1P."
            case .pushMac: "JIPA1M."
            case .keyRegistration: "JKXR1."
            case .keyGuest: "JKXG1."
            case .signalServer: "JKS1."
            case .handshake: "JKH1."
            }
        }

        var isPush: Bool { self == .pushPhone || self == .pushMac }
        var isKeyExchange: Bool { self == .keyRegistration || self == .keyGuest }
        var isGuest: Bool { self == .guestInvitation || self == .guestOffer || self == .guestAnswer }
        var usesURLAlphabet: Bool { self != .offer && self != .answer }
    }

    private static let rawKinds: [Kind] = [.guestInvitation, .guestOffer, .guestAnswer, .pushPhone, .pushMac, .keyRegistration, .keyGuest, .signalServer, .handshake]
    private static let maximumPayloadSize = 192 * 1024 - 5

    private static func version(for kind: Kind) -> String {
        if kind.isKeyExchange { return "JIKA4" }
        if kind.isPush { return "JIKA3" }
        return kind.usesURLAlphabet ? "JIKA2" : "JIKA1"
    }
    private static func partSize(for kind: Kind) -> Int {
        // A development build adds its delivery topic to a guest invitation; 1700 still keeps that in one code.
        if kind.isKeyExchange || kind == .handshake { return 1700 }
        return kind.usesURLAlphabet ? 704 : 448
    }
    private static func payloadLimit(for kind: Kind) -> Int { kind.isPush || kind.isKeyExchange || kind == .signalServer || kind == .handshake ? 4096 : maximumPayloadSize }

    private enum FrameError: LocalizedError {
        case invalid, wrongKind(Kind), differentTransfer, corrupt

        var errorDescription: String? {
            switch self {
            case .invalid: return L("qr.scan.connection.hint")
            case .wrongKind(let expected): return L(.qrScanNamedInstructions(expected.title))
            case .differentTransfer: return L("qr.scan.connection.mismatch")
            case .corrupt: return L("qr.scan.data.mismatch")
            }
        }
    }

    static func frames(for token: String, kind: Kind) throws -> [String] {
        guard token.hasPrefix(kind.prefix), token.utf8.count <= payloadLimit(for: kind) + kind.prefix.utf8.count else {
            throw FrameError.invalid
        }
        let payload = token.dropFirst(kind.prefix.count)
        guard validPayload(payload, kind: kind) else { throw FrameError.invalid }
        let bytes = payload.utf8
        let partSize = partSize(for: kind)
        if kind.usesURLAlphabet, bytes.count <= partSize { return [token] }
        let total = (bytes.count + partSize - 1) / partSize
        let transfer = digest(for: payload, kind: kind)
        var frames: [String] = []
        var start = bytes.startIndex
        while start < bytes.endIndex {
            let end = bytes.index(start, offsetBy: partSize, limitedBy: bytes.endIndex) ?? bytes.endIndex
            let chunk = String(decoding: bytes[start..<end], as: UTF8.self)
            frames.append("\(version(for: kind)):\(kind.rawValue):\(transfer):\(frames.count + 1):\(total):\(chunk)")
            start = end
        }
        return frames
    }

    private static func validPayload(_ payload: Substring, kind: Kind) -> Bool {
        if kind.isPush {
            let fields = payload.split(separator: ".", omittingEmptySubsequences: false)
            return fields.count == 2 && !fields[0].isEmpty && fields[1].utf8.count == 86 &&
                fields.allSatisfy { $0.utf8.allSatisfy { validByte($0, kind: .guestInvitation, last: true) } }
        }
        if kind.usesURLAlphabet {
            return !payload.isEmpty && payload.utf8.count % 4 != 1 &&
                payload.utf8.allSatisfy { validByte($0, kind: kind, last: true) }
        }
        // The smallest wire token contains a 64-byte signature, a 32-byte key and a 16-byte tag.
        guard payload.utf8.count.isMultiple(of: 4),
              let bytes = Data(base64Encoded: String(payload)) else { return false }
        return bytes.count > 112
    }

    private static func validByte(_ byte: UInt8, kind: Kind, last: Bool) -> Bool {
        if (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte) { return true }
        if kind.usesURLAlphabet { return byte == 45 || byte == 95 || (kind.isPush && byte == 46) }
        return byte == 43 || byte == 47 || (last && byte == 61)
    }

    private static func digest(for payload: Substring, kind: Kind) -> String {
        var hash = SHA256()
        hash.update(data: Data(kind.rawValue.utf8))
        hash.update(data: Data(payload.utf8))
        return hash.finalize().prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    struct Assembler {
        let kind: Kind
        private var transfer: String?
        private var parts: [Int: String] = [:]
        private(set) var totalCount = 0
        var receivedCount: Int { parts.count }

        init(kind: Kind) { self.kind = kind }

        /// Only the add-Mac scanner accepts both kinds of signed invitation.
        /// Once a multipart scan starts, never mix parts from the two kinds.
        mutating func addRegistration(_ frame: String) throws -> String? {
            guard kind == .keyRegistration || kind == .handshake else { throw FrameError.invalid }
            if receivedCount == 0 {
                let kind = Kind.handshake
                let combined = frame.hasPrefix(kind.prefix) ||
                    frame.hasPrefix("\(SignalQR.version(for: kind)):\(kind.rawValue):")
                self = Assembler(kind: combined ? .handshake : .keyRegistration)
            }
            return try add(frame)
        }

        mutating func add(_ frame: String) throws -> String? {
            let partSize = SignalQR.partSize(for: kind)
            guard frame.utf8.count <= max(partSize, SignalQR.partSize(for: .guestOffer)) + 64 else { throw FrameError.invalid }
            if let rawKind = SignalQR.rawKinds.first(where: { frame.hasPrefix($0.prefix) }) {
                guard rawKind == kind else { throw FrameError.wrongKind(kind) }
                let payload = frame.dropFirst(kind.prefix.count)
                guard payload.utf8.count <= partSize, SignalQR.validPayload(payload, kind: kind) else { throw FrameError.invalid }
                return try addPart(payload, id: SignalQR.digest(for: payload, kind: kind), index: 1, total: 1)
            }
            let fields = frame.split(separator: ":", maxSplits: 5, omittingEmptySubsequences: false)
            guard fields.count == 6, let frameKind = Kind(rawValue: String(fields[1])),
                  fields[0] == SignalQR.version(for: frameKind) else { throw FrameError.invalid }
            guard frameKind == kind else { throw FrameError.wrongKind(kind) }
            let id = fields[2]
            let chunk = fields[5]
            let limit = SignalQR.payloadLimit(for: kind)
            let maximumParts = (limit + partSize - 1) / partSize
            guard id.utf8.count == 24, id.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                  let index = Int(fields[3]), let total = Int(fields[4]),
                  total > (kind.usesURLAlphabet ? 1 : 0), total <= maximumParts, index > 0, index <= total,
                  !chunk.isEmpty, chunk.utf8.count <= partSize,
                  (index == total || chunk.utf8.count == partSize),
                  (index != total || (total - 1) * partSize + chunk.utf8.count <= limit),
                  chunk.utf8.allSatisfy({ SignalQR.validByte($0, kind: kind, last: index == total) })
            else { throw FrameError.invalid }
            return try addPart(chunk, id: String(id), index: index, total: total)
        }

        private mutating func addPart(_ chunk: Substring, id: String, index: Int, total: Int) throws -> String? {
            if let transfer, transfer != id || totalCount != total { throw FrameError.differentTransfer }
            if let previous = parts[index] {
                guard previous == chunk else {
                    self = Assembler(kind: kind)
                    throw FrameError.corrupt
                }
                return nil
            }
            transfer = id
            totalCount = total
            parts[index] = String(chunk)
            guard receivedCount == totalCount else { return nil }
            let payload = (1...totalCount).compactMap { parts[$0] }.joined()[...]
            guard SignalQR.digest(for: payload, kind: kind) == id, SignalQR.validPayload(payload, kind: kind) else {
                self = Assembler(kind: kind)
                throw FrameError.corrupt
            }
            return kind.prefix + payload
        }
    }
}
