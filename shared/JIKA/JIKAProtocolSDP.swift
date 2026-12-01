import Foundation

/// Unknown SDP attributes are ignored by older WebRTC receivers. Include negotiation
/// in the authenticated SDP and remove our attribute before handing it to WebRTC.
enum JIKAProtocolSDP {
    static let maximumSDPBytes = 64 * 1024
    static let maximumAttributeBytes = 160
    private static let offerAttribute = "a=x-jika-supported-protocol-versions"
    private static let answerAttribute = "a=x-jika-protocol-version"
    private static let replacesAttribute = "a=x-jika-replaces"

    /// Kept inside the signed Offer. Earlier hosts ignore this optional SDP attribute.
    static func registeredOffer(_ sdp: String, supported: [Int], replacing previous: UUID?) throws -> String {
        guard let previous else { return try offer(sdp, supported: supported) }
        let field = replacesAttribute + ":" + previous.uuidString
        // Older hosts count unknown attributes towards the normal WebRTC SDP limit.
        guard sdp.utf8.count + field.utf8.count + 2 <= maximumSDPBytes else {
            return try offer(sdp, supported: supported)
        }
        return try offer(adding(field, to: sdp), supported: supported)
    }

    static func readRegisteredOffer(_ sdp: String) throws -> (sdp: String, supported: [Int]?, replacing: UUID?) {
        let decoded = try readOffer(sdp)
        let (mediaStart, field) = try inspect(decoded.sdp, matching: [replacesAttribute])
        guard let field else { return (decoded.sdp, decoded.supported, nil) }
        let prefix = replacesAttribute + ":"
        guard field.line.hasPrefix(prefix), mediaStart.map({ field.range.location < $0 }) ?? true,
              let previous = UUID(uuidString: String(field.line.dropFirst(prefix.count))) else {
            throw JIKAProtocolVersion.Failure.invalidNegotiation
        }
        let description = (decoded.sdp as NSString).replacingCharacters(in: field.range, with: "")
        guard !description.isEmpty else { throw JIKAProtocolVersion.Failure.invalidNegotiation }
        return (description, decoded.supported, previous)
    }

    static func offer(_ sdp: String, supported: [Int]) throws -> String {
        guard JIKAProtocolVersion.valid(supported) else { throw JIKAProtocolVersion.Failure.invalidNegotiation }
        return try adding(offerAttribute + ":" + supported.map(String.init).joined(separator: ","), to: sdp)
    }

    static func answer(_ sdp: String, selected: Int) throws -> String {
        guard JIKAProtocolVersion.valid([selected]) else { throw JIKAProtocolVersion.Failure.invalidNegotiation }
        return try adding(answerAttribute + ":" + String(selected), to: sdp)
    }

    static func readOffer(_ sdp: String) throws -> (sdp: String, supported: [Int]?) {
        try read(sdp, expecting: offerAttribute)
    }

    static func readAnswer(_ sdp: String) throws -> (sdp: String, selected: Int?) {
        let (description, versions) = try read(sdp, expecting: answerAttribute)
        return (description, versions?.first)
    }

    private static func adding(_ attribute: String, to sdp: String) throws -> String {
        guard !sdp.isEmpty, sdp.utf8.count <= maximumSDPBytes, attribute.utf8.count + 2 <= maximumAttributeBytes else {
            throw JIKAProtocolVersion.Failure.invalidNegotiation
        }
        let (mediaStart, existing) = try inspect(sdp)
        guard existing == nil else { throw JIKAProtocolVersion.Failure.invalidNegotiation }
        let insertion = NSRange(location: mediaStart ?? 0, length: 0)
        return (sdp as NSString).replacingCharacters(in: insertion, with: attribute + "\r\n")
    }

    private static func read(_ sdp: String, expecting name: String) throws -> (String, [Int]?) {
        guard !sdp.isEmpty, sdp.utf8.count <= maximumSDPBytes + maximumAttributeBytes else {
            throw JIKAProtocolVersion.Failure.invalidNegotiation
        }
        let (_, attribute) = try inspect(sdp)
        guard let attribute else {
            guard sdp.utf8.count <= maximumSDPBytes else { throw JIKAProtocolVersion.Failure.invalidNegotiation }
            return (sdp, nil)
        }
        guard attribute.line.hasPrefix(name + ":"),
              attribute.line.utf8.count + 2 <= maximumAttributeBytes else { throw JIKAProtocolVersion.Failure.invalidNegotiation }
        let tokens = attribute.line.dropFirst(name.count + 1).split(separator: ",", omittingEmptySubsequences: false)
        let versions = try tokens.map { token -> Int in
            guard let number = Int(token), token == String(number) else { throw JIKAProtocolVersion.Failure.invalidNegotiation }
            return number
        }
        let description = (sdp as NSString).replacingCharacters(in: attribute.range, with: "")
        guard JIKAProtocolVersion.valid(versions), name != answerAttribute || versions.count == 1,
              !description.isEmpty, description.utf8.count <= maximumSDPBytes else {
            throw JIKAProtocolVersion.Failure.invalidNegotiation
        }
        return (description, versions)
    }

    private struct Attribute {
        let range: NSRange
        let line: String
    }

    private static func inspect(_ sdp: String, matching names: [String] = [offerAttribute, answerAttribute])
        throws -> (mediaStart: Int?, attribute: Attribute?) {
        let text = sdp as NSString
        var start = 0
        var mediaStart: Int?
        var attribute: Attribute?
        while start < text.length {
            var end = 0, contentEnd = 0
            text.getLineStart(nil, end: &end, contentsEnd: &contentEnd, for: NSRange(location: start, length: 0))
            let line = text.substring(with: NSRange(location: start, length: contentEnd - start))
            if mediaStart == nil, line.hasPrefix("m=") { mediaStart = start }
            if names.contains(where: { line.hasPrefix($0) }) {
                guard attribute == nil else { throw JIKAProtocolVersion.Failure.invalidNegotiation }
                attribute = Attribute(range: NSRange(location: start, length: end - start), line: line)
            }
            start = end
        }
        return (mediaStart, attribute)
    }
}
