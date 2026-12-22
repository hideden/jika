import Combine
import SwiftUI

private extension GuestConnectionModel {
    var connectionKindDescription: String {
        let method: GuestExchangeMethod
        if isManualGuest { method = .manual } else { method = guestKeyMethod == .code ? .code : .qr }
        return L(.guestNamedDetail(method.sourceTitle))
    }
}

@MainActor
struct ConnectionDetailsView: View {
    @StateObject private var metrics: ConnectionMetrics
    fileprivate var isNavigationDestination = false
    private let connected: AnyPublisher<Bool, Never>
    private let startedAt: Date?
    private let peerName: String?
    private let peerSymbol: String
    private let localRoute: LocalDirectRoute?
    private let peerNameUpdates: AnyPublisher<String?, Never>
    private let connectionKind: String
    private let direction: String
    private let signaling: String
    private let localKeys: ConnectionPublicKeys?
    private let peerKeys: ConnectionPublicKeys?
    @Environment(\.dismiss) private var dismiss
    private var stats: ConnectionStatistics? { metrics.sample }
    private var failed: Bool { metrics.failed }
    @State private var livePeerName: String?

    init(model: SessionModel, peerName: String? = nil) {
        self.init(model: model, peerName: peerName, metrics: ConnectionMetrics.forTransport(model.transport))
    }

    fileprivate init(model: SessionModel, peerName: String?, metrics: ConnectionMetrics) {
        self.peerName = peerName
        let peerKind = model.personalDevices.first { $0.id == model.peerPublicKeys?.fingerprint }?.kind
        localRoute = model.localDirectRoute
        switch peerKind {
        case .phone: peerSymbol = "iphone"
        case .mac: peerSymbol = "desktopcomputer"
        case nil: peerSymbol = model.isConnectingToPeer ? "desktopcomputer" : model.localDirectRoute == .hotspot ? "iphone" : "rectangle.connected.to.line.below"
        }
        peerNameUpdates = model.$peerDisplayName.removeDuplicates().eraseToAnyPublisher()
        _metrics = StateObject(wrappedValue: metrics)
        connected = model.$phase.map { $0 == .connected }.removeDuplicates().eraseToAnyPublisher()
        startedAt = model.connectedAt
        connectionKind = L("pairing.device.registered.label")
        direction = model.isConnectingToPeer ? L("connection.direction.outgoing") : L("connection.direction.incoming")
        signaling = model.signalingProtectionDescription
        localKeys = model.localPublicKeys
        peerKeys = model.peerPublicKeys
    }

    init(guest: GuestConnectionModel, peerName: String? = nil) {
        self.init(guest: guest, peerName: peerName, metrics: ConnectionMetrics.forTransport(guest.transport))
    }

    fileprivate init(guest: GuestConnectionModel, peerName: String?, metrics: ConnectionMetrics) {
        self.peerName = peerName
        localRoute = nil
        peerSymbol = guest.isHost ? "rectangle.connected.to.line.below" : "desktopcomputer"
        peerNameUpdates = guest.$peerDisplayName.removeDuplicates().eraseToAnyPublisher()
        _metrics = StateObject(wrappedValue: metrics)
        connected = guest.$phase.map { $0 == .connected }.removeDuplicates().eraseToAnyPublisher()
        startedAt = guest.connectedAt
        connectionKind = guest.connectionKindDescription
        direction = guest.isHost ? L("connection.direction.incoming") : L("connection.direction.outgoing")
        signaling = guest.signalingProtectionDescription
        localKeys = guest.localPublicKeys
        peerKeys = guest.peerPublicKeys
    }

