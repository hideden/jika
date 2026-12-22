import Foundation

/// Unknown SDP attributes are ignored by older WebRTC receivers. Include negotiation
/// in the authenticated SDP and remove our attribute before handing it to WebRTC.
enum JIKAProtocolSDP {
    static let maximumSDPBytes = 64 * 1024
    static let maximumAttributeBytes = 160
    private static let offerAttribute = "a=x-jika-supported-protocol-versions"
    private static let answerAttribute = "a=x-jika-protocol-version"
    private static let replacesAttribute = "a=x-jika-replaces"
    private static let hostStopAttribute = "a=x-jika-supports-host-stop"

    /// Kept inside the signed Offer. Earlier hosts ignore this optional SDP attribute.
    static func registeredOffer(_ sdp: String, supported: [Int], replacing previous: UUID?) throws -> String {
        guard let previous else { return try offer(sdp, supported: supported) }
        let field = replacesAttribute + ":" + previous.uuidString
        // Older hosts count unknown attributes towards the normal WebRTC SDP limit.
        // Never let an automatic return lose its ID and look like a new manual connection.
        guard sdp.utf8.count + field.utf8.count + 2 <= maximumSDPBytes else {
            throw JIKAProtocolVersion.Failure.invalidNegotiation
        }
        var description = try adding(field, to: sdp)
        // A legacy viewer only understands the original two refusal codes. Advertise
        // the new code only on handoffs, inside the authenticated session description.
        if description.utf8.count + hostStopAttribute.utf8.count + 2 <= maximumSDPBytes {
            description = try adding(hostStopAttribute, to: description)
        }
        return try offer(description, supported: supported)
    }

    static func readRegisteredOffer(_ sdp: String) throws
        -> (sdp: String, supported: [Int]?, replacing: UUID?, supportsHostStop: Bool) {
        let decoded = try readOffer(sdp)
        let (mediaStart, field) = try inspect(decoded.sdp, matching: [replacesAttribute])
        guard let field else { return (decoded.sdp, decoded.supported, nil, false) }
        let prefix = replacesAttribute + ":"
        guard field.line.hasPrefix(prefix), mediaStart.map({ field.range.location < $0 }) ?? true,
              let previous = UUID(uuidString: String(field.line.dropFirst(prefix.count))) else {
            throw JIKAProtocolVersion.Failure.invalidNegotiation
        }
        var description = (decoded.sdp as NSString).replacingCharacters(in: field.range, with: "")
        let (media, capability) = try inspect(description, matching: [hostStopAttribute])
        if let capability {
            guard capability.line == hostStopAttribute, media.map({ capability.range.location < $0 }) ?? true else {
                throw JIKAProtocolVersion.Failure.invalidNegotiation
            }
            description = (description as NSString).replacingCharacters(in: capability.range, with: "")
        }
        guard !description.isEmpty else { throw JIKAProtocolVersion.Failure.invalidNegotiation }
        return (description, decoded.supported, previous, capability != nil)
    }

    private static let turn = "a=x-jika-turn"

    enum TURNMode: String {
        case available = "1"
        case relay = "1 relay"
    }

    // This attribute is a capability on a direct call. Only an explicitly
    // authorized, fresh ICE generation may carry the second value.
    static func addingTURN(_ mode: TURNMode, to sdp: String) throws -> String {
        let (media, field) = try inspect(sdp, matching: [turn])
        guard media != nil, field == nil else { throw TURNError.negotiation }
        return try adding(turn + ":" + mode.rawValue, to: sdp)
    }

    static func readTURN(_ sdp: String) throws -> (sdp: String, mode: TURNMode?) {
        let (media, field) = try inspect(sdp, matching: [turn])
        guard let field else { return (sdp, nil) }
        let prefix = turn + ":"
        guard let media, field.range.location < media, field.line.hasPrefix(prefix),
              let mode = TURNMode(rawValue: String(field.line.dropFirst(prefix.count))) else {
            throw TURNError.negotiation
        }
        return ((sdp as NSString).replacingCharacters(in: field.range, with: ""), mode)
    }

    private static let resume = "a=x-jika-resume"

    enum ResumePath: String, CaseIterable {
        case host, srflx
    }

    /// Optional, authenticated capability for APNs and iCloud only. A receiver
    /// that has not advertised support is never asked to replace a pending call.
    static func advertisingResume(_ sdp: String, path: ResumePath?) throws -> String {
        try adding(resume + ":1" + (path.map { " " + $0.rawValue } ?? ""), to: sdp)
    }

    static func readResume(_ sdp: String) throws -> (sdp: String, supported: Bool, path: ResumePath?) {
        let (media, field) = try inspect(sdp, matching: [resume])
        guard let field else { return (sdp, false, nil) }
        let prefix = resume + ":1"
        let path = ResumePath.allCases.first { field.line == prefix + " " + $0.rawValue }
        guard let media, field.range.location < media, field.line == prefix || path != nil else {
            throw JIKAProtocolVersion.Failure.invalidNegotiation
        }
        return ((sdp as NSString).replacingCharacters(in: field.range, with: ""), true, path)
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
