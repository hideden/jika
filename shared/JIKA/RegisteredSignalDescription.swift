import Foundation

/// The plaintext of a registered offer or answer. The caller authenticates
/// and decrypts the message before asking this type to unpack it.
struct RegisteredSignalDescription {
    enum Kind { case offer, answer }

    private static let maximumWireBytes = JIKAProtocolSDP.maximumSDPBytes + JIKAProtocolSDP.maximumAttributeBytes
    private static let version: UInt8 = 0x10
    private static let answerFlag: UInt8 = 0x01
    private static let compressedFlag: UInt8 = 0x02
    private static let rejectionFlag: UInt8 = 0x04
    private static let connectionRejectionFlag: UInt8 = 0x08
    private static let headerBytes = 1 + 16 + 8

    let kind: Kind
    let id: UUID
    let issuedAt: Date
    let sdp: String
    var rejectionVersions: [Int]? = nil
    var connectionRejection: PairingIdentity.ConnectionRejectionReason? = nil

    func encodedPayload() -> Data? {
        let timestamp = issuedAt.timeIntervalSinceReferenceDate
        guard timestamp.isFinite else { return nil }
        var flags = Self.version | (kind == .answer ? Self.answerFlag : 0)
        let body: Data
        if let connectionRejection {
            guard kind == .answer, sdp.isEmpty, rejectionVersions == nil else { return nil }
            flags |= Self.connectionRejectionFlag
            body = Data([connectionRejection.rawValue])
        } else if let rejectionVersions {
            guard kind == .answer, sdp.isEmpty, JIKAProtocolVersion.valid(rejectionVersions),
                  let versions = try? JSONEncoder().encode(rejectionVersions),
                  versions.count <= JIKAProtocolSDP.maximumAttributeBytes else { return nil }
            flags |= Self.rejectionFlag
            body = versions
        } else {
            guard Self.fitsSDPLimit(sdp, kind: kind) else { return nil }
            let source = Data(sdp.utf8)
            if let compressed = SignalCompression.compress(source) {
                flags |= Self.compressedFlag
                body = compressed
            } else {
                body = source
            }
        }
        var payload = Data([flags])
        withUnsafeBytes(of: id.uuid) { payload.append(contentsOf: $0) }
        withUnsafeBytes(of: timestamp.bitPattern.bigEndian) { payload.append(contentsOf: $0) }
        payload.append(body)
        return payload
    }

    static func decodePayload(_ payload: Data) -> Self? {
        guard let flags = payload.first,
              flags & ~(answerFlag | compressedFlag | rejectionFlag | connectionRejectionFlag) == version,
              payload.count > headerBytes, payload.count <= headerBytes + maximumWireBytes else { return nil }
        let (uuid, timestamp) = payload.withUnsafeBytes { bytes in
            let uuid = bytes.loadUnaligned(fromByteOffset: 1, as: uuid_t.self)
            let bits = UInt64(bigEndian: bytes.loadUnaligned(fromByteOffset: 17, as: UInt64.self))
            return (uuid, Double(bitPattern: bits))
        }
        guard timestamp.isFinite else { return nil }

        let body = payload.dropFirst(headerBytes)
        let issuedAt = Date(timeIntervalSinceReferenceDate: timestamp)
        let id = UUID(uuid: uuid)
        if flags & connectionRejectionFlag != 0 {
            guard flags == version | answerFlag | connectionRejectionFlag, body.count == 1, let byte = body.first,
                  let reason = PairingIdentity.ConnectionRejectionReason(rawValue: byte) else { return nil }
            return Self(kind: .answer, id: id, issuedAt: issuedAt, sdp: "", connectionRejection: reason)
        }
        if flags & rejectionFlag != 0 {
            guard flags == version | answerFlag | rejectionFlag, body.count <= JIKAProtocolSDP.maximumAttributeBytes,
                  let versions = try? JSONDecoder().decode([Int].self, from: body),
                  JIKAProtocolVersion.valid(versions) else { return nil }
            return Self(kind: .answer, id: id, issuedAt: issuedAt, sdp: "", rejectionVersions: versions)
        }
        let bytes: Data
        if flags & compressedFlag != 0 {
            guard let expanded = SignalCompression.decompress(body, maximumOutputBytes: maximumWireBytes)
            else { return nil }
            bytes = expanded
        } else {
            bytes = body
        }
        let kind: Kind = flags & answerFlag == 0 ? .offer : .answer
        guard let sdp = String(data: bytes, encoding: .utf8), fitsSDPLimit(sdp, kind: kind) else { return nil }
        return Self(kind: kind, id: id, issuedAt: issuedAt, sdp: sdp)
    }

    private static func fitsSDPLimit(_ sdp: String, kind: Kind) -> Bool {
        let size = sdp.utf8.count
        guard size > 0, size <= maximumWireBytes else { return false }
        if size <= JIKAProtocolSDP.maximumSDPBytes { return true }
        // The extra bytes are reserved for the authenticated version attribute.
        switch kind {
        case .offer: return (try? JIKAProtocolSDP.readOffer(sdp)) != nil
        case .answer: return (try? JIKAProtocolSDP.readAnswer(sdp)) != nil
        }
    }
}