    var body: some View {
        Group {
            if isNavigationDestination {
                form
            } else {
                NavigationStack {
                    form.toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("action.close") { dismiss() }
                                .accessibilityIdentifier("connection.details.close")
                        }
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 480, idealWidth: 790, minHeight: 400, idealHeight: 590)
        #endif
        .onReceive(connected) { if !$0 { dismiss() } }
        .onReceive(peerNameUpdates) { livePeerName = $0 }
        .modifier(ObserveConnectionMetrics(metrics: metrics))
        .accessibilityIdentifier("connection.details")
    }

    private var form: some View {
        #if os(macOS)
        GeometryReader { bounds in detailScrollView(twoColumns: bounds.size.width >= 720) }
        #else
        detailScrollView(twoColumns: false)
        #endif
    }

    private func detailScrollView(twoColumns: Bool) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                summaryHeader
                if twoColumns {
                    HStack(alignment: .top, spacing: 18) {
                        networkColumn.frame(maxWidth: .infinity)
                        securityColumn.frame(maxWidth: .infinity)
                    }
                } else {
                    networkColumn
                    securityColumn
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, twoColumns ? 20 : 8)
            .padding(.bottom, 24)
            .frame(maxWidth: 900)
            .frame(maxWidth: .infinity)
        }
        .disclosureGroupStyle(DetailDisclosureStyle())
        .background(JIKAStyle.canvas)
        .tint(JIKAStyle.accentText)
        .navigationTitle("connection.details.title")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }

    private var localName: String { DeviceConnectionDiagram.localDeviceLabel }

    private var deviceName: String { livePeerName ?? peerName ?? L("device.remote.title") }

    private var summaryHeader: some View {
        VStack(spacing: 14) {
            if let localRoute {
                HotspotPeerDiagram(stage: .connected, peerName: deviceName, peerSymbol: peerSymbol, route: localRoute,
                                   localAddress: stats?.localDiagramIP, peerAddress: stats?.remoteDiagramIP)
            } else {
                ConnectedRouteDiagram(localName: localName, peerName: deviceName, peerSymbol: peerSymbol, stats: stats)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) { summaryBadges }
                VStack(spacing: 6) { summaryBadges }
            }
        }
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity)
        #if os(macOS)
        .padding(.vertical, 18)
        .background(JIKAStyle.surface, in: RoundedRectangle(cornerRadius: JIKAStyle.cardRadius))
        .overlay { RoundedRectangle(cornerRadius: JIKAStyle.cardRadius).strokeBorder(JIKAStyle.separator) }
        #endif
    }

    @ViewBuilder private var summaryBadges: some View {
        if stats == nil { badge(failed ? L("statistics.refreshing") : L("connection.path.checking")) }
        if let stats {
            switch stats.diagramRoute {
            case .localNetwork: badge(L("connection.route.lan") + " · UDP", active: true)
            case .external: badge(L("connection.route.internet") + " · UDP", active: true)
            case .unknown:
                if let path = stats.connectionPath { badge(path, active: true) }
            }
        }
        if let version = stats?.tlsVersion { badge(version) }
        if let rtt = stats?.roundTripTimeSeconds { badge(Self.rtt(rtt)) }
        #if os(macOS)
        if let startedAt {
            TimelineView(.periodic(from: .now, by: 1)) { tick in
                badge(Duration.seconds(max(0, tick.date.timeIntervalSince(startedAt))).formatted(.time(pattern: .hourMinuteSecond)))
            }
            .accessibilityLabel("connection.duration")
        }
        #endif
    }

    private func badge(_ title: String, active: Bool = false) -> some View {
        Text(verbatim: title)
            .font(.caption.weight(.medium)).monospacedDigit()
            .foregroundStyle(active ? JIKAStyle.accentText : JIKAStyle.muted)
            .padding(.horizontal, 9).padding(.vertical, 4)
            .background(active ? JIKAStyle.accentSoft : JIKAStyle.raised, in: Capsule())
    }

    private var networkColumn: some View {
        VStack(alignment: .leading, spacing: 18) {
            detailGroup(L("connection.info")) {
                valueRow(L("connection.method"), connectionKind)
                Divider()
                valueRow(L("direction.title"), direction)
                if let startedAt {
                    Divider()
                    valueRow(L("connection.started"), startedAt.formatted(.dateTime.month().day().hour().minute()))
                    #if os(iOS)
                    Divider()
                    ConnectionElapsedTime(title: L("statistics.elapsed.time"), startedAt: startedAt)
                        .detailCell()
                    #endif
                }
                Divider()
                DisclosureGroup {
                    trafficDetails
                } label: {
                    LabeledContent("statistics.transferred.data") {
                        if let sent = stats?.bytesSent, let received = stats?.bytesReceived {
                            Text(verbatim: "↑ " + Self.bytes(sent) + "　↓ " + Self.bytes(received))
                                .font(.footnote.monospaced()).foregroundStyle(JIKAStyle.muted)
                                .accessibilityLabel(L(.statisticsSentReceived(Self.bytes(sent), Self.bytes(received))))
                        } else {
                            Text(failed ? L("connection.retrying") : stats == nil ? L("statistics.measuring") : L("status.unavailable")).foregroundStyle(JIKAStyle.muted)
                        }
                    }
                }
            }
            detailGroup(L("network.title")) {
                if let stats {
                    endpoint(localName, stats.localCandidate, address: stats.localEndpointAddress, interfaceLabel: L("network.local.ip.candidates"))
                    Divider()
                    endpoint(deviceName, stats.remoteCandidate, address: stats.remoteEndpointAddress, interfaceLabel: L("network.peer.lan.addresses"))
                    Divider()
                    DisclosureGroup {
                        valueRow(L("connection.peer.connection"), stats.connectionState)
                        valueRow("ICE", stats.iceState)
                        valueRow(L("connection.ice.role"), stats.iceRole)
                        valueRow("DTLS", stats.dtlsState)
                        valueRow(L("connection.dtls.role"), stats.dtlsRole)
                        valueRow("SCTP", stats.sctpState)
                    } label: {
                        LabeledContent("connection.webrtc.status") {
                            if let state = stats.connectionState {
                                HStack(spacing: 6) {
                                    if state == "connected" {
                                        Circle().fill(JIKAStyle.accent).frame(width: 7, height: 7)
                                    }
                                    Text(verbatim: Self.connectionStateLabel(state)).foregroundStyle(JIKAStyle.muted)
                                }
                            }
                        }
                    }
                } else {
                    valueRow(L("connection.path"), failed ? L("statistics.refreshing") : L("connection.path.checking"))
                }
            }
        }
    }

    private var trafficDetails: some View {
        VStack(alignment: .leading, spacing: 8) {
            if failed {
                Text("statistics.connection.refreshing").foregroundStyle(JIKAStyle.muted)
                    .padding(.horizontal, 14)
            }
            ConnectionTrafficGrid(stats: stats, failed: failed, idPrefix: "connection.details")
                .padding(.horizontal, 14)
            if stats?.usesTURN == true {
                Text("turn.traffic.hint")
                    .font(.caption).foregroundStyle(JIKAStyle.muted)
                    .padding(.horizontal, 14)
            }
            if let stats, stats.sentAsApplicationPayload || stats.receivedAsApplicationPayload {
                let directions = [stats.sentAsApplicationPayload ? L("action.send") : nil,
                                  stats.receivedAsApplicationPayload ? L("connection.receive") : nil].compactMap { $0 }
                Text(.statisticsDataChannelExplanation(directions.formatted(.list(type: .and))))
                    .font(.caption).foregroundStyle(JIKAStyle.muted)
                    .padding(.horizontal, 14)
            }
            if let available = stats?.availableOutgoingBitsPerSecond {
                Divider()
                valueRow(L("statistics.upload.capacity"), Self.rate(available))
            }
            valueRow(L("statistics.round.trip.time.abbreviation"), stats?.roundTripTimeSeconds.map(Self.rtt))
        }
    }

    private var securityColumn: some View {
        VStack(alignment: .leading, spacing: 18) {
            detailGroup(L("connection.encryption")) {
                valueRow(L("connection.data.channel"), stats?.tlsVersion ?? "DTLS")
                Divider()
                DisclosureGroup {
                    keyValue(L("connection.cipher.suite"), stats?.dtlsCipher)
                    keyValue(L("connection.signaling.protection"), signaling)
                } label: {
                    LabeledContent("connection.cipher.suite") {
                        Text(verbatim: stats?.dtlsCipher ?? L("action.details"))
                            .lineLimit(1).truncationMode(.middle)
                            .font(.footnote.monospaced()).foregroundStyle(JIKAStyle.muted)
                    }
                }
                if stats?.localFingerprint != nil || stats?.remoteFingerprint != nil {
                    Divider()
                    DisclosureGroup("connection.dtls.fingerprints") {
                        keyValue(localName, stats?.localFingerprint)
                        keyValue(deviceName, stats?.remoteFingerprint)
                    }
                }
            }
            detailGroup(L("pairing.public.keys.title")) {
                keys(deviceName, peerKeys)
                Divider()
                keys(localName, localKeys)
            }
        }
    }

    private func detailGroup<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(verbatim: title).font(.subheadline.weight(.semibold)).foregroundStyle(JIKAStyle.muted)
                .padding(.leading, 4)
                .accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 0, content: content)
                .font(.callout).foregroundStyle(JIKAStyle.ink)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(JIKAStyle.surface, in: RoundedRectangle(cornerRadius: JIKAStyle.cardRadius))
                .overlay {
                    RoundedRectangle(cornerRadius: JIKAStyle.cardRadius).strokeBorder(JIKAStyle.separator, lineWidth: 0.75)
                }
        }
    }

    static func connectionStateLabel(_ state: String) -> String {
        switch state {
        case "new": L("connection.stage.preparing")
        case "connecting": L("connection.stage.connecting")
        case "connected": L("connection.state.connected")
        case "disconnected": L("connection.state.disconnected")
        case "failed": L("connection.failed.title")
        case "closed": L("transport.connection.ended.status")
        default: state
        }
    }

    fileprivate static func rtt(_ seconds: Double) -> String {
        "\((seconds * 1000).formatted(.number.precision(.fractionLength(0...1)))) ms"
    }

    static func rate(_ bits: Double) -> String {
        let (divisor, unit): (Double, String) = switch bits {
        case 1_000_000_000...: (1_000_000_000, "Gb/s")
        case 1_000_000...: (1_000_000, "Mb/s")
        case 1_000...: (1_000, "kb/s")
        default: (1, "b/s")
        }
        return "\((bits / divisor).formatted(.number.precision(.fractionLength(0...1)))) \(unit)"
    }

    fileprivate static func bytes(_ count: UInt64) -> String {
        Int64(clamping: count).formatted(.byteCount(style: .decimal, spellsOutZero: false))
    }

    private func valueRow(_ label: String, _ value: String?) -> some View {
        LabeledContent(label) {
            Text(verbatim: value ?? L("status.unavailable")).monospacedDigit().textSelection(.enabled)
                .foregroundStyle(JIKAStyle.muted)
        }
        .detailCell()
    }

    private func keyValue(_ title: String, _ value: String?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: title).font(.caption).foregroundStyle(.secondary)
            Text(verbatim: value ?? L("status.unavailable"))
                .font(.callout.monospaced())
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .detailCell()
    }

    private func endpoint(_ label: String, _ candidate: ConnectionStatistics.Candidate?,
                          address: ConnectionStatistics.EndpointAddress, interfaceLabel: String) -> some View {
        let kind = candidate?.candidateType.map { raw in
            switch raw {
            case "host": L("network.address.host")
            case "srflx": L("network.address.server.reflexive")
            case "prflx": L("network.address.peer.reflexive")
            case "relay": L("connection.route.relayed")
            default: raw
            }
        }
        let link = candidate?.turnTransport ?? candidate?.protocolName?.uppercased()
        let path = [link, kind].compactMap { $0 }.joined(separator: " · ")
        return VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline) {
                    Text(verbatim: label).fontWeight(.semibold)
                    Spacer(minLength: 8)
                    if !path.isEmpty {
                        Text(verbatim: path).font(.caption).foregroundStyle(JIKAStyle.muted)
                            .multilineTextAlignment(.trailing)
                    }
                }
                switch address {
                case .selected(let endpoint):
                    Text("network.connection.ip").font(.caption).foregroundStyle(JIKAStyle.muted)
                    Text(verbatim: endpoint).font(.callout.monospaced()).textSelection(.enabled)
                case .peerSelectedLocal(let endpoint, let observedPort):
                    Text("network.peer.local.ip").font(.caption).foregroundStyle(JIKAStyle.muted)
                    Text(verbatim: endpoint).font(.callout.monospaced()).textSelection(.enabled)
                    if let observedPort {
                        Text(.networkPeerObservedPort(String(observedPort)))
                            .font(.caption.monospacedDigit()).foregroundStyle(JIKAStyle.muted)
                    }
                case .peerObservedLocal(let endpoint, let localPort):
                    Text("network.local.ip.observed").font(.caption).foregroundStyle(JIKAStyle.muted)
                    Text(verbatim: endpoint).font(.callout.monospaced()).textSelection(.enabled)
                    if let localPort {
                        Text(.networkLocalConnectionPort(String(localPort)))
                            .font(.caption.monospacedDigit()).foregroundStyle(JIKAStyle.muted)
                    }
                case .routeSource(let ip, _):
                    Text("network.route.estimated.source.ip").font(.caption).foregroundStyle(JIKAStyle.muted)
                    Text(verbatim: ip).font(.callout.monospaced()).textSelection(.enabled)
                    if let port = candidate?.portLabel {
                        Text(verbatim: port).font(.caption.monospacedDigit()).foregroundStyle(JIKAStyle.muted)
                    }
                case .interfaces, .signaled, .undisclosed:
                    Text("network.connection.ip.unknown").font(.callout)
                    if let port = candidate?.portLabel {
                        Text(verbatim: port).font(.caption.monospacedDigit()).foregroundStyle(JIKAStyle.muted)
                    }
                }
            }
            .detailCell()
            switch address {
            case .interfaces(let addresses), .routeSource(_, let addresses):
                endpointCandidates(interfaceLabel, addresses)
            case .signaled(let addresses):
                endpointCandidates(L("network.exchanged.candidates"), addresses)
            case .selected, .peerSelectedLocal, .peerObservedLocal, .undisclosed:
                EmptyView()
            }
        }
    }

    private func endpointCandidates(_ title: String, _ addresses: [String]) -> some View {
        DisclosureGroup {
            Text(verbatim: addresses.joined(separator: "\n"))
                .font(.callout.monospaced()).textSelection(.enabled)
                .detailCell()
        } label: {
            Text(verbatim: title).font(.caption).foregroundStyle(JIKAStyle.muted)
        }
    }

    private func keys(_ name: String, _ value: ConnectionPublicKeys?) -> some View {
        DisclosureGroup {
            keyValue(L("pairing.fingerprint.title"), value?.fingerprint)
            keyValue(L("pairing.key.signing"), value?.signingKey)
            keyValue(L("pairing.key.agreement"), value?.agreementKey)
        } label: {
            LabeledContent(name) {
                if let fingerprint = value?.fingerprint {
                    Text(verbatim: "\(fingerprint.prefix(8))…\(fingerprint.suffix(4))").font(.caption.monospaced())
                }
            }
        }
    }
}

