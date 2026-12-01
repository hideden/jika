import Combine
import SwiftUI
import WebKit

enum TransportEvent {
    case connecting
    case connected(route: String)
    case disconnected
    case message(String)
    case terminalReady, terminalClosed
    case terminal(TerminalFrame)
    case failed(String)
}

enum TerminalSendError: LocalizedError {
    case congested
    var errorDescription: String? { L("terminal.send.timeout") }
}

private struct TransportError: LocalizedError {
    let message: String
    var errorDescription: String? { message }

    /// The WebRTC bridge emits a catalog key, optionally followed by an SCTP diagnostic.
    static func bridgeMessage(_ value: String) -> String {
        let split = value.range(of: " (")?.lowerBound ?? value.endIndex
        let key = String(value[..<split])
        return Bundle.main.localizedString(forKey: key, value: key, table: nil) + value[split...]
    }
}

@MainActor
private final class ScriptReceiver: NSObject, WKScriptMessageHandler, WKScriptMessageHandlerWithReply {
    weak var owner: Transport?

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let payload = message.body as? [String: Any] else { return }
        owner?.receive(payload)
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        guard message.frameInfo.isMainFrame, let owner, let payload = message.body as? [String: Any],
              let token = payload["token"] as? Int, let sdp = payload["sdp"] as? String else {
            replyHandler(nil, "transport.connection.changed")
            return
        }
        Task {
            do { replyHandler(try await owner.scopedDescription(sdp, generation: token, complete: payload["complete"] as? Bool == true), nil) }
            catch { replyHandler(nil, "transport.connection.changed") }
        }
    }
}

@MainActor
final class Transport: NSObject, ObservableObject, WKNavigationDelegate {
    // Match maxGuestControlPacketBytes in transport.html.
    private static let maximumGuestControlPacketBytes = 3 * 1024
    let webView: WKWebView
    var onEvent: ((TransportEvent) -> Void)?
    var onFileTransferReady: (() -> Void)?
    var onFileTransferClosed: (() -> Void)?
    var onFileTransferFrame: ((FileTransferFrame) -> Void)?
    var onBrowserReady: (() -> Void)?
    var onBrowserClosed: (() -> Void)?
    var onBrowserFrame: ((BrowserTunnelFrame) -> Void)?
    var onPeerDisplayName: ((String) -> Void)?
    var onRegisteredScreenRequested: ((UUID, UUID, ScreenVideoPreference) -> Void)?
    var onRegisteredScreenGrant: ((UUID?) -> Void)?
    var onRegisteredScreenClosed: ((UUID) -> Void)?
    var registeredScreenID: UUID? {
        didSet {
            if oldValue != registeredScreenID {
                directTrackpadGrant = nil
                guestVideoViewerPaused = false
                requestedVideoCodec = .h264
                requestedVideoViewport = nil
            }
        }
    }
    private(set) var requestedVideoCodec = GuestVideoCodec.h264
    var onGuestVideoCodecRequested: ((GuestVideoCodec) -> Void)?
    private(set) var guestVideoViewerPaused = false
    var onGuestVideoViewerPaused: ((Bool) -> Void)?
    var onGuestVideoPacket: ((Data) -> Void)?
    var onGuestVideoReset: (() -> Void)?
    var onGuestManualPeerConfirmed: (() -> Void)?
    var onGuestScreenAvailable: ((Bool) -> Void)?
    var onGuestDisplayAsleep: ((Bool) -> Void)?
    var onGuestVideoKeyframeRequested: (() -> Void)?
    var onGuestVideoQualityRequested: ((ScreenVideoPreference) -> Void)?
    private(set) var requestedVideoViewport: ScreenVideoViewport?
    var onGuestVideoViewportRequested: ((ScreenVideoViewport) -> Void)?
    var onGuestCursorEmbeddingRequested: ((Bool) -> Void)?
    var onGuestCursorPosition: ((CGPoint?) -> Void)?
    var onGuestControlAvailable: ((Bool) -> Void)?
    var onGuestControlGrant: ((UUID?) -> Void)?
    private(set) var directTrackpadGrant: UUID?
    var onGuestInputInterrupted: ((UUID) -> Void)?
    var onGuestInput: ((UUID, GuestInputFrame) -> Void)?
    private var ready = false
    private var loadError: String?
    private var hotspotAddresses: HotspotICEAddresses?
    private var statisticsSessionID = UUID()
    private var interfaceSample: (time: ContinuousClock.Instant, addresses: LANInterfaceAddresses.Snapshot)?
    private var routeSample: (time: ContinuousClock.Instant, peer: String, port: UInt16, source: String?)?
    private var iceHostLookup: (host: String, started: ContinuousClock.Instant, task: Task<String?, Never>)?
    private var deviceNameChanges: AnyCancellable?
    private var connectionWasEstablished = false
    private(set) var connectionWasInterrupted = false
    private var generation = 0 {
        didSet {
            hotspotAddresses = nil
            directTrackpadGrant = nil
            connectionWasEstablished = false
            connectionWasInterrupted = false
            guestVideoViewerPaused = false
            requestedVideoCodec = .h264
            requestedVideoViewport = nil
            statisticsSessionID = UUID()
            interfaceSample = nil
            routeSample = nil
            iceHostLookup?.task.cancel()
            iceHostLookup = nil
            deviceNameChanges = nil
        }
    }

