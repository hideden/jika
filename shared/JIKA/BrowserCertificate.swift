import Combine
import CryptoKit
import CryptoTokenKit
import Foundation
import Security

/// A snapshot of the leaf certificate from this navigation's failed handshake.
struct BrowserCertificate: Equatable {
    let host: String?
    let subject: String?
    let issuer: String?
    let fingerprint: String

    init?(error: NSError) {
        var cause: NSError? = error
        var host: String?
        var seen = Set<ObjectIdentifier>()
        var trust: SecTrust?
        var isTLSFailure = false
        while let current = cause, seen.insert(ObjectIdentifier(current)).inserted {
            if current.domain == NSURLErrorDomain {
                switch URLError.Code(rawValue: current.code) {
                case .secureConnectionFailed, .serverCertificateHasBadDate, .serverCertificateUntrusted,
                     .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid: isTLSFailure = true
                default: break
                }
            }
            if host == nil { host = (current.userInfo[NSURLErrorFailingURLErrorKey] as? URL)?.host }
            if trust == nil, let peer = current.userInfo[NSURLErrorFailingURLPeerTrustErrorKey] as CFTypeRef?,
               CFGetTypeID(peer) == SecTrustGetTypeID() {
                trust = (peer as! SecTrust)
            }
            cause = current.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        guard isTLSFailure, let trust, let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first else { return nil }
        let der = SecCertificateCopyData(leaf) as Data
        self.host = host
        subject = SecCertificateCopySubjectSummary(leaf) as String?
        issuer = Self.issuerName(in: der)
        fingerprint = SHA256.hash(data: der).map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    // Read the issuer Name from the leaf itself. An untrusted peer may omit
    // its issuer certificate, and a normalized Name loses the original case.
    private static func issuerName(in der: Data) -> String? {
        guard let certificate = TKBERTLVRecord(from: der), certificate.tag == 0x30,
              let tbs = TKBERTLVRecord.sequenceOfRecords(from: certificate.value)?.first, tbs.tag == 0x30,
              let fields = TKBERTLVRecord.sequenceOfRecords(from: tbs.value) else { return nil }
        // TBSCertificate begins with optional explicit version, serial, signature, issuer.
        let index = fields.first?.tag == 0xa0 ? 3 : 2
        guard fields.indices.contains(index), fields[index].tag == 0x30,
              let names = TKBERTLVRecord.sequenceOfRecords(from: fields[index].value) else { return nil }
        let attributes = names.flatMap { name -> [String] in
            guard name.tag == 0x31, let group = TKBERTLVRecord.sequenceOfRecords(from: name.value) else { return [] }
            return group.compactMap { attribute in
                guard attribute.tag == 0x30, let pair = TKBERTLVRecord.sequenceOfRecords(from: attribute.value),
                      pair.count == 2, pair[0].tag == 0x06 else { return nil }
                let value = pair[1]
                let encoding: String.Encoding
                switch value.tag {
                case 0x0c: encoding = .utf8
                case 0x12, 0x13, 0x16, 0x1a: encoding = .ascii
                case 0x14: encoding = .isoLatin1
                case 0x1c: encoding = .utf32BigEndian
                case 0x1e: encoding = .utf16BigEndian
                default: return nil
                }
                guard let text = String(data: value.value, encoding: encoding), !text.isEmpty else { return nil }
                let labels = [3: "CN", 6: "C", 7: "L", 8: "ST", 10: "O", 11: "OU"]
                let oid = pair[0].value
                if oid.count == 3, oid.starts(with: [0x55, 0x04]), let last = oid.last, let label = labels[Int(last)] {
                    return "\(label)=\(text)"
                }
                return text
            }
        }
        return attributes.isEmpty ? nil : attributes.joined(separator: ", ")
    }
}

struct BrowserAuthority: Identifiable {
    let certificate: SecCertificate
    let id: String
    let name: String
    var enabled = false
    var der: Data { SecCertificateCopyData(certificate) as Data }

    // Leave room for base64 and the permission envelope in a 20 KiB browser frame.
    static let distributionLimit = 12 * 1024

    static func offered(_ certificates: [Data]) -> [BrowserAuthority] {
        guard certificates.count <= 16, certificates.reduce(0, { $0 + $1.count }) <= distributionLimit else { return [] }
        var seen = Set<String>()
        return certificates.compactMap { der in
            guard let item = BrowserAuthority(der), item.der == der, seen.insert(item.id).inserted else { return nil }
            return item
        }
    }

    static let maximumBytes = 64 * 1024

    init?(_ data: Data) {
        guard !data.isEmpty, data.count <= Self.maximumBytes else { return nil }
        let der: Data
        if data.first == 0x30 {
            der = data
        } else {
            let lines = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isWhitespace)
            guard lines.starts(with: ["-----BEGIN", "CERTIFICATE-----"]),
                  lines.suffix(2).elementsEqual(["-----END", "CERTIFICATE-----"]),
                  let decoded = Data(base64Encoded: lines.dropFirst(2).dropLast(2).joined()) else { return nil }
            der = decoded
        }
        guard let cert = SecCertificateCreateWithData(nil, der as CFData),
              SecCertificateCopyData(cert) as Data == der,
              let issuer = SecCertificateCopyNormalizedIssuerSequence(cert),
              let subject = SecCertificateCopyNormalizedSubjectSequence(cert), issuer == subject,
              Self.isCA(der) else { return nil }
        certificate = cert
        id = SHA256.hash(data: der).map { String(format: "%02X", $0) }.joined(separator: ":")
        name = SecCertificateCopySubjectSummary(cert) as String? ?? id
    }

    // Read the X.509 v3 extensions [3] as OID -> extnValue. An unreadable
    // extension list must never be mistaken for an absent EKU.
    private static func extensions(_ der: Data) -> [Data: Data]? {
        guard let records = TKBERTLVRecord.sequenceOfRecords(from: der), records.count == 1, records[0].tag == 0x30,
              let tbs = TKBERTLVRecord.sequenceOfRecords(from: records[0].value)?.first, tbs.tag == 0x30,
              let fields = TKBERTLVRecord.sequenceOfRecords(from: tbs.value),
              fields.filter({ $0.tag == 0xa3 }).count == 1, let wrapper = fields.last, wrapper.tag == 0xa3,
              let sequences = TKBERTLVRecord.sequenceOfRecords(from: wrapper.value), sequences.count == 1,
              sequences[0].tag == 0x30, let entries = TKBERTLVRecord.sequenceOfRecords(from: sequences[0].value),
              !entries.isEmpty else { return nil }
        var values: [Data: Data] = [:]
        for entry in entries {
            guard entry.tag == 0x30, let parts = TKBERTLVRecord.sequenceOfRecords(from: entry.value),
                  parts.count == 2 || (parts.count == 3 && parts[1].tag == 1),
                  let oid = parts.first, oid.tag == 0x06, values[oid.value] == nil,
                  let octets = parts.last, octets.tag == 0x04 else { return nil }
            values[oid.value] = octets.value
        }
        return values
    }

    private static func isCA(_ der: Data) -> Bool {
        guard let value = extensions(der)?[Data([0x55, 0x1d, 0x13])], // Basic Constraints
              let constraints = TKBERTLVRecord(from: value), constraints.tag == 0x30,
              let ca = TKBERTLVRecord.sequenceOfRecords(from: constraints.value)?.first else { return false }
        return ca.tag == 1 && ca.value == Data([0xff])
    }

    fileprivate static func lacksEKU(_ certificate: SecCertificate) -> Bool {
        guard let values = extensions(SecCertificateCopyData(certificate) as Data) else { return false }
        return values[Data([0x55, 0x1d, 0x25])] == nil // Extended Key Usage (2.5.29.37)
    }
}

@MainActor
final class BrowserAuthorities: ObservableObject {
    @Published private(set) var items: [BrowserAuthority] = []
    private let defaults: UserDefaults
    private let key: String
    private let isCurrent: () -> Bool
    var onTrustChange: (([String]) -> Void)?
    private var revision = 0