private extension View {
    func detailCell() -> some View {
        #if os(iOS)
        padding(.horizontal, 16).padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
        #else
        padding(.horizontal, 14).padding(.vertical, 6)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        #endif
    }
}

private struct DetailDisclosureStyle: DisclosureGroupStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                configuration.isExpanded.toggle()
            } label: {
                HStack(spacing: 8) {
                    configuration.label.frame(maxWidth: .infinity, alignment: .leading)
                    Image(systemName: configuration.isExpanded ? "chevron.down" : "chevron.forward")
                        .font(.caption.weight(.semibold)).foregroundStyle(JIKAStyle.tertiary)
                        .accessibilityHidden(true)
                }
                .detailCell()
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(configuration.isExpanded ? L("disclosure.expanded") : L("disclosure.collapsed.state"))
            if configuration.isExpanded {
                Divider()
                configuration.content
            }
        }
    }
}

@MainActor
struct ConnectionStatusSections: View {
    @StateObject private var metrics: ConnectionMetrics
    private let name: String
    private let startedAt: Date?
    private let isVisible: Bool
    private let showsDetailsLink: Bool
    private let localRoute: LocalDirectRoute?
    private let peerSymbol: String
    private let detail: (ConnectionMetrics) -> ConnectionDetailsView

    init(model: SessionModel, peerName: String? = nil, isVisible: Bool = true, showsDetailsLink: Bool = true) {
        _metrics = StateObject(wrappedValue: ConnectionMetrics.forTransport(model.transport))
        name = peerName ?? model.peerDisplayName ?? L("device.remote.title")
        startedAt = model.connectedAt
        localRoute = model.localDirectRoute
        if let kind = model.personalDevices.first(where: { $0.id == model.peerPublicKeys?.fingerprint })?.kind {
            peerSymbol = kind == .mac ? "desktopcomputer" : "iphone"
        } else {
            peerSymbol = model.isConnectingToPeer ? "desktopcomputer" : localRoute == .hotspot ? "iphone" : "rectangle.connected.to.line.below"
        }
        self.isVisible = isVisible
        self.showsDetailsLink = showsDetailsLink
        detail = { ConnectionDetailsView(model: model, peerName: peerName, metrics: $0) }
    }