    override init() {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        // This WebView services the peer connection even when its UI is offscreen.
        configuration.preferences.inactiveSchedulingPolicy = .none
        let receiver = ScriptReceiver()
        configuration.userContentController.add(receiver, name: "peerEvents")
        configuration.userContentController.addScriptMessageHandler(receiver, contentWorld: .page, name: "scopedICE")
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        receiver.owner = self
        webView.navigationDelegate = self
        loadPage()
    }

    private func loadPage() {
        ready = false
        loadError = nil
        guard let page = Bundle.main.url(forResource: "transport", withExtension: "html") else {
            loadError = L("transport.module.load.failed")
            return
        }
        webView.loadFileURL(page, allowingReadAccessTo: page)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        ready = true
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        ready = false
        loadError = error.localizedDescription
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        ready = false
        loadError = error.localizedDescription
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        let interrupted = connectionWasEstablished
        generation += 1
        connectionWasInterrupted = interrupted
        onEvent?(.failed(L("transport.process.stopped")))
        loadPage()
    }

    fileprivate func receive(_ payload: [String: Any]) {
        guard payload["token"] as? Int == generation, let event = payload["event"] as? String else { return }
        let value = payload["value"] as? String ?? ""
        if event.hasPrefix("guest"), let scope = payload["screenID"] as? String, !scope.isEmpty,
           UUID(uuidString: scope) != registeredScreenID { return }
        switch event {
        case "localICE":
            if hotspotAddresses != nil, value.hasPrefix("direct.ice.") { GuestDiagnostics.record(value) }
        case "browserReady": onBrowserReady?()
        case "browserClosed": onBrowserClosed?()
        case "browserFrame":
            if value.utf8.count <= BrowserTunnelFrame.maximumBytes,
               let frame = try? JSONDecoder().decode(BrowserTunnelFrame.self, from: Data(value.utf8)) {
                onBrowserFrame?(frame)
            }
        case "fileReady": onFileTransferReady?()
        case "fileClosed": onFileTransferClosed?()
        case "fileFrame":
            if value.utf8.count <= FileTransferFrame.maximumBytes,
               let frame = try? JSONDecoder().decode(FileTransferFrame.self, from: Data(value.utf8)) {
                onFileTransferFrame?(frame)
            }
        case "peerDisplayName":
            if let name = DeviceDisplayName.normalized(value) { onPeerDisplayName?(name) }
        case "lanAddressesRequested":
            guard deviceNameChanges != nil, UUID(uuidString: value) != nil else { return }
            let token = generation
            Task { [weak self] in
                guard let self, self.generation == token, self.deviceNameChanges != nil else { return }
                // The value comes from our selected candidate, never from the peer's request.
                let address = try? await self.call("localLANSelection", ["requestID": value])
                var selectedIP: String?
                if let address, !address.isEmpty, self.generation == token {
                    if LANInterfaceAddresses.iceHostName(address) != nil {
                        selectedIP = await self.resolvedLocalICEHost(address)
                    } else {
                        selectedIP = address
                    }
                }
                guard self.generation == token, self.deviceNameChanges != nil else { return }
                let addresses = self.hotspotAddresses.map { [$0.local] } ??
                    self.interfaceAddresses().shareableLAN(includingSelected: selectedIP)
                guard let data = try? JSONEncoder().encode(addresses) else { return }
                var reply = ["requestID": value]
                if let address, let ip = selectedIP, addresses.contains(ip) {
                    reply["selectedHost"] = address
                    reply["selectedIP"] = ip
                }
                reply["addresses"] = String(decoding: data, as: UTF8.self)
                _ = try? await self.call("replyLANAddresses", reply)
            }
        case "registeredScreenRequested":
            let parts = value.split(separator: "/")
            if parts.count == 3, let id = UUID(uuidString: String(parts[0])), let grant = UUID(uuidString: String(parts[1])),
               let quality = ScreenVideoPreference(wireValue: String(parts[2])) {
                onRegisteredScreenRequested?(id, grant, quality)
            }
        case "registeredScreenGrant": onRegisteredScreenGrant?(UUID(uuidString: value))
        case "registeredScreenClosed":
            if let id = UUID(uuidString: value) { onRegisteredScreenClosed?(id) }
        case "guestDiagnostic": GuestDiagnostics.record(value)
        case "connecting": onEvent?(.connecting)
        case "connected":
            connectionWasEstablished = true
            connectionWasInterrupted = false
            onEvent?(.connected(route: value))
        case "disconnected":
            connectionWasEstablished = false
            connectionWasInterrupted = false
            deviceNameChanges = nil
            onEvent?(.disconnected)
        case "message": onEvent?(.message(value))
        case "guestVideoPacket":
            if let onGuestVideoPacket,
               value.utf8.count <= ((GuestVideoPacket.maximumPacketBytes + 2) / 3) * 4,
               let data = Data(base64Encoded: value), !data.isEmpty,
               data.count <= GuestVideoPacket.maximumPacketBytes {
                onGuestVideoPacket(data)
            }
        case "guestVideoReset": onGuestVideoReset?()
        case "guestVideoCodecRequested":
            guard let codec = GuestVideoCodec(rawValue: value) else { return }
            requestedVideoCodec = codec
            onGuestVideoCodecRequested?(codec)
        case "guestVideoViewerPaused":
            guard value == "0" || value == "1" else { return }
            guestVideoViewerPaused = value == "1"
            onGuestVideoViewerPaused?(guestVideoViewerPaused)
        case "guestManualPeerConfirmed": onGuestManualPeerConfirmed?()
        case "guestScreenAvailable":
            if value == "1" || value == "0" { onGuestScreenAvailable?(value == "1") }
        case "guestDisplayAsleep":
            if value == "1" || value == "0" { onGuestDisplayAsleep?(value == "1") }
        case "guestVideoKeyframeRequested": onGuestVideoKeyframeRequested?()
        case "guestVideoQualityRequested":
            if let preference = ScreenVideoPreference(wireValue: value) { onGuestVideoQualityRequested?(preference) }
        case "guestVideoViewportRequested":
            guard let viewport = ScreenVideoViewport(wireValue: value) else { return }
            requestedVideoViewport = viewport
            onGuestVideoViewportRequested?(viewport)
        case "guestCursorModeRequested":
            if value == "embedded" || value == "local" { onGuestCursorEmbeddingRequested?(value == "embedded") }
        case "guestCursorPosition":
            if value == "hidden" {
                onGuestCursorPosition?(nil)
            } else {
                let parts = value.split(separator: ",", omittingEmptySubsequences: false)
                if parts.count == 2, let x = UInt16(parts[0]), let y = UInt16(parts[1]) {
                    onGuestCursorPosition?(CGPoint(x: CGFloat(x) / 65535, y: CGFloat(y) / 65535))
                }
            }
        case "guestControlAvailable": onGuestControlAvailable?(value == "1")
        case "guestControlGrant":
            let grant = UUID(uuidString: value)
            directTrackpadGrant = payload["directTrackpad"] as? Bool == true ? grant : nil
            onGuestControlGrant?(grant)
        case "guestInputInterrupted":
            if let grant = UUID(uuidString: value) { onGuestInputInterrupted?(grant) }
        case "guestInput":
            if let onGuestInput, value.utf8.count <= Self.maximumGuestControlPacketBytes,
               let envelope = try? JSONDecoder().decode(InputEnvelope.self, from: Data(value.utf8)),
               let frame = GuestInputFrame.decode(envelope.input) {
                onGuestInput(envelope.grant, frame)
            }
        case "terminalReady": onEvent?(.terminalReady)
        case "terminalClosed": onEvent?(.terminalClosed)
        case "terminal":
            if let frame = TerminalFrame.decode(value) {
                onEvent?(.terminal(frame))
            } else {
                let token = generation
                onEvent?(.terminalClosed)
                Task { [weak self] in
                    guard let self, token == self.generation else { return }
                    await self.closeTerminalChannel()
                }
            }
        case "failed":
            connectionWasInterrupted = connectionWasEstablished && payload["networkInterrupted"] as? Bool == true
            connectionWasEstablished = false
            deviceNameChanges = nil
            onEvent?(.failed(TransportError.bridgeMessage(value)))
        default: break
        }
    }

