import SwiftUI

/// The diagram moves packets along the current signaling step. Only the model can advance it.
struct ConnectionProgressDiagram: View {
    let progress: ConnectionProgress
    let peerName: String
    var peerSymbol = "desktopcomputer"

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        VStack(spacing: 0) {
            if let route = progress.method.localRoute {
                HotspotPeerDiagram(stage: progress.stage, peerName: peerName, peerSymbol: peerSymbol, route: route)
                    .id(progress.stage)
                    .frame(maxWidth: .infinity)
                    .background { SignalMapBackdrop() }
            } else {
                exchangeDiagram
            }

            Divider().overlay(JIKAStyle.separator)
            caption
        }
        .foregroundStyle(JIKAStyle.ink)
        .background(JIKAStyle.surface)
        .clipShape(RoundedRectangle(cornerRadius: JIKAStyle.cardRadius))
        .overlay { RoundedRectangle(cornerRadius: JIKAStyle.cardRadius).strokeBorder(JIKAStyle.separator) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: L(.connectionProgressDeviceTitle(peerName))))
        .accessibilityValue(Text(verbatim: [progress.fallbackCaption, progress.title, progress.caption].compactMap { $0 }.joined(separator: "\n")))
        .accessibilityIdentifier("connection.progress.diagram")
    }

    private var exchangeDiagram: some View {
        GeometryReader { proxy in
            let map = SignalMap(size: proxy.size)
            ZStack {
                SignalWires(progress: progress, map: map, reduceMotion: reduceMotion)
                    .id(progress.diagramStage)
                if progress.showsSTUN {
                    service(L("connection.service.stun.short"), icon: "scope", active: progress.stage == .gathering)
                        .position(map.stun)
                }
                service(progress.showsRelay ? "TURN" : progress.serviceShortName,
                        icon: progress.showsRelay || progress.method == .signaling ? "server.rack" : "cloud",
                        active: progress.showsRelay || progress.diagramStage.usesExchange)
                    .position(map.service)
                endpoint(DeviceConnectionDiagram.localDeviceLabel, symbol: DeviceConnectionDiagram.localDeviceSymbol,
                         at: map.local, nameWidth: map.nameWidth)
                endpoint(peerName, symbol: peerSymbol, at: map.peer, nameWidth: map.nameWidth)
                if progress.diagramStage.usesDirectLink && !progress.showsRelay {
                    centerGlyph(symbol: "lock", active: progress.stage == .connected)
                        .position(x: map.stun.x, y: map.local.y)
                }
            }
            .accessibilityHidden(true)
        }
        .frame(height: 160)
        .background { SignalMapBackdrop() }
    }

    private var caption: some View {
        HStack(alignment: .top, spacing: 10) {
            ConnectionGlyph(systemName: progress.symbol, tint: JIKAStyle.accentText, size: 30)
            ZStack(alignment: .topLeading) {
                // Measure the other relay caption at this width and font size.
                // Wrapping in one step must not move controls below the card.
                if let other = progress.otherRelayCaption {
                    captionText(other).hidden().accessibilityHidden(true)
                }
                captionText(progress)
            }
            Spacer(minLength: 0)
            if !dynamicTypeSize.isAccessibilitySize {
                HStack(spacing: 3) {
                    ForEach(0..<5) { step in
                        Capsule().fill(step <= progress.displayStep ? JIKAStyle.accent : JIKAStyle.separatorStrong)
                            .frame(width: step == progress.displayStep ? 10 : 4, height: 4)
                    }
                }
                .padding(.top, 8)
                .accessibilityHidden(true)
            }
        }
        .padding(12)
    }

    private func captionText(_ state: ConnectionProgress) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: state.title).font(.subheadline.weight(.semibold))
            if let fallback = state.fallbackCaption {
                Text(verbatim: fallback).font(.caption.weight(.medium)).foregroundStyle(JIKAStyle.ink)
            }
            Text(verbatim: state.caption).font(.caption).foregroundStyle(JIKAStyle.muted)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func endpoint(_ name: String, symbol: String, at point: CGPoint, nameWidth: CGFloat) -> some View {
        ZStack {
            ConnectionGlyph(systemName: symbol, connected: progress.stage == .connected, size: 40)
                .position(point)
            Text(verbatim: name).font(.caption2.weight(.medium))
                .foregroundStyle(JIKAStyle.muted).lineLimit(2).truncationMode(.middle)
                .multilineTextAlignment(.center)
                .frame(width: nameWidth, height: 34, alignment: .top)
                .position(x: point.x, y: point.y + 45)
        }
    }

    private func service(_ name: String, icon: String, active: Bool) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon).font(.system(size: 13, weight: .medium))
            Text(verbatim: name).font(.system(size: 12, weight: .semibold, design: .rounded))
        }
        .foregroundStyle(active ? JIKAStyle.accentText : JIKAStyle.muted)
        .padding(.horizontal, 8)
        // The wires end at the default width; a longer translation grows the capsule over them.
        .frame(minWidth: 76, minHeight: 28)
        .fixedSize()
        .background(active ? JIKAStyle.accentSoft : JIKAStyle.raised, in: Capsule())
        .background(JIKAStyle.surface, in: Capsule())
        .overlay { Capsule().strokeBorder(active ? JIKAStyle.accentLine : JIKAStyle.separatorStrong) }
    }
}

