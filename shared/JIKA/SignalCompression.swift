import Foundation
import zlib

enum SignalCompression {
    // Fixed wire dictionary of common WebRTC SDP field names and literals.
    private static let dictionary = Data([
        "v=0", "o=- 0000000000000000000 2 IN IP4 127.0.0.1", "s=-", "t=0 0", "a=group:BUNDLE 0",
        "a=extmap-allow-mixed", "a=msid-semantic: WMS", "m=application 9 UDP/DTLS/SCTP webrtc-datachannel",
        "c=IN IP4 0.0.0.0", "a=ice-ufrag:", "a=ice-pwd:", "a=ice-options:trickle", "a=fingerprint:sha-256 ",
        "a=setup:actpass", "a=setup:active", "a=mid:0", "a=sctp-port:5000", "a=max-message-size:262144",
        "a=end-of-candidates", "a=candidate:", " 1 udp ", " typ host generation 0 network-id ",
        " typ srflx raddr ", " rport ", " generation 0 network-id ", " typ prflx ", " network-cost "
    ].joined(separator: "\r\n").utf8)

    /// Signaling carries the uncompressed payload when DEFLATE cannot shorten it.
    static func compress(_ source: Data) -> Data? {
        guard source.count > 1 else { return nil }
        var stream = z_stream()
        guard deflateInit2_(&stream, 5, Z_DEFLATED, -MAX_WBITS, 8, Z_DEFAULT_STRATEGY,
                            ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return nil }
        defer { deflateEnd(&stream) }
        guard setDictionary(stream: &stream, operation: deflateSetDictionary) else { return nil }
        return process(source, capacity: source.count - 1, stream: &stream, step: deflate)
    }

    /// Require an entire DEFLATE stream and reserve a byte to detect oversized output.
    /// Callers must authenticate the compressed payload before decoding it.
    static func decompress(_ source: Data, maximumOutputBytes: Int) -> Data? {
        guard !source.isEmpty, maximumOutputBytes > 0, maximumOutputBytes < Int.max else { return nil }
        var stream = z_stream()
        guard inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return nil }
        defer { inflateEnd(&stream) }
        guard setDictionary(stream: &stream, operation: inflateSetDictionary) else { return nil }
        guard let result = process(source, capacity: maximumOutputBytes + 1, stream: &stream, step: inflate),
              result.count <= maximumOutputBytes else { return nil }
        return result
    }

    private static func setDictionary(stream: inout z_stream,
                                      operation: (UnsafeMutablePointer<z_stream>, UnsafePointer<UInt8>, uInt) -> Int32) -> Bool {
        return dictionary.withUnsafeBytes { bytes in
            guard let address = bytes.bindMemory(to: UInt8.self).baseAddress else { return false }
            return operation(&stream, address, uInt(bytes.count)) == Z_OK
        }
    }

    private static func process(_ source: Data, capacity: Int, stream: inout z_stream,
                                step: (UnsafeMutablePointer<z_stream>, Int32) -> Int32) -> Data? {
        guard let inputSize = uInt(exactly: source.count), let outputSize = uInt(exactly: capacity) else { return nil }
        var destination = Data(count: capacity)
        let finished = destination.withUnsafeMutableBytes { output in
            source.withUnsafeBytes { input in
                guard let outputBytes = output.bindMemory(to: UInt8.self).baseAddress,
                      let inputBytes = input.bindMemory(to: UInt8.self).baseAddress else { return false }
                stream.next_in = UnsafeMutablePointer(mutating: inputBytes)
                stream.avail_in = inputSize
                stream.next_out = outputBytes
                stream.avail_out = outputSize
                return step(&stream, Z_FINISH) == Z_STREAM_END && stream.avail_in == 0
            }
        }
        return finished && stream.total_out > 0 ? destination.prefix(Int(stream.total_out)) : nil
    }
}