    init(guest: GuestConnectionModel, peerName: String? = nil, isVisible: Bool = true, showsDetailsLink: Bool = true) {
        _metrics = StateObject(wrappedValue: ConnectionMetrics.forTransport(guest.transport))
        name = peerName ?? guest.peerDisplayName ?? L("device.remote.title")
        startedAt = guest.connectedAt
        localRoute = nil
        peerSymbol = "desktopcomputer"
        self.isVisible = isVisible
        self.showsDetailsLink = showsDetailsLink
        detail = { ConnectionDetailsView(guest: guest, peerName: peerName, metrics: $0) }
    }

    var body: some View {
        #if os(iOS)
        traffic
            .padding(12)
            .phoneCard()
        if showsDetailsLink {
            NavigationLink {
                destination
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "lock")
                        .foregroundStyle(JIKAStyle.accentText)
                        .accessibilityHidden(true)
                    Text("connection.details.title")
                    Spacer(minLength: 4)
                    if let version = metrics.sample?.tlsVersion {
                        Text(verbatim: version).font(.caption.monospaced()).foregroundStyle(JIKAStyle.muted)
                    }
                    Image(systemName: "chevron.forward")
                        .font(.footnote.weight(.semibold)).foregroundStyle(JIKAStyle.tertiary)
                        .accessibilityHidden(true)
                }
                .foregroundStyle(JIKAStyle.ink)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, minHeight: 48)
                .phoneCard()
                .contentShape(RoundedRectangle(cornerRadius: JIKAStyle.cardRadius))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("peer.connection.details")
        }
        #else
        Section {
            traffic
        }
        if showsDetailsLink {
            Section {
                ConnectionDetailsButton(title: L("connection.details.title")) { detail(metrics) }
            }
        }
        #endif
    }

    private var traffic: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let localRoute {
                HotspotPeerDiagram(stage: .connected, peerName: name, peerSymbol: peerSymbol, route: localRoute)
            } else {
            #if os(macOS)
                DeviceConnectionDiagram(localName: DeviceConnectionDiagram.localDeviceLabel, peerName: name, state: .connected)
                    .padding(.bottom, 4)
            #endif
            }
            ConnectionTrafficGrid(stats: metrics.sample, failed: metrics.failed,
                                  idPrefix: "connection.status", startedAt: startedAt, showsElapsed: true)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("connection.status")
        .modifier(ObserveConnectionMetrics(metrics: metrics, enabled: isVisible, includeLANAddresses: false))
    }

    #if os(iOS)
    private var destination: ConnectionDetailsView {
        var view = detail(metrics)
        view.isNavigationDestination = true
        return view
    }
    #endif

}

