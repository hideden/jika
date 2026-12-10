import SwiftUI

/// Only peers receiving services from this Mac belong in the title bar.
@MainActor
struct MacConnectedDeviceBadge: View {
    @ObservedObject var model: SessionModel
    @ObservedObject var guests: MacGuestReception
    let openPermissions: () -> Void
    @State private var showing = false

    private enum Peer: Identifiable {
        case registered(String, name: String, icon: String, session: SessionModel)
        case guest(MacGuestReception.Entry)

        var id: String {
            switch self {
            case .registered(let fingerprint, _, _, _): fingerprint
            case .guest(let entry): entry.rowID
            }
        }

        @MainActor var name: String {
            switch self {
            case .registered(_, let name, _, _): name
            case .guest(let entry): entry.name
            }
        }

        var symbol: String {
            switch self {
            case .registered(_, _, let symbol, _): symbol
            case .guest: "person"
            }
        }
    }

    private var peers: [Peer] {
        var result = [Peer]()
        for session in [model] + model.incomingRegisteredSessions {
            guard let fingerprint = session.registeredScreenPeer else { continue }
            let known = model.personalDevices.first { $0.id == fingerprint }
            let device = model.terminalPeople.lazy.compactMap { $0.devices.first { $0.id == fingerprint } }.first
            let name = session.peerDisplayName ?? known?.name ?? device?.displayName ?? L(.deviceGeneratedName(String(fingerprint.prefix(8))))
            let icon = known.map { $0.kind == .mac ? "laptopcomputer" : "iphone" } ?? "display.2"
            result.append(.registered(fingerprint, name: name, icon: icon, session: session))
        }
        result += guests.connected.filter { $0.model.isHost }.map(Peer.guest)
        return result
    }

    var body: some View {
        let peers = peers
        if let first = peers.first {
            let title = peers.count == 1 ? first.name : L(.deviceConnectedCount(peers.count))
            Button { showing.toggle() } label: {
                HStack(spacing: 6) {
                    Circle().fill(JIKAStyle.brandGreen).frame(width: 6, height: 6)
                    Image(systemName: peers.count == 1 ? first.symbol : "rectangle.connected.to.line.below")
                    Text(verbatim: title).lineLimit(1).truncationMode(.middle)
                }
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(JIKAStyle.brandGreen)
                .padding(.horizontal, 9).frame(height: 24)
                .background(JIKAStyle.brandGreen.opacity(showing ? 0.24 : 0.12), in: RoundedRectangle(cornerRadius: JIKAStyle.insetRadius))
            }
            .buttonStyle(.plain)
            .frame(maxWidth: 150)
            .fixedSize(horizontal: true, vertical: false)
            .help("connection.incoming.mac.devices")
            .accessibilityLabel("connection.incoming.mac.devices")
            .accessibilityValue(title)
            .accessibilityIdentifier("mac.unified.connectedDevices")
            .popover(isPresented: $showing, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 12) {
                    Text("connection.incoming.mac.title").font(.caption.weight(.semibold)).foregroundStyle(JIKAStyle.muted)
                    if peers.count > 1 {
                        ScrollView { rows(peers) }.frame(height: min(372, CGFloat(peers.count) * 140))
                    } else {
                        rows(peers)
                    }
                    Button {
                        showing = false
                        openPermissions()
                    } label: {
                        HStack {
                            Text("permissions.open")
                            Spacer()
                            Image(systemName: "chevron.right").font(.caption)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).foregroundStyle(JIKAStyle.muted)
                    .accessibilityIdentifier("mac.unified.openPermissions")
                }
                .font(.system(size: 13))
                .padding(14).frame(width: 322)
                .foregroundStyle(JIKAStyle.ink)
                .background(JIKAStyle.raised)
                .preferredColorScheme(.dark)
            }
            .onDisappear { showing = false }
        }
    }

    private func rows(_ peers: [Peer]) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(peers) { peer in
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 9) {
                        ConnectionGlyph(systemName: peer.symbol, connected: true, size: 32)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(verbatim: peer.name).fontWeight(.semibold).lineLimit(2)
                            if let started = startTime(for: peer) {
                                TimelineView(.periodic(from: .now, by: 1)) { tick in
                                    let duration = Duration.seconds(max(0, tick.date.timeIntervalSince(started)))
                                    Text(verbatim: duration.formatted(.time(pattern: .hourMinuteSecond)))
                                }
                                .font(.caption.monospacedDigit()).foregroundStyle(JIKAStyle.muted)
                                .accessibilityLabel("connection.duration")
                            }
                        }
                        Spacer(minLength: 0)
                        Button("connection.disconnect", role: .destructive) {
                            switch peer {
                            case .registered(let id, _, _, _): Task { await model.disconnectRegisteredDevice(id) }
                            case .guest(let entry): guests.remove(entry)
                            }
                        }
                        .buttonStyle(MacDashboardToolbarButton())
                        .accessibilityLabel(L(.connectionDisconnectNamed(peer.name)))
                    }
                    VStack {
                        switch peer {
                        case .registered(let id, _, _, _):
                            MacReceiverServices(model: model, fingerprint: id, showsDisplayPicker: false, layout: .popover)
                        case .guest(let entry):
                            MacGuestServices(guest: entry.model, showsDisplayPicker: false,
                                             showsLevelNotes: false)
                        }
                    }
                    .padding(9)
                    .background(JIKAStyle.surface, in: RoundedRectangle(cornerRadius: JIKAStyle.buttonRadius))
                    .overlay { RoundedRectangle(cornerRadius: JIKAStyle.buttonRadius).strokeBorder(JIKAStyle.separator) }
                }
            }
        }
    }

    private func startTime(for peer: Peer) -> Date? {
        switch peer {
        case .registered(_, _, _, let session): session.connectedAt
        case .guest(let entry): entry.model.connectedAt
        }
    }
}
