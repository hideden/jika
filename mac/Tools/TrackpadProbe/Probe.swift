import Darwin
import Foundation

@main
struct TrackpadProbe {
    typealias Contact = MacVirtualTrackpad.Contact

    static func main() async {
        do {
            switch Array(CommandLine.arguments.dropFirst()) {
            case [], ["--verify"]:
                try verify()
                print("Four-contact descriptor, motion, hold, reversal and release verified offline.")
            case ["--swipe"]:
                guard MacVirtualTrackpad.isSupported else {
                    throw Failure("The experimental build and signed virtual HID device entitlement are required.")
                }
                try await manualSwipe()
                print("Reports sent. Check on the Mac whether Spaces followed the motion, held and reversed.")
            default:
                throw Failure("Use --verify (offline) or --swipe (sends four contacts to this Mac).")
            }
        } catch {
            FileHandle.standardError.write(Data("\(error)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }

    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    static func contacts(displacement: Double) -> [Contact] {
        let y = [0.55, 0.47, 0.45, 0.53]
        return y.indices.map { i in
            Contact(id: UInt8(i), x: 0.40 + 0.11 * Double(i) - displacement, y: y[i])
        }
    }

    /// A minimal independent HID short-item reader checks the bit lengths of the
    /// descriptor actually used by the device, including its global push/pop.
    static func verify() throws {
        struct Globals { var id = 0, size = 0, count = 0 }
        var globals = Globals(), stack: [Globals] = []
        var inputs: [Int: Int] = [:], features: [Int: Int] = [:]
        var cursor = 0
        let descriptor = MacVirtualTrackpad.descriptor
        while cursor < descriptor.count {
            let prefix = descriptor[cursor]
            let length = [0, 1, 2, 4][Int(prefix & 3)]
            cursor += 1
            guard prefix != 0xFE, cursor + length <= descriptor.count else { throw Failure("Malformed descriptor") }
            var value = 0
            for offset in 0..<length { value |= Int(descriptor[cursor + offset]) << (offset * 8) }
            cursor += length
            switch prefix & 0xFC {
            case 0x74: globals.size = value
            case 0x84: globals.id = value
            case 0x94: globals.count = value
            case 0xA4: stack.append(globals)
            case 0xB4:
                guard let restored = stack.popLast() else { throw Failure("Unbalanced global pop") }
                globals = restored
            case 0x80: inputs[globals.id, default: 0] += globals.size * globals.count
            case 0xB0: features[globals.id, default: 0] += globals.size * globals.count
            default: break
            }
        }
        guard stack.isEmpty, inputs == [1: 216], features == [2: 8] else { throw Failure("Report lengths") }

        let start = contacts(displacement: 0), moved = contacts(displacement: 0.28)
        let frames = [start, moved, moved, start, [], []]
        var previous: [Contact] = []
        for (i, points) in frames.enumerated() {
            let scan = UInt16(truncatingIfNeeded: 65_534 + i)
            let bytes = try MacVirtualTrackpad.report(previous: previous, current: points, scan: scan)
            let represented = points.isEmpty ? previous : points
            guard bytes.count == 28, bytes[0] == 1, bytes[25] == represented.count,
                  bytes[26] == UInt8(truncatingIfNeeded: scan), bytes[27] == UInt8(scan >> 8) else {
                throw Failure("Incorrect scan time, count, or report ID in frame \(i)")
            }
            for j in 0..<4 {
                let slot = 1 + j * 6
                guard !represented.isEmpty else {
                    guard bytes[slot..<slot + 6].allSatisfy({ $0 == 0 }) else { throw Failure("Missing idle") }
                    continue
                }
                let x = Int(bytes[slot + 2]) + Int(bytes[slot + 3]) * 256
                let y = Int(bytes[slot + 4]) + Int(bytes[slot + 5]) * 256
                guard bytes[slot] == (points.isEmpty ? 2 : 3), bytes[slot + 1] == j,
                      x == Int((represented[j].x * 32767).rounded()),
                      y == Int((represented[j].y * 32767).rounded()) else { throw Failure("Contact lifecycle") }
            }
            previous = points
        }
        do {
            _ = try MacVirtualTrackpad.report(previous: [], current: [start[0], start[0]], scan: 0)
            throw Failure("Duplicate contact ID accepted")
        } catch MacVirtualTrackpad.DeviceError.invalidContacts {}
    }

    static func manualSwipe() async throws {
        // Keep the cancel handlers alive until the device has actually lifted its fingers.
        for number in [SIGINT, SIGTERM] { signal(number, SIG_IGN) }
        let task = Task {
            let pad = try MacVirtualTrackpad.open()
            defer { pad.close() }
            print("Starting leftward motion, holding, then returning to the starting point.")
            for frame in 0...225 {
                try Task.checkCancellation()
                let progress = min(1, Double(frame) / 75, Double(225 - frame) / 75)
                try pad.send(contacts(displacement: 0.28 * progress))
                try await Task.sleep(for: .milliseconds(16))
            }
            try pad.send([])
        }
        let signals = [SIGINT, SIGTERM].map { number in
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler { task.cancel() }
            source.activate()
            return source
        }
        defer {
            signals.forEach { $0.cancel() }
            for number in [SIGINT, SIGTERM] { signal(number, SIG_DFL) }
        }
        try await task.value
    }
}