@MainActor
struct ConnectionLatencyLabel: View {
    @StateObject private var metrics: ConnectionMetrics

    private let includePath: Bool
    private let relayed: Bool

    init(transport: Transport, includePath: Bool = false, relayed: Bool = false) {
        self.includePath = includePath
        self.relayed = relayed
        _metrics = StateObject(wrappedValue: ConnectionMetrics.forTransport(transport))
    }

    static func summary(_ sample: ConnectionStatistics?, includePath: Bool, relayed: Bool) -> String {
        let latency = sample?.roundTripTimeSeconds.map(ConnectionDetailsView.rtt)
        guard includePath else { return latency ?? "— ms" }
        // The selected route is known before the first statistics sample arrives.
        let path = sample?.connectionPath ?? (relayed ? L("connection.route.relayed") : nil)
        let parts = [path, latency].compactMap { $0 }
        return parts.isEmpty ? "— ms" : parts.joined(separator: " · ")
    }

    var body: some View {
        let description = Self.summary(metrics.sample, includePath: includePath, relayed: relayed)
        return Text(verbatim: description)
            .font(.caption.monospaced())
            .accessibilityLabel(includePath ? L("statistics.path.and.latency") : L("statistics.round.trip.time"))
            .accessibilityValue(description)
            .modifier(ObserveConnectionMetrics(metrics: metrics, includeLANAddresses: false))
    }
}