    func createOffer(stunURL: String?, hotspotAddresses: HotspotICEAddresses? = nil) async throws -> String {
        try await registeredDescription(answering: nil, stunURL: stunURL, hotspotAddresses: hotspotAddresses)
    }

    func exchangeDescription(answering offer: String?, stunURL: String?) async throws -> String {
        generation += 1
        var options = ["stunURL": stunURL ?? "", "mode": "keyExchange"]
        if let offer { options["sdp"] = offer }
        return try await call(offer == nil ? "createOffer" : "createAnswer", options)
    }

    func sendExchange(_ frame: String) async throws {
        _ = try await call("sendExchange", ["text": frame])
    }

    func createAnswer(sdp: String, stunURL: String?, hotspotAddresses: HotspotICEAddresses? = nil) async throws -> String {
        try await registeredDescription(answering: sdp, stunURL: stunURL, hotspotAddresses: hotspotAddresses)
    }

    private func registeredDescription(answering offer: String?, stunURL: String?,
                                       hotspotAddresses: HotspotICEAddresses?) async throws -> String {
        generation += 1
        let token = generation
        self.hotspotAddresses = hotspotAddresses
        var options = [String: String]()
        if let hotspotAddresses {
            options["hotspotPeer"] = hotspotAddresses.peer
        } else {
            options["stunURL"] = stunURL ?? ""
        }
        if let offer { options["sdp"] = try hotspotAddresses?.remoteDescription(offer) ?? offer }
        let sdp = try await call(offer == nil ? "createOffer" : "createAnswer", options)
        guard let hotspotAddresses else { return sdp }
        try Task.checkCancellation()
        guard generation == token else { throw CancellationError() }
        // Verify the final wire description again using its numeric host only.
        // WebKit can continue gathering on other interfaces until ICE completes.
        return try hotspotAddresses.numericLocalDescription(sdp)
    }

