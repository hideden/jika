#if os(iOS)
import SwiftUI

@MainActor
struct ScreenStreamLiveStats: View {
    let screen: GuestConnectionModel?
    @State private var resolution: String?
    @State private var bandwidth: String?
    @State private var frameRate: String?
    @State private var codec: String?

    var body: some View {
        // One monospaced line on a phone. Larger text falls back to labelled rows.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                value("statistics.video.incoming.bitrate", bandwidth, id: "bandwidth")
                Spacer(minLength: 0)
                value("screen.video.display.frame.rate", frameRate, id: "fps")
                Spacer(minLength: 0)
                value("screen.video.resolution", resolution, id: "resolution")
                Spacer(minLength: 0)
                value("screen.video.codec", codec, id: "codec")
            }
            .font(.caption.monospaced())
            .foregroundStyle(JIKAStyle.muted)
            VStack(spacing: 6) {
                metric("statistics.video.incoming.bitrate", bandwidth, id: "bandwidth")
                metric("screen.video.display.frame.rate", frameRate, id: "fps")
                metric("screen.video.resolution", resolution, id: "resolution")
                metric("screen.video.codec", codec, id: "codec")
            }
            .font(.footnote)
        }
        .task(id: screen.map(ObjectIdentifier.init)) {
            resolution = nil
            bandwidth = nil
            frameRate = nil
            codec = nil
            guard let screen else { return }
            var previous = screen.receivedVideoCounters
            var sampledAt = ProcessInfo.processInfo.systemUptime
            var frameSamples: [(time: TimeInterval, frames: UInt64)] = []
            if let previous { frameSamples.append((sampledAt, previous.presentedFrames)) }
            while !Task.isCancelled {
                resolution = screen.receivedImage.map { "\($0.width) × \($0.height) px" }
                codec = screen.receivedVideoCodec.map { $0 == .hevc ? "HEVC" : "H.264" }
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                let now = ProcessInfo.processInfo.systemUptime
                let elapsed = now - sampledAt
                let current = screen.receivedVideoCounters
                if let previous, let current, elapsed > 0,
                   current.packetBytes >= previous.packetBytes, current.presentedFrames >= previous.presentedFrames {
                    bandwidth = ConnectionDetailsView.rate(Double(current.packetBytes - previous.packetBytes) * 8 / elapsed)
                    // A one-second sample alternates between 0 and 1 when the stream runs at 0.5 fps.
                    frameSamples.append((now, current.presentedFrames))
                    if frameSamples.count > 5 { frameSamples.removeFirst() }
                    if let first = frameSamples.first, now > first.time {
                        let fps = Double(current.presentedFrames - first.frames) / (now - first.time)
                        frameRate = "\(fps.formatted(.number.precision(.fractionLength(0...1)))) fps"
                    }
                } else {
                    bandwidth = nil
                    frameRate = nil
                    frameSamples = current.map { [(now, $0.presentedFrames)] } ?? []
                }
                previous = current
                sampledAt = now
            }
        }
    }

    private func value(_ label: LocalizedStringKey, _ value: String?, id: String) -> some View {
        Text(verbatim: value ?? "—")
            .lineLimit(1)
            .fixedSize()
            .accessibilityLabel(Text(label))
            .accessibilityValue(Text(verbatim: value ?? "—"))
            .accessibilityIdentifier("screen.stats.\(id)")
    }

    private func metric(_ label: LocalizedStringKey, _ value: String?, id: String) -> some View {
        LabeledContent(label) {
            Text(verbatim: value ?? "—").monospacedDigit()
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("screen.stats.\(id)")
    }
}
#endif