private struct ConnectionElapsedTime: View {
    let title: String
    let startedAt: Date?

    var body: some View {
        if let startedAt {
            TimelineView(.periodic(from: .now, by: 1)) { tick in
                let duration = Duration.seconds(max(0, tick.date.timeIntervalSince(startedAt)))
                LabeledContent(title, value: duration.formatted(.time(pattern: .hourMinuteSecond)))
                    .monospacedDigit()
            }
        } else {
            LabeledContent(title, value: L("status.unavailable"))
        }
    }
}

@MainActor
private struct ConnectionTrafficGrid: View {
    let stats: ConnectionStatistics?
    let failed: Bool
    let idPrefix: String
    var startedAt: Date? = nil
    var showsElapsed = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    #if os(iOS)
    private let columnAlignment: HorizontalAlignment = .center
    private let frameAlignment: Alignment = .center
    private let metricFont = Font.body.monospaced().weight(.semibold)
    #else
    private let columnAlignment: HorizontalAlignment = .leading
    private let frameAlignment: Alignment = .leading
    private let metricFont = Font.callout.monospaced().weight(.semibold)
    #endif

    var body: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                stacked
            } else {
                ViewThatFits(in: .horizontal) {
                    columns
                    stacked
                }
            }
        }
        .monospacedDigit()
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var pendingTotal: String { stats == nil && !failed ? L("statistics.measuring") : L("status.unavailable") }
    private var sentRate: String { rate(stats?.sendBitsPerSecond, counter: stats?.bytesSent) }
    private var receivedRate: String { rate(stats?.receiveBitsPerSecond, counter: stats?.bytesReceived) }
    private var sentTotal: String { stats?.bytesSent.map(ConnectionDetailsView.bytes) ?? pendingTotal }
    private var receivedTotal: String { stats?.bytesReceived.map(ConnectionDetailsView.bytes) ?? pendingTotal }

    private func rate(_ value: Double?, counter: UInt64?) -> String {
        if let value { return ConnectionDetailsView.rate(value) }
        if failed || (stats != nil && counter == nil) { return L("status.unavailable") }
        return L("statistics.measuring")
    }

    private var columns: some View {
        HStack(alignment: .top, spacing: 8) {
            trafficColumn(direction: L("action.send"), symbol: "arrow.up.right", tint: JIKAStyle.accent,
                          speed: sentRate, speedLabel: L("statistics.send.rate"), total: sentTotal, totalLabel: L("statistics.sent.total"),
                          speedID: "send", totalID: "sentTotal")
            #if os(iOS)
            Rectangle().fill(JIKAStyle.separator).frame(width: 1, height: 36)
            #endif
            trafficColumn(direction: L("connection.receive"), symbol: "arrow.down.left", tint: JIKAStyle.muted,
                          speed: receivedRate, speedLabel: L("statistics.receive.rate"), total: receivedTotal, totalLabel: L("statistics.received.total"),
                          speedID: "receive", totalID: "receivedTotal")
            if showsElapsed {
                #if os(iOS)
                Rectangle().fill(JIKAStyle.separator).frame(width: 1, height: 36)
                #endif
                VStack(alignment: columnAlignment, spacing: 5) {
                    Text("connection.duration").font(.caption.weight(.semibold)).foregroundStyle(JIKAStyle.muted)
                    if let startedAt {
                        TimelineView(.periodic(from: .now, by: 1)) { tick in
                            let seconds = max(0, tick.date.timeIntervalSince(startedAt))
                            Text(verbatim: Duration.seconds(seconds).formatted(.time(pattern: seconds >= 3600 ? .hourMinuteSecond : .minuteSecond)))
                        }
                    } else { Text("—") }
                }
                .font(metricFont)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity, alignment: frameAlignment)
                .accessibilityElement(children: .combine).accessibilityIdentifier("connection.status.elapsed")
            }
        }
    }

    private func trafficColumn(direction: String, symbol: String, tint: Color,
                              speed: String, speedLabel: String, total: String, totalLabel: String,
                              speedID: String, totalID: String) -> some View {
        VStack(alignment: columnAlignment, spacing: 5) {
            HStack(spacing: 5) {
                #if os(macOS)
                Image(systemName: symbol).foregroundStyle(tint).accessibilityHidden(true)
                #endif
                Text(verbatim: direction).foregroundStyle(JIKAStyle.muted)
            }
            .font(.caption.weight(.semibold))
            .accessibilityHidden(true)
            cell(speedLabel, speed, id: speedID)
                .font(metricFont)
                .foregroundStyle(JIKAStyle.ink)
            HStack(spacing: 4) {
                Text("statistics.total").accessibilityHidden(true)
                cell(totalLabel, total, id: totalID)
            }
            .font(.caption)
            .foregroundStyle(JIKAStyle.muted)
        }
        .fixedSize(horizontal: true, vertical: false)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: frameAlignment)
    }

    private func cell(_ label: String, _ value: String, id: String) -> some View {
        Text(verbatim: value)
            .accessibilityLabel(label)
            .accessibilityValue(value)
            .accessibilityIdentifier("\(idPrefix).\(id)")
    }

    private var stacked: some View {
        VStack(alignment: .leading, spacing: 6) {
            stackedRow(L("statistics.send.rate"), sentRate, id: "send")
            stackedRow(L("statistics.receive.rate"), receivedRate, id: "receive")
            stackedRow(L("statistics.sent.total"), sentTotal, id: "sentTotal")
            stackedRow(L("statistics.received.total"), receivedTotal, id: "receivedTotal")
            if showsElapsed {
                ConnectionElapsedTime(title: L("connection.duration"), startedAt: startedAt)
                    .accessibilityIdentifier("connection.status.elapsed")
            }
        }
    }

    private func stackedRow(_ label: String, _ value: String, id: String) -> some View {
        LabeledContent(label, value: value)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("\(idPrefix).\(id)")
    }
}