    fileprivate func scopedDescription(_ sdp: String, generation token: Int, complete: Bool) async throws -> String {
        guard generation == token, let hotspotAddresses else { throw CancellationError() }
        let matched = try? await hotspotAddresses.localDescription(sdp, firstMatchOnly: true) { alias in
            await LANInterfaceAddresses.directICEHost(alias, expected: hotspotAddresses.local)
        }
        guard generation == token else { throw CancellationError() }
        if let matched { return matched }
        guard complete else { return "" }
        if let port = await LocalICEPortProof.verifiedPort(in: sdp, address: hotspotAddresses.local) {
            guard generation == token else { throw CancellationError() }
            GuestDiagnostics.record("direct.ice.port.proved")
            return try hotspotAddresses.localDescription(sdp, provenPort: port)
        }
        guard generation == token else { throw CancellationError() }
        GuestDiagnostics.record("direct.ice.port.unmatched")
        return ""
    }

    func createGuestOffer(stunURL: String?, preference: ScreenVideoPreference = ScreenVideoPreference()) async throws -> String {
        generation += 1
        return try await call("createOffer", ["stunURL": stunURL ?? "", "mode": "guestScreen", "quality": preference.wireValue,
                                              "codec": preferredReceiveCodec.rawValue])
    }

    func createGuestAnswer(sdp: String, stunURL: String?, deferRemoteCandidates: Bool = false) async throws -> String {
        generation += 1
        return try await call("createAnswer", ["sdp": sdp, "stunURL": stunURL ?? "", "mode": "guestScreen",
                                               "deferRemoteCandidates": deferRemoteCandidates ? "1" : "0"])
    }

