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