extension ConnectionProgress {
    // Both exchanges start at .preparing. Keep showing the current relay step.
    var diagramStage: Stage {
        guard stage != .connected else { return .connected }
        switch relayStep {
        case .request: return .waitingForAnswer
        case .connect: return stage == .connecting ? .connecting : .receivedAnswer
        case nil: return stage
        }
    }

    var displayStep: Int {
        tryingTURN ? Stage.connecting.step : diagramStage.step
    }

    var showsRelay: Bool { relayStep == .connect }
    var showsSTUN: Bool { usesSTUN && !tryingTURN }

    fileprivate var otherRelayCaption: Self? {
        guard stage != .connected, let relayStep else { return nil }
        var other = self
        other.relayStep = relayStep == .request ? .connect : .request
        return other
    }

    var title: String {
        if stage == .connected { return stage.title }
        switch relayStep {
        case .request: return L("turn.progress.requesting")
        case .connect: return L("turn.progress.connecting")
        case nil: return stage.title
        }
    }

    var symbol: String {
        if stage == .connected { return stage.symbol }
        switch relayStep {
        case .request: return "key"
        case .connect: return "server.rack"
        case nil: return stage.symbol
        }
    }

    var fallbackCaption: String? {
        if afterMissingServerReceipt { return L(.connectionDirectFallback(L("signal.settings.title"), serviceName)) }
        guard let fallbackFrom else { return nil }
        return L(.connectionDirectFallback(fallbackFrom.title, serviceName))
    }

    var serviceName: String {
        switch method {
        case .local(let route): route.title
        // Also used inside sentences, so not the capitalised menu label.
        case .push: L("connection.method.push.sentence")
        case .signaling: L("signal.settings.title")
        case .cloud: "iCloud"
        }
    }

    /// Fits the small capsule in the diagram. The captions use the full name.
    var serviceShortName: String {
        switch method {
        case .push: L("connection.service.push.short")
        case .signaling: L("signal.server.short")
        default: serviceName
        }
    }

    var caption: String {
        if tryingTURN && stage == .connected { return L("turn.connected") }
        switch relayStep {
        case .request: return L("turn.connecting")
        case .connect: return L("turn.progress.connecting.hint")
        case nil: break
        }
        return switch stage {
        case .discovering: method.localRoute == .sameNetwork ? L("connection.lan.searching") : L("connection.hotspot.searching")
        case .preparing: L(.connectionProgressMethodHint(serviceName))
        case .gathering where method.localRoute == .sameNetwork: L("connection.lan.address")
        case .gathering where method.localRoute == .hotspot: L("connection.hotspot.address")
        case .gathering: usesSTUN ? L("connection.progress.stun.hint") : L("connection.progress.gathering.hint")
        case .sendingOffer:
            switch method {
            case .local: L("connection.hotspot.sending")
            case .push: L("connection.progress.sending.push.hint")
            case .cloud, .signaling: L(.connectionProgressSendingCandidatesHint(serviceName))
            }
        case .waitingForAnswer:
            switch method {
            case .local(.hotspot): L("connection.hotspot.waiting")
            case .local(.sameNetwork): L("connection.lan.waiting")
            case .push: L("connection.progress.push.accepted.hint")
            case .cloud: L("connection.progress.cloud.saved.hint")
            case .signaling: L("signal.progress.waiting")
            }
        case .acknowledged: L("signal.progress.received")
        case .receivedAnswer: L("connection.progress.candidates.received.hint")
        case .connecting: L("connection.progress.encryption.hint")
        case .connected: L("connection.progress.encrypted.hint")
        }
    }
}

