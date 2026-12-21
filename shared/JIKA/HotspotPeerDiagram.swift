import SwiftUI

/// Discovery, the signed offer and answer, and the data channel all use the same two devices.
struct HotspotPeerDiagram: View {
    let stage: ConnectionProgress.Stage
    let peerName: String
    var peerSymbol = "desktopcomputer"
    let route: LocalDirectRoute
    var localAddress: String?
    var peerAddress: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var began = Date()

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            endpoint(DeviceConnectionDiagram.localDeviceLabel, symbol: DeviceConnectionDiagram.localDeviceSymbol, address: localAddress)
            VStack(spacing: 7) {
                if !reduceMotion && (stage == .sendingOffer || stage == .receivedAnswer || stage == .connecting) {
                    TimelineView(.animation(minimumInterval: 1 / 24)) { tick in
                        wire(at: tick.date.timeIntervalSince(began))
                    }
                } else {
                    wire(at: 0.8)
                }
                Text(verbatim: route.title)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(JIKAStyle.accentText)
                    .multilineTextAlignment(.center)
            }
            endpoint(peerName, symbol: peerSymbol, address: peerAddress)
        }
        .frame(maxWidth: 620)
        .padding(.horizontal, 8)
        .padding(.vertical, 12)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: [DeviceConnectionDiagram.localDeviceLabel, peerName].formatted(.list(type: .and))))
        .accessibilityValue(Text(verbatim: [route.title, localAddress, peerAddress].compactMap { $0 }.joined(separator: "\n")))
        .accessibilityIdentifier(route == .hotspot ? "connection.hotspot.diagram" : "connection.lan.diagram")
    }

    private func endpoint(_ name: String, symbol: String, address: String?) -> some View {
        VStack(spacing: 7) {
            ConnectionGlyph(systemName: symbol, connected: stage == .connected, size: 42)
            Text(verbatim: name).font(.caption.weight(.medium)).lineLimit(2).truncationMode(.middle)
            if let address {
                Text(verbatim: address).font(.caption2.monospaced()).lineLimit(2).truncationMode(.middle)
            }
        }
        .foregroundStyle(JIKAStyle.muted)
        .multilineTextAlignment(.center)
        .frame(minWidth: 54, idealWidth: 94, maxWidth: 112)
    }

    private func wire(at elapsed: TimeInterval) -> some View {
        let cycle = max(0, elapsed) / 1.55
        let fraction = cycle.truncatingRemainder(dividingBy: 1)
        let packet: (symbol: String, position: Double) = switch stage {
        case .discovering: ("magnifyingglass", 0.5)
        case .preparing, .gathering: ("network", 0.5)
        case .sendingOffer: ("doc.text", fraction)
        case .waitingForAnswer, .acknowledged: ("ellipsis", 0.5)
        case .receivedAnswer: ("doc.text", 1 - fraction)
        case .connecting: ("lock", Int(cycle).isMultiple(of: 2) ? fraction : 1 - fraction)
        case .connected: ("lock.fill", 0.5)
        }
        return GeometryReader { proxy in
            let middle = proxy.size.height / 2
            Path { path in
                path.move(to: CGPoint(x: 0, y: middle))
                path.addLine(to: CGPoint(x: proxy.size.width, y: middle))
            }
            .stroke(stage == .connected ? JIKAStyle.accent : JIKAStyle.accentLine,
                    style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: stage == .connected ? [] : [3, 4]))
            Image(systemName: packet.symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(JIKAStyle.accentText)
                .frame(width: 28, height: 28)
                .background(JIKAStyle.surface, in: Circle())
                .overlay { Circle().strokeBorder(JIKAStyle.accentLine) }
                .position(x: 14 + max(0, proxy.size.width - 28) * packet.position, y: middle)
        }
        .frame(height: 42)
    }
}