    private static func key(_ registration: UUID) -> String { "browser.authorities.v1." + registration.uuidString }

    init(registration: UUID, defaults: UserDefaults, isCurrent: @escaping () -> Bool) {
        self.defaults = defaults
        self.key = Self.key(registration)
        self.isCurrent = isCurrent
    }

    // Remember consent by registration and exact certificate, never by display name.
    func update(_ offered: [BrowserAuthority]) {
        guard isCurrent() else { return }
        let previous = Set(items.filter(\.enabled).map(\.id))
        let saved = Set(defaults.stringArray(forKey: key) ?? [])
        items = offered.map { authority in
            var item = authority
            item.enabled = saved.contains(item.id)
            return item
        }
        let current = Set(items.filter(\.enabled).map(\.id))
        if saved != current || previous != current { save() }
    }

    static func forget(_ registration: UUID, defaults: UserDefaults) {
        defaults.removeObject(forKey: key(registration))
    }

    func setEnabled(_ enabled: Bool, id: String) {
        guard isCurrent(), let index = items.firstIndex(where: { $0.id == id }),
              items[index].enabled != enabled else { return }
        items[index].enabled = enabled
        save()
    }

    private func save() {
        revision += 1
        let enabled = items.filter(\.enabled).map(\.id)
        if enabled.isEmpty { defaults.removeObject(forKey: key) }
        else { defaults.set(enabled, forKey: key) }
        onTrustChange?(enabled.sorted())
    }