    func releaseManualGuestCandidates() async throws {
        _ = try await call("releaseManualGuestCandidates", [:])
    }

    func setRegisteredScreenGrant(_ grant: UUID?) async throws {
        _ = try await call("setRegisteredScreenGrant", ["grant": grant?.uuidString ?? ""])
    }

    func openRegisteredScreen(_ id: UUID, hosting: Bool, grant: UUID,
                              preference: ScreenVideoPreference = ScreenVideoPreference()) async throws {
        var options = ["id": id.uuidString, "grant": grant.uuidString, "quality": preference.wireValue]
        if !hosting { options["codec"] = preferredReceiveCodec.rawValue }
        _ = try await call(hosting ? "acceptRegisteredScreen" : "openRegisteredScreen", options)
    }

    private var preferredReceiveCodec: GuestVideoCodec { GuestVideoCodec.canDecodeHEVC ? .hevc : .h264 }

    func setGuestVideoCodec(_ codec: GuestVideoCodec, screenID: UUID?) async throws {
        _ = try await call("setGuestVideoCodec", ["codec": codec.rawValue], screenScope: screenID?.uuidString ?? "")
    }

    func closeRegisteredScreen(_ id: UUID) async {
        if ready { _ = try? await call("closeRegisteredScreen", ["id": id.uuidString]) }
    }

    func sendGuestVideoPacket(_ data: Data, screenID: UUID? = nil) async throws -> GuestVideoDelivery {
        guard !data.isEmpty, data.count <= GuestVideoPacket.maximumPacketBytes else {
            throw TransportError(message: L("screen.capture.data.size.invalid"))
        }
        let response = try await call("sendGuestVideoPacket", [
            "packet": data.base64EncodedString(),
            "keyFrame": GuestVideoPacket.isKeyFrame(data) ? "1" : "0"
        ], screenScope: screenID?.uuidString ?? "")
        guard let delivery = GuestVideoDelivery(rawValue: response) else {
            throw TransportError(message: L("screen.data.send.unconfirmed"))
        }
        return delivery
    }

    func resetGuestVideo(screenID: UUID? = nil) async throws {
        _ = try await call("resetGuestVideo", [:], screenScope: screenID?.uuidString ?? "")
    }

    func confirmManualGuestPeer() async throws {
        _ = try await call("confirmManualGuestPeer", [:], screenScope: "")
    }

    func setGuestScreenAvailable(_ available: Bool) async throws {
        _ = try await call("setGuestScreenAvailable", ["available": available ? "1" : "0"], screenScope: "")
    }