private extension ConnectionProgress.Stage {
    var usesExchange: Bool { self == .sendingOffer || self == .waitingForAnswer || self == .acknowledged || self == .receivedAnswer }
    var usesDirectLink: Bool { self == .connecting || self == .connected }

    var title: String {
        switch self {
        case .discovering: L("connection.stage.preparing")
        case .preparing: L("connection.stage.preparing")
        case .gathering: L("connection.stage.gathering")
        case .sendingOffer: L("connection.stage.sending.offer")
        case .waitingForAnswer: L("exchange.peer.response.waiting")
        case .acknowledged: L("signal.progress.ack")
        case .receivedAnswer: L("connection.stage.answer.received")
        case .connecting: L("connection.stage.connecting")
        case .connected: L("connection.stage.connected")
        }
    }

    var symbol: String {
        switch self {
        case .discovering: "magnifyingglass"
        case .preparing, .gathering: "scope"
        case .sendingOffer: "doc.text"
        case .waitingForAnswer: "ellipsis"
        case .acknowledged: "checkmark.circle"
        case .receivedAnswer: "arrowshape.turn.up.left"
        case .connecting: "lock"
        case .connected: "checkmark"
        }
    }

    var step: Int {
        switch self {
        case .discovering, .preparing, .gathering: 0
        case .sendingOffer: 1
        case .waitingForAnswer, .acknowledged: 2
        case .receivedAnswer: 3
        case .connecting, .connected: 4
        }
    }
}

private struct SignalMap {
    let local: CGPoint
    let peer: CGPoint
    let stun: CGPoint
    let service: CGPoint
    let nameWidth: CGFloat

    enum Link: CaseIterable { case localSTUN, peerSTUN, localService, peerService, direct }

    init(size: CGSize) {
        let inset = min(max(size.width * 0.14, 34), 76)
        let axis = size.height * 0.45
        local = .init(x: inset, y: axis)
        peer = .init(x: size.width - inset, y: axis)
        stun = .init(x: size.width / 2, y: 22)
        service = .init(x: size.width / 2, y: size.height - 22)
        nameWidth = inset * 1.75
    }

    func path(_ link: Link) -> Path {
        let fromPeer = link == .peerSTUN || link == .peerService
        let start = CGPoint(x: fromPeer ? peer.x - 20 : local.x + 20, y: local.y)
        var path = Path()
        path.move(to: start)
        if link == .direct {
            path.addLine(to: CGPoint(x: peer.x - 20, y: peer.y))
        } else {
            let target = link == .localSTUN || link == .peerSTUN ? stun : service
            let end = CGPoint(x: target.x + (fromPeer ? 38 : -38), y: target.y)
            let dx = end.x - start.x
            path.addCurve(to: end, control1: CGPoint(x: start.x + dx * 0.44, y: start.y),
                          control2: CGPoint(x: end.x - dx * 0.26, y: end.y))
        }
        return path
    }
}

private struct SignalWires: View {
    let progress: ConnectionProgress
    let map: SignalMap
    let reduceMotion: Bool
    @State private var began = Date()