extension ConnectionStatistics.Candidate {
    var portLabel: String? {
        port.map { L(.networkConnectionPort(String($0))) }
    }
}

extension ConnectionStatistics {
    var usesTURN: Bool {
        localCandidate?.candidateType == "relay" || remoteCandidate?.candidateType == "relay"
    }

    var connectionPath: String? {
        guard let local = localCandidate?.candidateType, let remote = remoteCandidate?.candidateType else { return nil }
        let types = Set([local, remote])
        let path: String
        if usesTURN {
            path = L("connection.route.relayed")
            if let link = localCandidate?.turnTransport { return "\(path) · \(link)" }
        } else if types.isSubset(of: ["host", "srflx", "prflx"]) {
            path = types.contains("srflx") ? L("connection.route.direct.external") : L("connection.route.direct")
        } else {
            return nil
        }
        guard let proto = localCandidate?.protocolName?.uppercased(),
              proto == remoteCandidate?.protocolName?.uppercased() else { return path }
        return "\(path) · \(proto)"
    }
}

/// The overview and its details page share one sampling interval and one bitrate baseline.
@MainActor
private final class ConnectionMetrics: ObservableObject {
    @Published private(set) var sample: ConnectionStatistics?
    @Published private(set) var failed = false
    private let transport: Transport
    private var observers: [UUID: Bool] = [:]
    private var task: Task<Void, Never>?

