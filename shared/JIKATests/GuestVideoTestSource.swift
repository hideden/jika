import CoreMedia
import CoreVideo
import XCTest
@testable import JIKA

enum GuestVideoTestSource {
    static func packets(width: Int, height: Int, count: Int = 1, detailed: Bool = false) async throws -> [Data] {
        let output = Output()
        let encoder = GuestVideoEncoder(onPacket: { output.append($0) }, onError: { output.fail($0) })
        defer { encoder.finish() }

        let deadline = ContinuousClock.now + .seconds(5)
        var index: Int64 = 0
        while ContinuousClock.now < deadline {
            let snapshot = output.snapshot
            if let error = snapshot.error { throw error }
            if snapshot.packets.count >= count { return Array(snapshot.packets.prefix(count)) }

            let buffer = try makeBuffer(width: width, height: height, index: Int(index), detailed: detailed)
            encoder.encode(buffer, at: CMTime(value: index, timescale: 30))
            index += 1
            try await Task.sleep(for: .milliseconds(45))
        }
        XCTFail("Synthetic encoder did not produce \(count) packet(s) at \(width)×\(height)")
        throw EncoderTimeout()
    }

    static func makeBuffer(width: Int, height: Int, index: Int, detailed: Bool = false) throws -> CVPixelBuffer {
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attributes, &buffer)
        XCTAssertEqual(status, kCVReturnSuccess)
        let image = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(image, [])
        defer { CVPixelBufferUnlockBaseAddress(image, []) }

        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(image))
        let rowBytes = CVPixelBufferGetBytesPerRow(image)
        if detailed {
            drawDetailedPattern(into: base, rowBytes: rowBytes, width: width, height: height, index: index)
            return image
        }
        memset(base, 30, rowBytes * height)
        let barWidth = width / 5
        let barStart = (index * 31) % (width - barWidth)
        for y in (height / 5)..<(height * 4 / 5) {
            let bar = base.advanced(by: y * rowBytes + barStart * 4).assumingMemoryBound(to: UInt32.self)
            for offset in 0..<barWidth { bar[offset] = 0xffff_7820 }
        }
        return image
    }

    // Fine, repeatable colour detail yields genuine large H.264 access units. Updating
    // half the image on frame two produces a substantial predictive frame as well.
    private static func drawDetailedPattern(into base: UnsafeMutableRawPointer, rowBytes: Int,
                                            width: Int, height: Int, index: Int) {
        for y in 0..<height {
            let row = base.advanced(by: y * rowBytes).assumingMemoryBound(to: UInt32.self)
            for x in stride(from: 0, to: width, by: 3) {
                var seed = UInt32((y / 3) * width + x / 3)
                if index > 0 && x < width / 2 { seed += 5678 }
                seed ^= seed >> 16
                seed &*= 0x7feb352d
                seed ^= seed >> 15
                seed &*= 0x846ca68b
                seed ^= seed >> 16
                let colour = 0xff00_0000 | (seed & 0x00ff_ffff)
                for column in x..<min(x + 3, width) { row[column] = colour }
            }
        }
    }

    private final class Output: @unchecked Sendable {
        private let lock = NSLock()
        private var packets: [Data] = []
        private var error: Error?

        var snapshot: (packets: [Data], error: Error?) { lock.withLock { (packets, error) } }

        func append(_ packet: Data) { lock.withLock { packets.append(packet) } }
        func fail(_ error: Error) { lock.withLock { self.error = error } }
    }

    private struct EncoderTimeout: Error {}
}