    var body: some View {
        let stage = progress.diagramStage
        let paused = reduceMotion || stage == .preparing || (stage == .gathering && !progress.showsSTUN)
        TimelineView(.animation(minimumInterval: 1.0 / 24, paused: paused)) { tick in
            Canvas { context, _ in
                for link in SignalMap.Link.allCases {
                    if (link == .localSTUN || link == .peerSTUN) && !progress.showsSTUN { continue }
                    if link == .direct && (!stage.usesDirectLink || progress.showsRelay) { continue }
                    let waiting = stage == .waitingForAnswer && (link == .peerService || link == .peerSTUN)
                    let checking = progress.showsRelay ? stage != .connected : link == .direct && stage == .connecting
                    let active = progress.showsRelay || (link == .localSTUN && stage == .gathering) ||
                        (link == .localService && stage.usesExchange) || link == .direct
                    let ink = active ? (stage == .receivedAnswer && !progress.showsRelay ? Color.teal : JIKAStyle.accent)
                        : waiting ? JIKAStyle.muted : JIKAStyle.separatorStrong
                    context.stroke(map.path(link), with: .color(ink),
                                   style: StrokeStyle(lineWidth: active ? 1.8 : 1, lineCap: .round,
                                                      dash: waiting || checking ? [2, 4] : []))
                }
                let age = paused ? 0.8 : max(0, tick.date.timeIntervalSince(began))
                guard let (link, fraction, document) = packet(at: age) else { return }
                let path = map.path(link)
                guard let p = path.trimmedPath(from: 0, to: max(0.001, fraction)).currentPoint else { return }
                let ink = stage == .waitingForAnswer ? JIKAStyle.muted
                    : stage == .receivedAnswer && !progress.showsRelay ? Color.teal : JIKAStyle.accentText
                if document {
                    let seal = Path(ellipseIn: CGRect(x: p.x - 9, y: p.y - 9, width: 18, height: 18))
                    context.fill(seal, with: .color(JIKAStyle.surface))
                    context.stroke(seal, with: .color(ink), lineWidth: 1.3)
                    let glyph = Image(systemName: "doc.text")
                    var resolved = context.resolve(glyph)
                    resolved.shading = .color(ink)
                    context.draw(resolved, in: CGRect(x: p.x - 4.5, y: p.y - 5.5, width: 9, height: 11))
                } else {
                    context.fill(Path(ellipseIn: CGRect(x: p.x - 3.5, y: p.y - 3.5, width: 7, height: 7)),
                                 with: .color(ink))
                }
            }
        }
    }

    private func packet(at age: TimeInterval) -> (SignalMap.Link, CGFloat, Bool)? {
        let leg = Int(age / 1.55)
        let fraction = CGFloat((age / 1.55).truncatingRemainder(dividingBy: 1))
        if progress.showsRelay {
            switch leg % 4 {
            case 0: return (.localService, fraction, false)
            case 1: return (.peerService, 1 - fraction, false)
            case 2: return (.peerService, fraction, false)
            default: return (.localService, 1 - fraction, false)
            }
        }
        switch progress.diagramStage {
        case .discovering, .preparing: return nil
        case .gathering: return progress.showsSTUN ? (.localSTUN, leg.isMultiple(of: 2) ? fraction : 1 - fraction, false) : nil
        case .sendingOffer: return (.localService, fraction, true)
        case .waitingForAnswer, .acknowledged:
            // An illustrative loop, never an acknowledgment of remote delivery or gathering.
            if progress.showsSTUN {
                switch leg % 4 {
                case 1: return (.peerSTUN, fraction, false)
                case 2: return (.peerSTUN, 1 - fraction, false)
                case 3: return (.peerService, fraction, true)
                default: break
                }
            }
            return (.peerService, 1 - fraction, true)
        case .receivedAnswer: return (.localService, 1 - fraction, true)
        case .connecting, .connected: return (.direct, leg.isMultiple(of: 2) ? fraction : 1 - fraction, false)
        }
    }
}

private struct SignalMapBackdrop: View {
    var body: some View {
        Canvas { context, size in
            var dots = Path()
            for y in stride(from: CGFloat(7), to: size.height, by: 14) {
                for x in stride(from: CGFloat(7), to: size.width, by: 14) {
                    dots.addEllipse(in: CGRect(x: x, y: y, width: 1.4, height: 1.4))
                }
            }
            context.fill(dots, with: .color(JIKAStyle.separatorStrong))
        }
        .mask(RadialGradient(colors: [.black, .black.opacity(0.18)], center: .center, startRadius: 12, endRadius: 230))
        .accessibilityHidden(true)
    }
}

private func centerGlyph(symbol: String, active: Bool) -> some View {
    Image(systemName: symbol).font(.system(size: 14, weight: .medium))
        .foregroundStyle(active ? JIKAStyle.accentText : JIKAStyle.muted)
        .frame(width: 29, height: 29)
        .background(JIKAStyle.surface, in: Circle())
        .overlay { Circle().strokeBorder(active ? JIKAStyle.accentLine : JIKAStyle.separatorStrong) }
}