    // The header, overview and detail may be visible together. Sample a peer just once.
    private static let instances = NSMapTable<Transport, ConnectionMetrics>.weakToWeakObjects()

    static func forTransport(_ transport: Transport) -> ConnectionMetrics {
        if let existing = instances.object(forKey: transport) { return existing }
        let metrics = ConnectionMetrics(transport: transport)
        instances.setObject(metrics, forKey: transport)
        return metrics
    }

    private init(transport: Transport) { self.transport = transport }

    func observe(_ id: UUID, includeLANAddresses: Bool) {
        observers[id] = includeLANAddresses
        guard task == nil else { return }
        task = Task {
            var previous: ConnectionStatistics?
            while !Task.isCancelled {
                do {
                    let next = try await transport.connectionStatistics(since: previous,
                        includeLANAddresses: observers.values.contains(true))
                    try Task.checkCancellation()
                    sample = next
                    failed = false
                    previous = next
                } catch {
                    guard !Task.isCancelled else { return }
                    sample = nil
                    failed = true
                    previous = nil
                }
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
    }

    func stop(_ id: UUID) {
        observers.removeValue(forKey: id)
        if observers.isEmpty {
            task?.cancel()
            task = nil
        }
    }
}

@MainActor
private struct ObserveConnectionMetrics: ViewModifier {
    let metrics: ConnectionMetrics
    var enabled = true
    var includeLANAddresses = true
    @Environment(\.scenePhase) private var scenePhase
    @State private var visible = false
    @State private var id = UUID()

    private var canSample: Bool {
        #if os(iOS)
        enabled && scenePhase == .active
        #else
        enabled
        #endif
    }

    func body(content: Content) -> some View {
        content
            .onAppear {
                visible = true
                update(canSample)
            }
            .onChange(of: canSample) { _, allowed in update(visible && allowed) }
            .onDisappear {
                visible = false
                metrics.stop(id)
            }
    }

    private func update(_ allowed: Bool) {
        if allowed { metrics.observe(id, includeLANAddresses: includeLANAddresses) }
        else { metrics.stop(id) }
    }
}