    // Evaluate only the additional roots on a separate trust, leaving WebKit's
    // original trust and system handling intact. Never fetch issuers outside the tunnel.
    func validatedTrust(_ original: SecTrust, host: String) async -> SecTrust? {
        let roots = items.filter(\.enabled).map(\.certificate)
        guard !roots.isEmpty, isCurrent(), !host.isEmpty else { return nil }
        let start = revision
        let validated = await Self.evaluate(original, host: host, roots: roots)
        guard start == revision, isCurrent(), !Task.isCancelled else { return nil }
        return validated
    }

    // Chain building and exception creation can synchronously contact trustd.
    private nonisolated static func evaluate(_ original: SecTrust, host: String, roots: [SecCertificate]) async -> SecTrust? {
        guard let chain = SecTrustCopyCertificateChain(original) as? [SecCertificate], !chain.isEmpty else { return nil }
        var result: SecTrust?
        guard SecTrustCreateWithCertificates(chain as CFArray, SecPolicyCreateSSL(true, host as CFString), &result) == errSecSuccess,
              let trust = result, SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess,
              SecTrustSetVerifyDate(trust, Date(timeIntervalSinceReferenceDate: SecTrustGetVerifyTime(original)) as CFDate) == errSecSuccess,
              SecTrustSetAnchorCertificates(trust, roots as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess else { return nil }
        var error: CFError?
        if SecTrustEvaluateWithError(trust, &error) { return trust }

        // SecTrust exceptions cover ALL reported errors. Only use one on this
        // isolated trust object, for this exact chain, and never persist it.
        guard let error, CFErrorGetDomain(error) == kCFErrorDomainOSStatus,
              CFErrorGetCode(error) == errSecInvalidExtendedKeyUsage,
              let path = SecTrustCopyCertificateChain(trust) as? [SecCertificate], path.count >= 2,
              path.first == chain.first, let root = path.last, roots.contains(root),
              BrowserAuthority.lacksEKU(path[0]),
              Self.onlyServerAuthFailure(trust, count: path.count),
              let exceptions = SecTrustCopyExceptions(trust), SecTrustSetExceptions(trust, exceptions),
              SecTrustEvaluateWithError(trust, nil),
              let verified = SecTrustCopyCertificateChain(trust) as? [SecCertificate], verified == path else { return nil }
        return trust
    }

    private nonisolated static func onlyServerAuthFailure(_ trust: SecTrust, count: Int) -> Bool {
        // The diagnostic dictionary layout is not guaranteed by the SDK.
        // Fail closed if it changes or if any other certificate has an error.
        var result = SecTrustResultType.invalid
        guard SecTrustGetTrustResult(trust, &result) == errSecSuccess, result == .recoverableTrustFailure,
              let info = SecTrustCopyResult(trust) as? [String: Any],
              let details = info["TrustResultDetails"] as? [[String: Any]], details.count == count,
              details.dropFirst().allSatisfy({ $0.isEmpty }), var leaf = details.first else { return false }
        // macOS also reports one legacy CSSM status per failed check.
        if let codes = leaf.removeValue(forKey: "StatusCodes") {
            guard codes as? [Int] == [-2147408889] else { return false }
        }
        return leaf.count == 1 && leaf["ServerAuthEKU"] as? Bool == false
    }
}