/// The same endpoint tiles in the detail screen, using only measured route information.
struct ConnectedRouteDiagram: View {
    let localName: String
    let peerName: String
    var peerSymbol = "desktopcomputer"
    let stats: ConnectionStatistics?

    private var route: ConnectionStatistics.DiagramRoute { stats?.diagramRoute ?? .unknown }
    private var relayed: Bool { stats?.usesTURN == true }

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let margin = min(65, width * 0.13)
            let left = margin, right = width - margin
            let axis: CGFloat = route == .external ? 38 : 23
            let external = route == .external
            let nameWidth = max(1, margin * 2)
            ZStack {
                Path { path in
                    path.move(to: CGPoint(x: left, y: axis))
                    path.addLine(to: CGPoint(x: right, y: axis))
                }
                .stroke(route == .unknown && !relayed ? JIKAStyle.separatorStrong : JIKAStyle.accent,
                        style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: route == .unknown && !relayed ? [3, 4] : []))
                if external {
                    gateway(ip: stats?.localDiagramIP, x: left + (right - left) * 0.27,
                            y: axis, labelWidth: (right - left) * 0.43)
                    gateway(ip: stats?.remoteDiagramIP, x: left + (right - left) * 0.73,
                            y: axis, labelWidth: (right - left) * 0.43)
                }
                centerGlyph(symbol: relayed ? "server.rack" : external ? "globe" : "lock", active: true)
                    .position(x: width / 2, y: axis)
                endpoint(localName, symbol: DeviceConnectionDiagram.localDeviceSymbol, x: left, axis: axis,
                         width: nameWidth, ip: route == .localNetwork ? stats?.localDiagramIP : nil)
                endpoint(peerName, symbol: peerSymbol, x: right, axis: axis,
                         width: nameWidth, ip: route == .localNetwork ? stats?.remoteDiagramIP : nil)
            }
        }
        .frame(maxWidth: 620)
        .frame(height: route == .external || route == .localNetwork ? 99 : 80)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: [localName, peerName].formatted(.list(type: .and))))
        .accessibilityValue(Text(verbatim: description))
        .accessibilityIdentifier("connection.details.routeDiagram")
    }

    private var description: String {
        let path: String = switch route {
        case .external: L("connection.route.internet")
        case .localNetwork: L("connection.route.lan")
        case .unknown: relayed ? L("connection.route.relayed") : L("connection.path.checking")
        }
        return [path, stats?.localDiagramIP.map { "\(localName) \($0)" },
                stats?.remoteDiagramIP.map { "\(peerName) \($0)" }].compactMap { $0 }.joined(separator: "\n")
    }

    private func endpoint(_ name: String, symbol: String, x: CGFloat, axis: CGFloat, width: CGFloat, ip: String?) -> some View {
        ZStack {
            ConnectionGlyph(systemName: symbol, connected: true, size: 42)
                .background(JIKAStyle.surface, in: RoundedRectangle(cornerRadius: 13))
                .position(x: x, y: axis)
            Text(verbatim: name)
                .font(.caption.weight(.medium)).foregroundStyle(JIKAStyle.muted)
                .lineLimit(2).truncationMode(.middle).multilineTextAlignment(.center)
                .frame(width: width, height: 31, alignment: .top)
                .position(x: x, y: axis + 43)
            if let ip {
                address(ip)
                    .frame(width: width)
                    .position(x: x, y: axis + 66)
            }
        }
    }

    private func gateway(ip: String?, x: CGFloat, y: CGFloat, labelWidth: CGFloat) -> some View {
        ZStack {
            ConnectionGlyph(systemName: "wifi.router", connected: true, size: 29)
                .background(JIKAStyle.surface, in: RoundedRectangle(cornerRadius: 9))
                .position(x: x, y: y)
            if let ip {
                address(ip)
                    .frame(width: labelWidth)
                    .position(x: x, y: y - 26)
            }
        }
    }

    private func address(_ value: String) -> some View {
        Text(verbatim: value)
            .font(.caption2.monospaced()).foregroundStyle(JIKAStyle.muted)
            .lineLimit(1).truncationMode(.middle)
    }
}