    func setGuestDisplayAsleep(_ asleep: Bool, screenID: UUID? = nil) async throws {
        _ = try await call("setGuestDisplayAsleep", ["asleep": asleep ? "1" : "0"], screenScope: screenID?.uuidString ?? "")
    }

    func requestGuestVideoKeyframe(screenID: UUID? = nil) async throws {
        _ = try await call("requestGuestVideoKeyframe", [:], screenScope: screenID?.uuidString ?? "")
    }

    func setGuestVideoViewerPaused(_ paused: Bool, screenID: UUID? = nil) async throws {
        _ = try await call("setGuestVideoViewerPaused", ["paused": paused ? "1" : "0"], screenScope: screenID?.uuidString ?? "")
    }

    func requestVideoQuality(_ preference: ScreenVideoPreference, screenID: UUID? = nil) async throws {
        _ = try await call("requestVideoQuality", ["quality": preference.wireValue], screenScope: screenID?.uuidString ?? "")
    }

    func requestVideoViewport(_ viewport: ScreenVideoViewport, screenID: UUID? = nil) async throws {
        _ = try await call("requestVideoViewport", ["viewport": viewport.wireValue], screenScope: screenID?.uuidString ?? "")
    }

    func requestGuestCursorEmbedded(_ embedded: Bool, screenID: UUID? = nil) async throws {
        _ = try await call("requestGuestCursorMode", ["mode": embedded ? "embedded" : "local"],
                           screenScope: screenID?.uuidString ?? "")
    }

    @discardableResult
    func sendGuestCursorPosition(_ position: CGPoint?, screenID: UUID? = nil) async throws -> Bool {
        var value = "hidden"
        if let position {
            guard (0...1).contains(position.x), (0...1).contains(position.y) else { return false }
            let x = UInt16((position.x * 65535).rounded())
            let y = UInt16((position.y * 65535).rounded())
            value = "\(x),\(y)"
        }
        return try await call("sendGuestCursorPosition", ["position": value], screenScope: screenID?.uuidString ?? "") == "accepted"
    }

    private struct InputEnvelope: Decodable {
        let grant: UUID
        let input: String
    }

    func setGuestControlGrant(_ grant: UUID?, screenID: UUID? = nil, directTrackpad: Bool = false) async throws {
        _ = try await call("setGuestControlGrant", ["grant": grant?.uuidString ?? "", "directTrackpad": directTrackpad ? "1" : "0"],
                           screenScope: screenID?.uuidString ?? "")
    }

    /// A busy channel hasn't accepted the input yet. Stale grants have already been discarded.
    @discardableResult
    func sendGuestInput(_ frame: GuestInputFrame, grant: UUID, screenID: UUID? = nil) async throws -> Bool {
        try await guestInputDelivery(frame, grant: grant, screenID: screenID) != .busy
    }

    enum GuestInputDelivery: String { case sent, busy, discarded }

    func guestInputDelivery(_ frame: GuestInputFrame, grant: UUID, screenID: UUID?) async throws -> GuestInputDelivery {
        guard frame.isValid else { throw TransportError(message: L("control.input.invalid")) }
        let data = try JSONEncoder().encode(frame)
        guard data.count <= GuestInputFrame.maximumBytes else { throw TransportError(message: L("control.input.too.long")) }
        var options = ["grant": grant.uuidString, "input": String(decoding: data, as: UTF8.self)]
        if case let .systemAction(action) = frame {
            let standard = GuestInputFrame.key(action.standardArrow, modifiers: [.control])
            options["legacyInput"] = String(decoding: try JSONEncoder().encode(standard), as: UTF8.self)
        }
        let status = try await call("sendGuestInput", options, screenScope: screenID?.uuidString ?? "")
        return GuestInputDelivery(rawValue: status) ?? .discarded
    }

    func cancelGuestInput(grant: UUID, screenID: UUID?) async throws -> Bool {
        try await call("cancelGuestInput", ["grant": grant.uuidString], screenScope: screenID?.uuidString ?? "") != "busy"
    }

    func closeGuestControlChannel(grant: UUID? = nil, screenID: UUID? = nil) async {
        if ready {
            let options = grant.map { ["grant": $0.uuidString] } ?? [:]
            _ = try? await call("closeGuestControlChannel", options, screenScope: screenID?.uuidString ?? "")
        }
    }

    func acceptAnswer(sdp: String) async throws {
        let remote = try hotspotAddresses?.remoteDescription(sdp) ?? sdp
        _ = try await call("acceptAnswer", ["sdp": remote])
    }

    func connectionStatistics(since previous: ConnectionStatistics? = nil,
                              includeLANAddresses: Bool = true) async throws -> ConnectionStatistics {
        let sessionID = statisticsSessionID
        let json = try await call("connectionStatistics", [:])
        try Task.checkCancellation()
        guard sessionID == statisticsSessionID else { throw CancellationError() }
        var sample = try ConnectionStatistics.sample(json: json, sessionID: sessionID, since: previous)
        if includeLANAddresses {
            if sample.hasDirectUDPCandidatePair, sample.localCandidate?.candidateType == "host",
               let address = sample.localCandidate?.address,
               sessionID == statisticsSessionID, let ip = await resolvedLocalICEHost(address) {
                sample.localCandidate?.address = ip
            }
            try Task.checkCancellation()
            guard sessionID == statisticsSessionID else { throw CancellationError() }
            let interfaces = interfaceAddresses()
            sample.checkDiagramSubnet(interfaces)
            if sample.localCandidate?.hasNumericAddress != true {
                sample.localInterfaceAddresses = hotspotAddresses.map { [$0.local] } ?? interfaces.onDevice
                if sample.hasDirectUDPCandidatePair, sample.localCandidate?.candidateType == "host",
                   sample.peerObservedLocalCandidate == nil, let peer = sample.remoteCandidate,
                   peer.hasNumericAddress, let address = peer.address, let port = peer.port,
                   hotspotAddresses == nil || LANInterfaceAddresses.canonicalIP(address) == hotspotAddresses?.peer {
                    sample.estimatedLocalSource = estimatedSource(to: address, port: port)
                }
            }
            if deviceNameChanges != nil, sample.needsPeerAddressReport {
                _ = try? await call("requestLANAddresses", [:])
                try Task.checkCancellation()
                guard sessionID == statisticsSessionID else { throw CancellationError() }
            }
        }
        return sample
    }

    private func estimatedSource(to peer: String, port: UInt16) -> String? {
        let now = ContinuousClock.now
        if let cached = routeSample, cached.peer == peer, cached.port == port, now - cached.time < .seconds(3) {
            return cached.source
        }
        let source = LANInterfaceAddresses.routeSource(to: peer, port: port)
        routeSample = (now, peer, port, source)
        return source
    }

    private func resolvedLocalICEHost(_ host: String) async -> String? {
        // The same WebKit name can be requested by our details view and our peer at once.
        // Cache by name only briefly, including failed lookups, and clear on session change.
        guard let name = LANInterfaceAddresses.iceHostName(host) else { return nil }
        let now = ContinuousClock.now
        if let lookup = iceHostLookup, lookup.host == name, now - lookup.started < .seconds(5) {
            return await lookup.task.value
        }
        iceHostLookup?.task.cancel()
        let task = Task { await LANInterfaceAddresses.resolvedICEHost(name) }
        iceHostLookup = (name, now, task)
        return await task.value
    }

    private func interfaceAddresses() -> LANInterfaceAddresses.Snapshot {
        let now = ContinuousClock.now
        if let sample = interfaceSample, now - sample.time < .seconds(3) { return sample.addresses }
        let addresses = LANInterfaceAddresses.current()
        interfaceSample = (now, addresses)
        return addresses
    }

    func send(_ text: String) async throws {
        _ = try await call("send", ["text": text])
    }

    func enableFiles() async {
        _ = try? await call("enableFiles", [:])
    }

    func enableBrowser() async {
        _ = try? await call("enableBrowser", [:])
    }

    func sendBrowserFrame(_ frame: BrowserTunnelFrame) async throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let data = try encoder.encode(frame)
        guard data.count <= BrowserTunnelFrame.maximumBytes else { throw URLError(.dataLengthExceedsMaximum) }
        _ = try await call("sendBrowserFrame", ["text": String(decoding: data, as: UTF8.self)])
    }

    func sendFileFrame(_ frame: FileTransferFrame) async throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let data = try encoder.encode(frame)
        guard data.count <= FileTransferFrame.maximumBytes else { throw FileTransferError.invalidResponse }
        _ = try await call("sendFileFrame", ["text": String(decoding: data, as: UTF8.self)])
    }

    func sendDisplayName(_ name: String) async throws {
        guard let name = DeviceDisplayName.normalized(name) else { throw TransportError(message: L("device.name.empty")) }
        _ = try await call("sendDisplayName", ["name": name])
    }

    /// Start only when the application has accepted this peer, including both manual guest approvals.
    func startDisplayNameExchange() {
        guard deviceNameChanges == nil else { return }
        let token = generation
        deviceNameChanges = NotificationCenter.default.publisher(for: DeviceDisplayName.didChange)
            .map { _ in () }.prepend(())
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.generation == token, self.deviceNameChanges != nil else { return }
                    try? await self.sendDisplayName(DeviceDisplayName.current)
                }
            }
    }

    @discardableResult
    func sendTerminal(_ frame: TerminalFrame) async throws -> Bool {
        guard frame.isValid else { throw TransportError(message: L("terminal.data.invalid")) }
        let data = try JSONEncoder().encode(frame)
        let result = try await call("sendTerminal", ["text": String(decoding: data, as: UTF8.self)])
        if result == "congested" { throw TerminalSendError.congested }
        return result != "creationInterrupted" && result != "discarded"
    }

    func reopenTerminalChannel() async -> Bool {
        (try? await call("reopenTerminalChannel", [:])) == "requested"
    }

    func closeTerminalChannel(allowRecovery: Bool = false) async {
        if ready { _ = try? await call("closeTerminalChannel", ["allowRecovery": allowRecovery ? "1" : "0"]) }
    }

    func close() async {
        generation += 1
        if ready { _ = try? await call("close", [:]) }
    }

    private func call(_ method: String, _ options: [String: String], screenScope: String? = nil) async throws -> String {
        let token = generation
        let deadline = ContinuousClock.now + .seconds(8)
        while !ready {
            if let loadError { throw TransportError(message: loadError) }
            guard generation == token else { throw CancellationError() }
            guard ContinuousClock.now < deadline else {
                throw TransportError(message: L("transport.module.start.timeout"))
            }
            try await Task.sleep(nanoseconds: 40_000_000)
        }
        guard generation == token else { throw CancellationError() }
        try Task.checkCancellation()
        let result = try await webView.callAsyncJavaScript("""
            try {
                if (screenScope !== null) window.jika.checkScreenScope(token, screenScope);
                return { value: (await window.jika[method](token, options)) ?? "" };
            } catch (error) {
                return { error: String(error.message || error) };
            }
            """, arguments: ["method": method, "token": token, "options": options,
                             "screenScope": screenScope as Any? ?? NSNull()], in: nil, contentWorld: .page)
        guard generation == token else { throw CancellationError() }
        let response = result as? [String: String]
        if let error = response?["error"] { throw TransportError(message: TransportError.bridgeMessage(error)) }
        guard let value = response?["value"] else { throw TransportError(message: L("transport.module.response.invalid")) }
        return value
    }
}

#if os(macOS)
struct TransportView: NSViewRepresentable {
    let transport: Transport
    func makeNSView(context: Context) -> WKWebView { transport.webView }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}
#else
struct TransportView: UIViewRepresentable {
    let transport: Transport
    func makeUIView(context: Context) -> WKWebView { transport.webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
#endif
