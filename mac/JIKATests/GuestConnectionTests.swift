import AppKit
import CryptoKit
import SwiftUI
import VideoToolbox
import XCTest
@testable import JIKA

@MainActor
final class GuestConnectionTests: XCTestCase {
    func testDisablingRoutesInvalidatesGuestInvitationsAndBlocksTheirEntryPoints() async throws {
        let suite = "JIKA.GuestRoutes." + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let hosts = MacGuestReception(preferences: prefs)
        let viewers = OutgoingGuests(preferences: prefs)
        let qr = try hosts.open(.qr) { nil }
        let (_, invite, notice) = try issueKeyInvitation(host: qr.model)
        let code = try viewers.open(.code) { nil }
        let manual = try hosts.open(.manual) { nil }
        let registered = SessionModel(role: .mac, identityProvider: { throw CocoaError(.featureUnsupported) }, cloudPreferences: prefs)

        ConnectionRoute.apns.setEnabled(false, in: prefs)
        XCTAssertEqual(qr.model.phase, .ended)
        XCTAssertNil(qr.model.keyInvitation)
        XCTAssertEqual(code.phase, .ended)
        XCTAssertEqual(manual.model.phase, .idle)
        XCTAssertThrowsError(try registered.makeGuestKeyInvite(guestCode: try XCTUnwrap(invite.guestCode))) { error in
            XCTAssertTrue(error is GuestExchangeMethod.Disabled)
        }
        let accepted = await hosts.handleKeyExchange(notice, setup: registered)
        XCTAssertFalse(accepted)
        for method in [GuestExchangeMethod.qr, .code] {
            XCTAssertThrowsError(try hosts.open(method) { XCTFail("Disabled route looked up STUN"); return nil })
            XCTAssertThrowsError(try viewers.open(method) { XCTFail("Disabled route looked up STUN"); return nil })
        }
        ConnectionRoute.guest.setEnabled(false, in: prefs)
        XCTAssertEqual(manual.model.phase, .ended)
        await manual.model.startManualOffer(stunURL: nil)
        XCTAssertEqual(manual.model.phase, .ended)
        ConnectionRoute.apns.setEnabled(true, in: prefs)
        for method in GuestExchangeMethod.allCases {
            XCTAssertThrowsError(try hosts.open(method) { nil })
            XCTAssertThrowsError(try viewers.open(method) { nil })
        }
        ConnectionRoute.guest.setEnabled(true, in: prefs)
        let fresh = try hosts.open(.qr) { nil }
        XCTAssertNotEqual(fresh.id, qr.id)
        XCTAssertNil(fresh.model.keyInvitation)
    }

    func testSingleGuestQRConnectsWithoutRegistrationOrSharingAndCannotBeReused() async throws {
        try await withPeers { host, viewer, stun in
            let (owner, invite, notice) = try issueKeyInvitation(host: host)
            let (hostSocket, viewerSocket) = GuestTestSocket.pair()
            var invalidProof = try notifyProof(invite)
            invalidProof["signature"] = String(repeating: "A", count: 86)
            let forged = try XCTUnwrap(KeyExchangeNotice(userInfo: ["x": invalidProof, "frame": "YWJj"]))
            let acceptedForged = await host.acceptGuestKeyRequest(forged, stunURL: stun) { _, _ in
                XCTFail("An invalid notification opened the socket")
                return hostSocket
            }
            XCTAssertFalse(acceptedForged)
            XCTAssertEqual(host.keyInvitation?.id, invite.id)

            let receiving = Task { await host.acceptGuestKeyRequest(notice, stunURL: stun) { _, _ in hostSocket } }
            await viewer.joinGuestKeyInvitation(try scan(invite.qr, kind: .keyGuest), source: .directCamera, stunURL: stun) { _ in viewerSocket }
            let accepted = await receiving.value
            XCTAssertTrue(accepted, host.errorMessage ?? "")
            try await waitForConnection(host: host, viewer: viewer)
            XCTAssertTrue(owner.registeredPeerFingerprints.isEmpty)
            XCTAssertNotEqual(host.localPublicKeys?.fingerprint, owner.fingerprint)
            XCTAssertFalse(try XCTUnwrap(host.terminalSession).guestTerminalAllowed)
            XCTAssertFalse(host.isSharing)
            XCTAssertFalse(host.permitsRemoteControl)
            XCTAssertTrue(hostSocket.closed && viewerSocket.closed)
            XCTAssertTrue(try XCTUnwrap(viewerSocket.sent.first).hasPrefix("JGO2."))
            XCTAssertTrue(try XCTUnwrap(hostSocket.sent.first).hasPrefix("JGA2."))
            XCTAssertNil(host.keyInvitation)
            viewer.stop()
            try await waitFor("Host released the one-time guest session") { host.phase == .ended }
            let (_, next, _) = try issueKeyInvitation(host: host)
            let replayed = await host.acceptGuestKeyRequest(notice, stunURL: stun) { _, _ in
                XCTFail("A notification claimed a different invitation")
                return hostSocket
            }
            XCTAssertFalse(replayed)
            XCTAssertEqual(host.keyInvitation?.id, next.id)
        }
    }

    func testImportedSingleGuestQRRequiresBothComparisonsAcrossTheExchange() async throws {
        try await compareAndConnect(method: .qr)
    }

    func testGuestCodeRequiresBothComparisonsAndDoesNotEnrollTheViewer() async throws {
        try await compareAndConnect(method: .code)
    }

    private func compareAndConnect(method: KeyRegistrationMethod) async throws {
        try await withPeers { host, viewer, stun in
            let (owner, invite, notice) = try issueKeyInvitation(host: host, method: method)
            let (hostSocket, viewerSocket) = GuestTestSocket.pair()
            let receiving = Task { await host.acceptGuestKeyRequest(notice, stunURL: stun) { _, _ in hostSocket } }
            let joining = Task {
                await viewer.joinGuestKeyInvitation(invite.qr, source: .transferred, stunURL: stun, method: method) { _ in viewerSocket }
            }
            try await waitFor("Host requires comparison before sending an answer") { host.phase == .hostApproval }
            let accepted = await receiving.value
            XCTAssertTrue(accepted)
            XCTAssertTrue(hostSocket.sent.isEmpty)
            XCTAssertEqual(try XCTUnwrap(host.comparisonCode), viewer.comparisonCode)
            await host.approve(stunURL: stun)
            await joining.value
            XCTAssertEqual(viewer.phase, .viewerApproval)
            XCTAssertFalse(host.isSharing)
            XCTAssertNil(viewer.connectedAt)
            XCTAssertNil(host.terminalSession)
            XCTAssertNil(viewer.terminalSession)
            await viewer.approve(stunURL: stun)
            try await waitForConnection(host: host, viewer: viewer)
            XCTAssertEqual(host.guestKeyMethod, method)
            XCTAssertEqual(viewer.guestKeyMethod, method)
            XCTAssertTrue(owner.registeredPeerFingerprints.isEmpty)
            XCTAssertNotEqual(host.localPublicKeys?.fingerprint, owner.fingerprint)
            XCTAssertFalse(try XCTUnwrap(host.terminalSession).guestTerminalAllowed)
            XCTAssertFalse(host.permitsRemoteControl)
            XCTAssertTrue(hostSocket.closed && viewerSocket.closed)
            XCTAssertNil(host.keyInvitation)
        }
    }

    func testCodeIssuerRequiresComparisonEvenWhenOfferDoesNotRequestIt() async throws {
        let host = GuestConnectionModel()
        defer { host.stop() }
        let (owner, invite, notice) = try issueKeyInvitation(host: host, method: .code)
        let guest = try GuestIdentity.Viewer(invitation: GuestIdentity.readInvitation(XCTUnwrap(invite.guestCode)))
        let offer = try guest.makeOffer(sdp: "test offer", requiresComparison: false)
        let (hostSocket, viewerSocket) = GuestTestSocket.pair()
        try await viewerSocket.send(offer)
        let accepted = await host.acceptGuestKeyRequest(notice, stunURL: nil) { _, _ in hostSocket }
        XCTAssertTrue(accepted)
        XCTAssertEqual(host.phase, .hostApproval)
        XCTAssertTrue(host.requiresComparison)
        XCTAssertEqual(try XCTUnwrap(host.comparisonCode), guest.comparisonCode)
        XCTAssertTrue(hostSocket.sent.isEmpty)
        host.stop()
        XCTAssertEqual(host.guestKeyMethod, .qr)
        XCTAssertTrue(hostSocket.closed)
        let (_, next, _) = try issueKeyInvitation(host: host, method: .code)
        let acceptedOldNotice = await host.acceptGuestKeyRequest(notice, stunURL: nil) { _, _ in
            XCTFail("An old code claimed the next guest invitation")
            return hostSocket
        }
        XCTAssertFalse(acceptedOldNotice)
        XCTAssertEqual(host.keyInvitation?.id, next.id)
        XCTAssertTrue(owner.registeredPeerFingerprints.isEmpty)
    }

    func testCodeInvitationConnectsWithEveryPermissionOffAfterBothComparisons() async throws {
        let stun = try LoopbackSTUN()
        let guests = MacGuestReception()
        let entry = try guests.open(.code) { stun.url }
        let host = entry.model
        let viewer = GuestConnectionModel()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 192, height: 80),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer {
            guests.remove(entry)
            viewer.stop()
            window.close()
            stun.stop()
        }
        let container = try XCTUnwrap(window.contentView)
        for (index, peer) in [host, viewer].enumerated() {
            peer.transport.webView.frame = NSRect(x: index * 96, y: 0, width: 96, height: 80)
            container.addSubview(peer.transport.webView)
        }
        let stunURL = stun.url
        let (_, invite, notice) = try issueKeyInvitation(host: host, method: .code)
        let (hostSocket, viewerSocket) = GuestTestSocket.pair()
        let receiving = Task { await host.acceptGuestKeyRequest(notice, stunURL: stunURL) { _, _ in hostSocket } }
        let joining = Task {
            await viewer.joinGuestKeyInvitation(invite.qr, source: .transferred, stunURL: stunURL, method: .code) { _ in viewerSocket }
        }
        try await waitFor("Host compares codes before the code guest connects") { host.phase == .hostApproval }
        let accepted = await receiving.value
        XCTAssertTrue(accepted)
        XCTAssertNil(host.terminalSession)
        await host.approve(stunURL: stunURL)
        await joining.value
        await viewer.approve(stunURL: stunURL)
        try await waitForConnection(host: host, viewer: viewer)
        let terminal = try XCTUnwrap(viewer.terminalSession)
        let hostTerminal = try XCTUnwrap(host.terminalSession)
        try await waitFor("The terminal channel opens") { hostTerminal.terminalChannelReady && terminal.terminalChannelReady }
        try await Task.sleep(for: .milliseconds(300))
        // Like a QR guest, a compared code guest starts with nothing allowed.
        XCTAssertFalse(hostTerminal.guestTerminalAllowed)
        XCTAssertFalse(terminal.remoteTerminalAllowed)
        XCTAssertFalse(host.isSharing)
        hostTerminal.setGuestTerminalAllowed(true, acceptsInput: false)
        try await waitFor("The host grants the terminal after the guest has connected") {
            terminal.remoteTerminalAllowed && !terminal.remoteTerminalInputAllowed
        }
    }

    private func issueKeyInvitation(host: GuestConnectionModel, method: KeyRegistrationMethod = .qr) throws -> (PairingIdentity, KeyExchangeInvite, KeyExchangeNotice) {
        try allowTestGateways("https://gateway.example")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        let owner = try PairingIdentity(keyMaterial: Curve25519.Signing.PrivateKey().rawRepresentation +
                                        Curve25519.KeyAgreement.PrivateKey().rawRepresentation, defaults: defaults, now: Date.init)
        try host.issueGuestKeyInvitation { code in
            try KeyExchangeBridge.makeInvite(identity: owner, token: String(repeating: "ab", count: 32),
                                             environment: "sandbox", gatewayURL: "https://gateway.example",
                                             mode: .guest, guestCode: code, method: method)
        }
        let invite = try XCTUnwrap(host.keyInvitation)
        return (owner, invite, try XCTUnwrap(KeyExchangeNotice(userInfo: ["x": notifyProof(invite), "frame": "YWJj"])))
    }

    private func notifyProof(_ invite: KeyExchangeInvite) throws -> [String: Any] {
        let request = try KeyExchangeBridge.request(invite: invite, attempt: UUID(), op: "channel-offer", identity: nil, frame: "YWJj")
        let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        return try XCTUnwrap(wire["proof"] as? [String: Any])
    }

    @MainActor
    private final class GuestTestSocket: GuestExchangeChannel {
        weak var peer: GuestTestSocket?
        var sent: [String] = []
        var closed = false
        private var buffer: [String] = []
        private var pending: CheckedContinuation<String, Error>?

        static func pair() -> (GuestTestSocket, GuestTestSocket) {
            let host = GuestTestSocket()
            let viewer = GuestTestSocket()
            host.peer = viewer
            viewer.peer = host
            return (host, viewer)
        }

        func send(_ value: String) async throws {
            guard !closed, let peer, !peer.closed else { throw CancellationError() }
            sent.append(value)
            if let receiver = peer.pending {
                peer.pending = nil
                receiver.resume(returning: value)
            } else {
                peer.buffer.append(value)
            }
        }

        func receive() async throws -> String {
            if !buffer.isEmpty { return buffer.removeFirst() }
            guard !closed, peer?.closed == false else { throw CancellationError() }
            return try await withCheckedThrowingContinuation { pending = $0 }
        }

        func close() {
            closed = true
            for end in [self, peer].compactMap({ $0 }) {
                end.pending?.resume(throwing: CancellationError())
                end.pending = nil
            }
        }
    }

    func testScreenClipboardSyncsOnlyNewCopiesAcrossTheMacScreenSession() async throws {
        try await withPeers { host, viewer, stun in
            let local = NSPasteboard.withUniqueName()
            let remote = NSPasteboard.withUniqueName()
            defer { local.releaseGlobally(); remote.releaseGlobally() }
            viewer.screenPasteboard = local
            host.screenPasteboard = remote
            local.setString("before viewer opt-in", forType: .string)
            remote.setString("before host opt-in", forType: .string)
            host.startHost()
            await viewer.receive(host.outboundCode, source: .directCamera, stunURL: stun)
            await host.receive(viewer.outboundCode, source: .directCamera, stunURL: stun)
            await viewer.receive(host.outboundCode, source: .directCamera, stunURL: stun)
            try await waitForConnection(host: host, viewer: viewer)
            viewer.setGuestScreenVisible(true, presentation: UUID())
            let recording = try await startSyntheticDisplay(on: host, allowControl: true)
            try recording.emitFrame(1, width: 320, height: 192)
            try await waitFor("Host can offer control") { host.canOfferRemoteControl }
            viewer.setClipboardEnabled(true)
            XCTAssertFalse(viewer.clipboardEnabled)
            await host.setRemoteControlAllowed(true)
            try await waitFor("Clipboard capability is bound to a visible screen and control grant") { viewer.canSyncClipboard }
            viewer.setClipboardEnabled(true)
            try await waitFor("Host starts its clipboard session") { host.clipboardEnabled }
            try await Task.sleep(for: .milliseconds(400))
            XCTAssertEqual(local.string(forType: .string), "before viewer opt-in")
            XCTAssertEqual(remote.string(forType: .string), "before host opt-in")

            let image = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(NSImage(systemSymbolName: "clipboard",
                accessibilityDescription: nil)?.tiffRepresentation))?.representation(using: .png, properties: [:]))
            let object = NSPasteboardItem()
            let objectType = NSPasteboard.PasteboardType("com.example.drawing-object")
            object.setData(image, forType: .png)
            object.setData(Data(repeating: 81, count: 48_000), forType: objectType)
            object.setString("図形", forType: .string)
            remote.clearContents()
            XCTAssertTrue(remote.writeObjects([object]))
            try await waitFor("Viewer receives the host object and fallback representations together") {
                local.string(forType: .string) == "図形"
            }
            XCTAssertEqual(local.data(forType: .png), image)
            XCTAssertEqual(local.data(forType: objectType), object.data(forType: objectType))
            let remoteCount = remote.changeCount
            try await Task.sleep(for: .milliseconds(400))
            XCTAssertEqual(remote.changeCount, remoteCount)

            let source = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".bin")
            let bytes = Data(repeating: 73, count: 128_000)
            try bytes.write(to: source)
            defer { try? FileManager.default.removeItem(at: source) }
            local.clearContents()
            XCTAssertTrue(local.writeObjects([source as NSURL]))
            try await waitFor("Host receives a local Finder file URL") { remote.string(forType: .fileURL) != nil }
            let target = try XCTUnwrap(remote.string(forType: .fileURL).flatMap(URL.init(string:)))
            XCTAssertNotEqual(source, target)
            XCTAssertEqual(target.lastPathComponent, source.lastPathComponent)
            XCTAssertEqual(try Data(contentsOf: target), bytes)

            viewer.setClipboardEnabled(false)
            try await waitFor("Host stops when the viewer switches off") { !host.clipboardEnabled }
            local.clearContents()
            local.setString("copied while off", forType: .string)
            viewer.setClipboardEnabled(true)
            try await waitFor("Second subscription is independent") { host.clipboardEnabled }
            try await Task.sleep(for: .milliseconds(400))
            XCTAssertEqual(remote.string(forType: .fileURL), target.absoluteString)
            XCTAssertEqual(local.string(forType: .string), "copied while off")
            local.clearContents()
            local.setString("再開後", forType: .string)
            try await waitFor("New text flows after re-enabling") { remote.string(forType: .string) == "再開後" }
            await host.setRemoteControlAllowed(false)
            try await waitFor("Revocation stops both ends") { !host.clipboardEnabled && !viewer.clipboardEnabled }
            XCTAssertFalse(viewer.canSyncClipboard)
        }
    }

    func testScreenAudioRequiresOptInForEachShareAndAudioFailureKeepsScreenConnected() async throws {
        try await withPeers { host, viewer, stun in
            host.startHost()
            await viewer.receive(host.outboundCode, source: .directCamera, stunURL: stun)
            await host.receive(viewer.outboundCode, source: .directCamera, stunURL: stun)
            await viewer.receive(host.outboundCode, source: .directCamera, stunURL: stun)
            try await waitForConnection(host: host, viewer: viewer)
            viewer.setScreenAudioEnabled(true)
            XCTAssertFalse(viewer.screenAudioEnabled)

            // Announce a test screen without capturing the test machine's output.
            host.captureDidStart(nil)
            try await waitFor("The viewer can request audio") { viewer.canRequestScreenAudio }
            XCTAssertFalse(viewer.screenAudioEnabled)
            XCTAssertFalse(host.transport.screenAudioRequested)
            XCTAssertFalse(viewer.canSendRemoteControl)
            viewer.setScreenAudioEnabled(true)
            try await waitFor("The host receives the audio subscription") { host.transport.screenAudioRequested }
            await host.transport.reportScreenAudioUnavailable()
            try await waitFor("A capture error turns off audio and offers a retry") {
                !viewer.screenAudioEnabled && viewer.screenAudioMessage != nil
            }
            XCTAssertEqual(viewer.phase, .connected)
            viewer.setScreenAudioEnabled(true)
            try await waitFor("The viewer can retry") { host.transport.screenAudioRequested }
            host.stopScreenSharing()
            try await waitFor("Withdrawing sharing also stops audio") {
                !viewer.canRequestScreenAudio && !viewer.screenAudioEnabled && !host.transport.screenAudioRequested
            }
            host.captureDidStart(nil)
            try await waitFor("The next share becomes available") { viewer.canRequestScreenAudio }
            XCTAssertFalse(viewer.screenAudioEnabled)
            XCTAssertFalse(host.transport.screenAudioRequested)
        }
    }

    func testScreenAudioPreferenceOffRefusesListenersAndKeepsTheScreenConnected() async throws {
        let suite = "JIKA.ScreenAudioPreference." + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        XCTAssertTrue(MacScreenSharingPreferences.sharesAudio(in: preferences), "A Mac that never chose keeps sharing its audio")
        MacScreenSharingPreferences.setSharesAudio(false, in: preferences)
        XCTAssertFalse(MacScreenSharingPreferences.sharesAudio(in: preferences))
        try await withPeers(hostPreferences: preferences) { host, viewer, stun in
            host.startHost()
            await viewer.receive(host.outboundCode, source: .directCamera, stunURL: stun)
            await host.receive(viewer.outboundCode, source: .directCamera, stunURL: stun)
            await viewer.receive(host.outboundCode, source: .directCamera, stunURL: stun)
            try await waitForConnection(host: host, viewer: viewer)

            // Announce a test screen without capturing the test machine's output.
            host.captureDidStart(nil)
            try await waitFor("The viewer can request audio") { viewer.canRequestScreenAudio }
            viewer.setScreenAudioEnabled(true)
            XCTAssertTrue(viewer.screenAudioEnabled)
            try await waitFor("The host answers that its audio is unavailable") {
                !viewer.screenAudioEnabled && viewer.screenAudioMessage == L("screen.audio.unavailable") &&
                    !host.transport.screenAudioRequested
            }
            XCTAssertFalse(host.isSendingScreenAudio)
            XCTAssertEqual(viewer.phase, .connected)
            XCTAssertTrue(viewer.canRequestScreenAudio)

            MacScreenSharingPreferences.setSharesAudio(true, in: preferences)
            viewer.setScreenAudioEnabled(true)
            try await waitFor("The next request is accepted once the setting is on") { host.transport.screenAudioRequested }
            XCTAssertTrue(viewer.screenAudioEnabled)
            // No display is visible in this test, so nothing is captured or sent.
            XCTAssertFalse(host.isSendingScreenAudio)

            MacScreenSharingPreferences.setSharesAudio(false, in: preferences)
            try await waitFor("Turning the setting off ends a subscription that is already open") {
                !host.transport.screenAudioRequested && !viewer.screenAudioEnabled && viewer.screenAudioMessage != nil
            }
            XCTAssertFalse(host.isSendingScreenAudio)
            XCTAssertEqual(host.phase, .connected)
            XCTAssertEqual(viewer.phase, .connected)
        }
    }

    func testCompactMacScreenToolbarSendsAudioAndShortcutsToPeer() async throws {
        let input = SyntheticMacMicrophone()
        try await withPeers(viewerMicrophone: ScreenMicrophoneSession(input: input)) { host, viewer, stun in
            @MainActor func connectAndShare(_ host: GuestConnectionModel, _ viewer: GuestConnectionModel, _ stun: String) async throws {
                host.startHost()
                await viewer.receive(host.outboundCode, source: .directCamera, stunURL: stun)
                await host.receive(viewer.outboundCode, source: .directCamera, stunURL: stun)
                await viewer.receive(host.outboundCode, source: .directCamera, stunURL: stun)
                try await waitForConnection(host: host, viewer: viewer)
                host.captureDidStart(nil)
                try await waitFor("The viewer can request audio") { viewer.canRequestScreenAudio }
                let name = "Screen Sharing Toolbar Test Mac"
                try await host.transport.sendDisplayName(name)
                try await waitFor("Use a consistent peer name in the compact layout") { viewer.peerDisplayName == name }
            }
            try await connectAndShare(host, viewer, stun)
            let suite = "JIKA.ShortcutForwarding." + UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defaults.set(true, forKey: MacScreenSharingPreferences.threeFingerSwipesKey)
            defer { defaults.removePersistentDomain(forName: suite) }
            @MainActor func screen() -> some View {
                ScreenStreamView(model: viewer, onReturn: {}).defaultAppStorage(defaults).id(UUID())
            }
            let view = NSHostingView(rootView: screen())
            let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 540, height: 240),
                                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            panel.contentView = view
            panel.center()
            panel.orderFront(nil)
            defer { panel.close() }
            @MainActor func snapshot(_ name: String) async throws {
                try await Task.sleep(for: .milliseconds(120))
                view.layoutSubtreeIfNeeded()
                let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: bitmap)
                let attachment = XCTAttachment(data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])),
                                               uniformTypeIdentifier: "public.png")
                attachment.name = name
                attachment.lifetime = .keepAlways
                add(attachment)
            }
            @MainActor func click(x: CGFloat, fromTop y: CGFloat) throws {
                let location = view.convert(NSPoint(x: x, y: view.isFlipped ? y : view.bounds.height - y), to: nil)
                @MainActor func event(_ kind: NSEvent.EventType) throws -> NSEvent {
                    try XCTUnwrap(NSEvent.mouseEvent(with: kind, location: location, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                        context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                }
                NSApp.postEvent(try event(.leftMouseUp), atStart: true)
                panel.sendEvent(try event(.leftMouseDown))
            }
            @MainActor func visibleControl<T: NSView>(_ type: T.Type, in node: NSView) -> T? {
                if let control = node as? T, !control.visibleRect.isEmpty { return control }
                return node.subviews.lazy.compactMap { visibleControl(type, in: $0) }.first
            }
            // At the minimum Mac window width the controls share a row below the peer name.
            @MainActor func clickCompactIcon(at x: CGFloat) throws { try click(x: x, fromTop: 50) }
            let shortcutMenuX: CGFloat = 200
            let forwardingX: CGFloat = 272
            let threeFingerX: CGFloat = 333
            let textEntryX: CGFloat = 387
            try await snapshot("view-only")
            try click(x: view.bounds.maxX - 24, fromTop: 20)
            try await waitFor("Pressing the speaker subscribes to host audio") { host.transport.screenAudioRequested }
            // In view-only mode the microphone button is just left of the
            // speaker. A host with no visible display must reject the request.
            try click(x: view.bounds.maxX - 72, fromTop: 20)
            try await waitFor("Microphone denial is visible without interrupting listening") {
                viewer.microphone.message == L("screen.microphone.host.screen")
            }
            XCTAssertTrue(viewer.screenAudioEnabled)
            XCTAssertTrue(host.transport.screenAudioRequested)
            XCTAssertEqual(input.requested, 0)
            try await snapshot("mic-denied")
            viewer.microphone.setEnabled(false)
            let packets = try await GuestVideoTestSource.packets(width: 320, height: 192, count: 1)
            _ = try await host.transport.sendGuestVideoPacket(try XCTUnwrap(packets.first))
            var received: [GuestInputFrame] = []
            host.transport.onGuestInput = { _, frame in received.append(frame) }
            try await host.transport.setGuestControlGrant(UUID())
            try await waitFor("A visible, controllable screen offers shortcuts") { viewer.draftInputGrant != nil }
            try await snapshot("control")
            try clickCompactIcon(at: textEntryX)
            try await waitFor("The text field icon opens the remote text entry form") {
                visibleControl(NSTextField.self, in: view)?.placeholderString == L("control.text.to.send")
            }
            try clickCompactIcon(at: textEntryX)
            try await waitFor("Clicking the text field icon again closes the form") {
                visibleControl(NSTextField.self, in: view)?.placeholderString != L("control.text.to.send")
            }
            try clickCompactIcon(at: threeFingerX)
            try await waitFor("The swipe icon updates the shared preference and the connected screen") {
                !defaults.bool(forKey: MacScreenSharingPreferences.threeFingerSwipesKey) &&
                    visibleControl(MacRemoteControlSurface.PointerView.self, in: view)?.swipeMode == nil
            }
            try clickCompactIcon(at: threeFingerX)
            try await waitFor("The swipe icon restores the selected shortcut mode") {
                visibleControl(MacRemoteControlSurface.PointerView.self, in: view)?.swipeMode == .shortcut
            }
            XCTAssertEqual(visibleControl(MacRemoteControlSurface.PointerView.self, in: view)?.sendShortcuts, false)
            try clickCompactIcon(at: forwardingX)
            try await waitFor("Enabling shortcut forwarding saves the selection") {
                defaults.bool(forKey: MacScreenSharingPreferences.sendShortcutsKey)
            }
            try await withPeers { otherHost, otherViewer, otherStun in
                try await connectAndShare(otherHost, otherViewer, otherStun)
                let otherScreen = NSHostingView(rootView: ScreenStreamView(model: otherViewer).defaultAppStorage(defaults))
                let otherWindow = NSPanel(contentRect: view.bounds, styleMask: [.borderless, .nonactivatingPanel],
                                          backing: .buffered, defer: false)
                otherWindow.isReleasedWhenClosed = false
                otherWindow.contentView = otherScreen
                otherWindow.orderBack(nil)
                defer { otherWindow.close() }
                _ = try await otherHost.transport.sendGuestVideoPacket(try XCTUnwrap(packets.first))
                try await otherHost.transport.setGuestControlGrant(UUID())
                try await waitFor("The second peer opens with the same shortcut setting") {
                    visibleControl(MacRemoteControlSurface.PointerView.self, in: otherScreen)?.sendShortcuts == true
                }
                try clickCompactIcon(at: threeFingerX)
                try await waitFor("Turning off swipes applies to both viewers without changing keyboard forwarding") {
                    let other = visibleControl(MacRemoteControlSurface.PointerView.self, in: otherScreen)
                    return other?.swipeMode == nil && other?.sendShortcuts == true &&
                        !defaults.bool(forKey: MacScreenSharingPreferences.threeFingerSwipesKey)
                }
                try await snapshot("keyboard-on-swipe-off")
                defaults.set(true, forKey: MacScreenSharingPreferences.threeFingerSwipesKey)
                try await waitFor("The saved swipe setting enables both connected viewers") {
                    visibleControl(MacRemoteControlSurface.PointerView.self, in: view)?.swipeMode == .shortcut &&
                        visibleControl(MacRemoteControlSurface.PointerView.self, in: otherScreen)?.swipeMode == .shortcut
                }
                defaults.set(false, forKey: MacScreenSharingPreferences.sendShortcutsKey)
                try await waitFor("Changing the preference updates both connected peers") {
                    visibleControl(MacRemoteControlSurface.PointerView.self, in: view)?.sendShortcuts == false &&
                        visibleControl(MacRemoteControlSurface.PointerView.self, in: otherScreen)?.sendShortcuts == false
                }
                try clickCompactIcon(at: forwardingX)
                try await waitFor("Changing the first toolbar immediately enables shortcuts for the other peer") {
                    visibleControl(MacRemoteControlSurface.PointerView.self, in: otherScreen)?.sendShortcuts == true
                }
            }
            for (x, action) in [(33, ScreenSystemAction.missionControl), (85, .previousDesktop), (137, .nextDesktop)] {
                try clickCompactIcon(at: CGFloat(x))
                try await waitFor("The toolbar sends " + action.rawValue) { received.last == .systemAction(action) }
            }
            panel.setContentSize(NSSize(width: 1024, height: 240))
            panel.center()
            try await snapshot("wide")
            try click(x: view.bounds.maxX - 24, fromTop: 20)
            try await waitFor("The speaker in the single-row layout stops host audio") { !host.transport.screenAudioRequested }
            panel.setContentSize(NSSize(width: 540, height: 240))
            viewer.stop()
            try await waitFor("The first connection ends") { host.phase == .ended }
            try await connectAndShare(host, viewer, stun)
            view.rootView = screen()
            _ = try await host.transport.sendGuestVideoPacket(try XCTUnwrap(packets.first))
            try await host.transport.setGuestControlGrant(UUID())
            host.transport.onGuestInput = { _, frame in received.append(frame) }
            try await waitFor("The new connection restores shortcut forwarding on the incoming video") {
                visibleControl(MacRemoteControlSurface.PointerView.self, in: view)?.sendShortcuts == true
            }
            let surface = try XCTUnwrap(visibleControl(MacRemoteControlSurface.PointerView.self, in: view))
            XCTAssertEqual(surface.swipeMode, .shortcut)
            defaults.set(ScreenSwipeMode.direct.rawValue, forKey: ScreenSwipeMode.preferenceKey)
            try await waitFor("Direct mode does not substitute shortcuts on an unsupported host") {
                surface.swipeMode == nil
            }
            try await host.transport.setGuestControlGrant(UUID(), directTrackpad: true)
            try await waitFor("A capable host receives three contacts in direct mode") { surface.swipeMode == .direct }
            try clickCompactIcon(at: forwardingX)
            try await waitFor("Direct swipes stay enabled when keyboard shortcut forwarding is turned off") {
                !surface.sendShortcuts && surface.allowedTouchTypes.contains(.indirect) &&
                    defaults.object(forKey: MacScreenSharingPreferences.sendShortcutsKey) as? Bool == false
            }
            try clickCompactIcon(at: threeFingerX)
            try await waitFor("The swipe button stops direct touches") { !surface.allowedTouchTypes.contains(.indirect) }
            try clickCompactIcon(at: threeFingerX)
            try await waitFor("Re-enabling swipes restores direct transmission") { surface.swipeMode == .direct }
            let contacts: [AnyHashable: CGPoint] = [1: .init(x: 0.3, y: 0.2), 2: .init(x: 0.5, y: 0.3), 3: .init(x: 0.7, y: 0.2)]
            let moved = contacts.mapValues { CGPoint(x: $0.x, y: $0.y + 0.2) }
            surface.handleSwipe(contacts, beginsSequence: true)
            surface.handleSwipe(moved, remainingAfterLift: 0)
            try await waitFor("The peer receives the liftoff") { received.last == .trackpad(.init(phase: .ended, contacts: [])) }
            let phases = received.compactMap { frame -> TrackpadContactFrame.Phase? in
                guard case let .trackpad(sample) = frame else { return nil }
                return sample.phase
            }
            XCTAssertEqual(phases, [.began, .moved, .ended])
            // AppKit tracks the open menu on the main run loop.
            let menuTracking = NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)
                .compactMap { $0.object as? NSMenu }
                .sink { menu in
                    let selectCopy: @MainActor @Sendable () -> Void = {
                        XCTAssertFalse(menu.items.contains { $0.title == L("screen.trackpad.swipes") })
                        for action in ScreenSystemAction.allCases {
                            XCTAssertEqual(menu.indexOfItem(withTitle: action.title), -1)
                        }
                        let index = menu.items.firstIndex { $0.title.contains("⌘C") }
                        menu.cancelTracking()
                        if let index { menu.performActionForItem(at: index) }
                    }
                    RunLoop.main.perform(inModes: [.eventTracking, .default]) { MainActor.assumeIsolated(selectCopy) }
                }
            defer { menuTracking.cancel() }
            try clickCompactIcon(at: shortcutMenuX)
            try await waitFor("The shortcut menu sends Copy with forwarding off") { received.last == .key(.c, modifiers: [.command]) }
            try await host.transport.setGuestControlGrant(nil)
            try await waitFor("Input was revoked") { viewer.draftInputGrant == nil }
            try await snapshot("revoked")
        }
    }

    func testClosingGuestConnectionDetailsKeepsThePeerConnected() async throws {
        try await withPeers { host, viewer, stun in
            host.startHost()
            await viewer.receive(host.outboundCode, source: .directCamera, stunURL: stun)
            await host.receive(viewer.outboundCode, source: .directCamera, stunURL: stun)
            await viewer.receive(host.outboundCode, source: .directCamera, stunURL: stun)
            try await waitForConnection(host: host, viewer: viewer)
            let startedAt = try XCTUnwrap(host.connectedAt)

            let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 600, height: 650),
                                styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            panel.hidesOnDeactivate = false
            let sheet = DetailsSheetState()
            panel.contentViewController = NSHostingController(rootView: DetailsPresenter(guest: host, sheet: sheet))
            panel.orderFront(nil)
            defer { panel.close() }

            sheet.showing = true
            try await waitFor("The connected guest's details appear") { panel.attachedSheet?.isVisible == true }
            sheet.showing = false
            try await waitFor("Closing details detaches the sheet") { panel.attachedSheet == nil }

            XCTAssertEqual(host.phase, .connected)
            XCTAssertEqual(viewer.phase, .connected)
            XCTAssertEqual(host.connectedAt, startedAt)
            XCTAssertFalse(viewer.remoteScreenAvailable)
            try await host.transport.setGuestScreenAvailable(true)
            try await waitFor("The same connection still delivers a service announcement") { viewer.remoteScreenAvailable }
            sheet.showing = true
            try await waitFor("The same peer's details reopen") { panel.attachedSheet?.isVisible == true }
            viewer.stop()
            try await waitFor("A remote disconnect dismisses its details") {
                host.phase == .ended && !sheet.showing && panel.attachedSheet == nil
            }
        }
    }

    func testInputBetweenRecorderInterruptionAndDisplaySleepPreservesControlOnWake() async throws {
        try await withPeers { host, viewer, stun in
            host.startHost()
            await viewer.receive(host.outboundCode, source: .directCamera, stunURL: stun)
            await host.receive(viewer.outboundCode, source: .directCamera, stunURL: stun)
            await viewer.receive(host.outboundCode, source: .directCamera, stunURL: stun)
            try await waitForConnection(host: host, viewer: viewer)

            let bounds = CGRect(x: 0, y: 0, width: 64, height: 32)
            var state = GuestScreenCapture.DisplayState.awake(bounds)
            var recorders: [GuestDisplaySleepTests.Recording] = []
            var wakes = 0
            var environment = GuestScreenCapture.Environment()
            environment.center = NotificationCenter()
            environment.sessionActive = { true }
            environment.hasAccess = { true }
            environment.hasAccessibilityAccess = { true }
            environment.requestDisplayWake = { wakes += 1; return true }
            environment.inputBounds = { _ in bounds }
            environment.displayState = { _ in state }
            environment.makeRecorder = { _, _, _, onStop in
                let recorder = GuestDisplaySleepTests.Recording(onStop: onStop)
                recorders.append(recorder)
                return recorder
            }
            var posted = 0
            let input = GuestScreenInput(environment: .init(isTrusted: { true }, permitsInteraction: { true },
                bounds: { _ in bounds }, focusedApplication: { _ in nil }, post: { _ in posted += 1; return true }))
            var grant: UUID?
            let receiveGrant = try XCTUnwrap(viewer.transport.onGuestControlGrant)
            viewer.transport.onGuestControlGrant = { grant = $0; receiveGrant($0) }
            let receiveInput = try XCTUnwrap(host.transport.onGuestInput)
            let click = GuestInputFrame.click(x: 0.5, y: 0.5)
            await host.startSharing(displayID: 91, environment: environment, input: input)
            let first = try XCTUnwrap(recorders.first)
            try first.emitFrame(1)
            try await waitFor("The selected display accepts control") { host.canOfferRemoteControl }
            await host.setRemoteControlAllowed(true)
            try await waitFor("The viewer receives its grant") { grant != nil }
            let beforeSleep = try XCTUnwrap(grant)

            first.reportFailure()
            receiveInput(beforeSleep, click)
            XCTAssertEqual(posted, 0)
            XCTAssertTrue(host.permitsRemoteControl)
            // The built-in panel is still online, but Quartz can mark it inactive before
            // NSWorkspace announces display sleep. The viewer should keep the same share.
            state = .inactive
            try await waitFor("An online, inactive display offers wake without closing the viewer") {
                viewer.remoteScreenAvailable && viewer.isRemoteDisplayAsleep && viewer.canSendRemoteControl
            }
            viewer.requestRemoteDisplayWake()
            try await waitFor("The authorized viewer can wake the selected display") { wakes == 1 }
            XCTAssertEqual(posted, 0)
            state = .asleep
            environment.center.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
            try await waitFor("The viewer sees the sleeping display") { viewer.isRemoteDisplayAsleep }
            state = .awake(.zero)
            environment.center.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
            XCTAssertEqual(recorders.count, 1)
            state = .awake(bounds)
            environment.center.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
            XCTAssertEqual(recorders.count, 2)
            try XCTUnwrap(recorders.last).emitFrame(2)
            try await waitFor("Wake rotates the grant after a visible frame") {
                !viewer.isRemoteDisplayAsleep && grant != nil && grant != beforeSleep
            }
            receiveInput(beforeSleep, click)
            XCTAssertEqual(posted, 0)
            receiveInput(try XCTUnwrap(grant), click)
            XCTAssertEqual(posted, 1)
        }
    }

    func testGuestCanViewSleepingDisplayAndWakeOnlyAfterControlIsAllowed() async throws {
        try await withPeers { host, viewer, stun in
            host.startHost()
            await viewer.receive(host.outboundCode, source: .directCamera, stunURL: stun)
            await host.receive(viewer.outboundCode, source: .directCamera, stunURL: stun)
            await viewer.receive(host.outboundCode, source: .directCamera, stunURL: stun)
            try await waitForConnection(host: host, viewer: viewer)

            let displayID: CGDirectDisplayID = 91
            var wakes = 0
            var environment = GuestScreenCapture.Environment()
            environment.center = NotificationCenter()
            environment.sessionActive = { true }
            environment.hasAccess = { true }
            environment.hasAccessibilityAccess = { true }
            environment.displayState = { $0 == displayID ? .asleep : .offline }
            environment.requestDisplayWake = { wakes += 1; return true }
            await host.startSharing(displayID: displayID, environment: environment)
            try await waitFor("Guest sees the selected sleeping display before its first frame") {
                viewer.remoteScreenAvailable && viewer.isRemoteDisplayAsleep && host.canOfferRemoteControl
            }
            XCTAssertEqual(host.sharingDisplayID, displayID)
            XCTAssertNil(host.sharedDisplay)
            XCTAssertNil(viewer.receivedImage)
            XCTAssertFalse(viewer.canSendRemoteControl)
            viewer.requestRemoteDisplayWake()

            await host.setRemoteControlAllowed(true)
            try await waitFor("Explicit permission enables wake on this guest connection") { viewer.canSendRemoteControl }
            XCTAssertEqual(wakes, 0)
            viewer.requestRemoteDisplayWake()
            try await waitFor("The guest's wake request reaches the selected Mac") { wakes == 1 }

            host.stopScreenSharing()
            try await waitFor("Stopping the sleeping share clears its status and input grant") {
                !viewer.remoteScreenAvailable && !viewer.isRemoteDisplayAsleep && !viewer.canSendRemoteControl
            }
            XCTAssertNil(host.sharingDisplayID)
            XCTAssertEqual(viewer.phase, .connected)
        }
    }

    func testScreenTabFollowsItsGuestGrantAndLeavesTheConnectionOpen() async throws {
        try await withPeers { host, viewer, stun in
            host.startHost()
            await viewer.receive(host.outboundCode, source: .directCamera, stunURL: stun)
            await host.receive(viewer.outboundCode, source: .directCamera, stunURL: stun)
            await viewer.receive(host.outboundCode, source: .directCamera, stunURL: stun)
            try await waitForConnection(host: host, viewer: viewer)
            let terminal = try XCTUnwrap(viewer.terminalSession)
            let workspace = TerminalWorkspace(model: terminal)
            let peer = TerminalWorkspace.RemotePeer(session: terminal, name: "Test device", guest: viewer)
            workspace.setRemotePeers([peer])
            @MainActor func openScreen() -> MacPeerToolTab? { workspace.openTool(.screen, for: peer) }
            XCTAssertNil(openScreen())

            try await host.transport.setGuestScreenAvailable(true)
            try await waitFor("The plus menu offers the guest screen without shell access") { workspace.toolDestinations.map(\.kind) == [.screen] }
            let first = try XCTUnwrap(openScreen())
            XCTAssertEqual(workspace.selectedTabID, first.id)
            XCTAssertTrue(openScreen() === first)
            XCTAssertTrue(workspace.toolDestinations.isEmpty)
            workspace.closeTab(first.id)
            XCTAssertEqual(workspace.toolDestinations.map(\.kind), [.screen])
            XCTAssertEqual(viewer.phase, .connected)
            XCTAssertTrue(viewer.remoteScreenAvailable)

            let second = try XCTUnwrap(openScreen())
            XCTAssertFalse(first === second)
            let sibling = workspace.makeSibling()
            XCTAssertTrue(workspace.transferTab(second.id, to: sibling, at: 0))
            XCTAssertTrue(sibling.toolTabs.first === second)
            XCTAssertTrue(openScreen() === second)
            XCTAssertFalse(workspace.hasTabs)
            try await host.transport.setGuestScreenAvailable(false)
            try await waitFor("Revoking the screen grant closes its tab in the current window") { !sibling.hasTabs }
            XCTAssertNil(openScreen())
            XCTAssertEqual(viewer.phase, .connected)

            try await host.transport.setGuestScreenAvailable(true)
            try await waitFor("Guest grants screen sharing again") { viewer.remoteScreenAvailable }
            _ = try XCTUnwrap(openScreen())
            host.stop()
            try await waitFor("A disconnection also closes the viewer") { !workspace.hasTabs }
        }
    }

    func testGuestMacMicrophoneRequiresVisibleScreenAndHostPermission() async throws {
        guard #available(macOS 14.2, *) else { throw XCTSkip("Requires macOS 14.2") }
        let suite = UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let input = SyntheticMacMicrophone()
        let output = SyntheticMacMicrophoneOutput()
        try await withPeers(hostPreferences: preferences, hostMicrophone: ScreenMicrophoneSession(output: output),
                            viewerMicrophone: ScreenMicrophoneSession(input: input)) { host, viewer, stun in
            host.startHost()
            await viewer.receive(host.outboundCode, source: .directCamera, stunURL: stun)
            await host.receive(viewer.outboundCode, source: .directCamera, stunURL: stun)
            await viewer.receive(host.outboundCode, source: .directCamera, stunURL: stun)
            try await waitForConnection(host: host, viewer: viewer)
            let recording = try await startSyntheticDisplay(on: host)
            try recording.emitFrame(1, width: 320, height: 192)
            try await waitFor("Guest screen available") { viewer.remoteScreenAvailable && host.isSharing }
            XCTAssertFalse(viewer.canSendRemoteControl)
            XCTAssertFalse(viewer.screenAudioEnabled)
            host.microphone.setEnabled(true)
            XCTAssertEqual(host.microphone.state, .off)
            viewer.microphone.setEnabled(true)
            XCTAssertEqual(viewer.microphone.state, .off)
            let first = UUID(), second = UUID()
            viewer.setGuestScreenVisible(true, presentation: first)
            viewer.microphone.setEnabled(true)
            try await waitFor("Permission refused before capture") {
                viewer.microphone.message == L("screen.microphone.host.disabled")
            }
            XCTAssertEqual(input.requested, 0)
            preferences.set(true, forKey: MacScreenSharingPreferences.receiveMicrophoneKey)
            viewer.microphone.setEnabled(true)
            try await waitFor("Viewer active") { viewer.microphone.state == .active }
            let sink = try XCTUnwrap(input.sink)
            sink.append(try SyntheticMacMicrophone.sample())
            try await waitFor("Guest voice reaches the virtual input adapter") { !output.packets.isEmpty }
            let toolbar = NSHostingView(rootView: GuestRemoteControlBar(
                screen: viewer, sendShortcuts: .constant(false), threeFingerSwipesEnabled: .constant(false),
                captureStatus: .idle))
            toolbar.frame = NSRect(x: 0, y: 0, width: 540, height: 110)
            let panel = NSPanel(contentRect: toolbar.frame, styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            panel.contentView = toolbar
            defer { panel.close() }
            toolbar.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(toolbar.bitmapImageRepForCachingDisplay(in: toolbar.bounds))
            toolbar.cacheDisplay(in: toolbar.bounds, to: bitmap)
            let attachment = XCTAttachment(data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])),
                                           uniformTypeIdentifier: "public.png")
            attachment.name = "mac-mic-active"
            attachment.lifetime = .keepAlways
            self.add(attachment)
            XCTAssertFalse(viewer.screenAudioEnabled)
            viewer.setGuestScreenVisible(true, presentation: second)
            viewer.setGuestScreenVisible(false, presentation: first)
            XCTAssertEqual(viewer.microphone.state, .active)
            viewer.setGuestScreenVisible(false, presentation: second)
            XCTAssertEqual(viewer.microphone.state, .off)
            XCTAssertNil(input.sink)
            try await waitFor("Receiver discards media") { output.stopped == 1 }
            viewer.setGuestScreenVisible(true, presentation: first)
            XCTAssertEqual(viewer.microphone.state, .off)
            viewer.microphone.setEnabled(true)
            try await waitFor("Fresh microphone after new opt-in") { viewer.microphone.state == .active }
            preferences.set(false, forKey: MacScreenSharingPreferences.receiveMicrophoneKey)
            NotificationCenter.default.post(name: MacScreenSharingPreferences.microphoneDidChange, object: nil)
            try await waitFor("Revocation closes microphone only") { viewer.microphone.state == .off }
            XCTAssertEqual(viewer.phase, .connected)
            XCTAssertTrue(viewer.remoteScreenAvailable)
            XCTAssertNil(input.sink)
            preferences.set(true, forKey: MacScreenSharingPreferences.receiveMicrophoneKey)
            viewer.microphone.setEnabled(true)
            try await waitFor("Last microphone accepted") { viewer.microphone.state == .active }
            viewer.stop()
            XCTAssertNil(input.sink)
            XCTAssertEqual(viewer.microphone.state, .off)
        }
    }

    func testHiddenGuestScreenPausesTheSenderUntilTheViewerReturns() async throws {
        try await withPeers { host, viewer, stun in
            host.startHost()
            await viewer.receive(host.outboundCode, source: .directCamera, stunURL: stun)
            await host.receive(viewer.outboundCode, source: .directCamera, stunURL: stun)
            await viewer.receive(host.outboundCode, source: .directCamera, stunURL: stun)
            try await waitForConnection(host: host, viewer: viewer)
            let recording = try await startSyntheticDisplay(on: host)
            try recording.emitFrame(1, width: 320, height: 192)
            try await waitFor("Guest screen is available") { viewer.remoteScreenAvailable }

            let terminal = try XCTUnwrap(viewer.terminalSession)
            let workspace = TerminalWorkspace(model: terminal)
            defer { workspace.closeAll() }
            let pane = NSHostingView(rootView: TerminalWorkspaceView(workspace: workspace))
            pane.frame = CGRect(x: 0, y: 0, width: 600, height: 400)
            try XCTUnwrap(viewer.transport.webView.superview).addSubview(pane)
            let other = try XCTUnwrap(workspace.createLocalTerminalForPeer(environment: ["SHELL":"/bin/sh", "PATH":"/bin:/usr/bin"]))
            let tab = try XCTUnwrap(workspace.openTool(.screen, for: .init(session: terminal, name: "Guest Mac", guest: viewer)))
            try await waitFor("The selected guest screen decodes the desktop") { viewer.receivedImage != nil }
            workspace.selectTab(other)
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertFalse(host.transport.guestVideoViewerPaused)
            try await waitFor("Host pauses video when the tab stays hidden") { host.transport.guestVideoViewerPaused }
            let pausedBytes = try XCTUnwrap(viewer.receivedVideoCounters?.packetBytes)
            try recording.emitFrame(2, width: 320, height: 192)
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(viewer.receivedVideoCounters?.packetBytes, pausedBytes)
            XCTAssertNil(viewer.receivedImage)
            XCTAssertTrue(viewer.terminalSession === terminal)
            XCTAssertEqual(viewer.phase, .connected)
            workspace.selectTab(tab.id)
            try await waitFor("The visible tab resumes the host and decodes the retained desktop") {
                !host.transport.guestVideoViewerPaused && viewer.receivedImage != nil &&
                    (viewer.receivedVideoCounters?.packetBytes ?? 0) > pausedBytes
            }
        }
    }

    func testGuestScreenTabKeepsClipboardSyncWhileHiddenAndClosingTheTabEndsIt() async throws {
        try await withPeers { host, viewer, stun in
            let local = NSPasteboard.withUniqueName()
            let remote = NSPasteboard.withUniqueName()
            defer { local.releaseGlobally(); remote.releaseGlobally() }
            viewer.screenPasteboard = local
            host.screenPasteboard = remote
            host.startHost()
            await viewer.receive(host.outboundCode, source: .directCamera, stunURL: stun)
            await host.receive(viewer.outboundCode, source: .directCamera, stunURL: stun)
            await viewer.receive(host.outboundCode, source: .directCamera, stunURL: stun)
            try await waitForConnection(host: host, viewer: viewer)
            let recording = try await startSyntheticDisplay(on: host, allowControl: true)
            try recording.emitFrame(1, width: 320, height: 192)
            try await waitFor("Guest screen is available") { viewer.remoteScreenAvailable }

            let terminal = try XCTUnwrap(viewer.terminalSession)
            let workspace = TerminalWorkspace(model: terminal)
            defer { workspace.closeAll() }
            let pane = NSHostingView(rootView: TerminalWorkspaceView(workspace: workspace))
            pane.frame = CGRect(x: 0, y: 0, width: 600, height: 400)
            try XCTUnwrap(viewer.transport.webView.superview).addSubview(pane)
            let other = try XCTUnwrap(workspace.createLocalTerminalForPeer(environment: ["SHELL":"/bin/sh", "PATH":"/bin:/usr/bin"]))
            let tab = try XCTUnwrap(workspace.openTool(.screen, for: .init(session: terminal, name: "Guest Mac", guest: viewer)))
            try await waitFor("The selected guest screen decodes the desktop") { viewer.receivedImage != nil }
            try await waitFor("Host can offer control") { host.canOfferRemoteControl }
            await host.setRemoteControlAllowed(true)
            try await waitFor("The viewer can sync the clipboard") { viewer.canSyncClipboard }
            viewer.setClipboardEnabled(true)
            try await waitFor("Host starts its clipboard session") { host.clipboardEnabled }

            workspace.selectTab(other)
            try await waitFor("Host pauses video when the tab stays hidden") { host.transport.guestVideoViewerPaused }
            XCTAssertTrue(viewer.clipboardEnabled && host.clipboardEnabled, "Hiding the screen keeps the clipboard in sync")
            local.clearContents()
            local.setString("hidden viewer copy", forType: .string)
            try await waitFor("A copy on the viewer reaches the host while the screen is hidden") {
                remote.string(forType: .string) == "hidden viewer copy"
            }
            remote.clearContents()
            remote.setString("hidden host copy", forType: .string)
            try await waitFor("A copy on the host reaches the viewer while the screen is hidden") {
                local.string(forType: .string) == "hidden host copy"
            }

            workspace.selectTab(tab.id)
            try await waitFor("The visible tab resumes video") { !host.transport.guestVideoViewerPaused && viewer.receivedImage != nil }
            XCTAssertTrue(viewer.clipboardEnabled)
            workspace.closeTab(tab.id)
            try await waitFor("Closing the screen tab ends the sync on both Macs") { !viewer.clipboardEnabled && !host.clipboardEnabled }
            XCTAssertEqual(viewer.phase, .connected)
            local.clearContents()
            local.setString("after the tab closed", forType: .string)
            try await Task.sleep(for: .milliseconds(400))
            XCTAssertEqual(remote.string(forType: .string), "hidden host copy")
        }
    }

    private final class DetailsSheetState: ObservableObject {
        @Published var showing = false
    }

    private struct DetailsPresenter: View {
        let guest: GuestConnectionModel
        @ObservedObject var sheet: DetailsSheetState

        var body: some View {
            Color.clear.frame(width: 600, height: 650)
                .sheet(isPresented: $sheet.showing) { ConnectionDetailsView(guest: guest) }
        }
    }

    func testQRScreenUsesViewerPreferenceAndHostCeilingBeforeAndDuringSharing() async throws {
        let viewerSuite = "JIKA.screen.viewer." + UUID().uuidString
        let hostSuite = "JIKA.screen.host." + UUID().uuidString
        let viewerPreferences = try XCTUnwrap(UserDefaults(suiteName: viewerSuite))
        let hostPreferences = try XCTUnwrap(UserDefaults(suiteName: hostSuite))
        defer {
            viewerPreferences.removePersistentDomain(forName: viewerSuite)
            hostPreferences.removePersistentDomain(forName: hostSuite)
        }
        ScreenQualityPreferences.save(.medium, in: viewerPreferences)
        ScreenQualityPreferences.saveMinimumFPS(0.5, in: viewerPreferences)
        ScreenQualityPreferences.save(.low, for: .send, in: hostPreferences)
        ScreenQualityPreferences.saveMinimumFPS(5, in: hostPreferences)
        try await withPeers(hostPreferences: hostPreferences, viewerPreferences: viewerPreferences) { host, viewer, stun in
            host.startHost()
            await viewer.receive(host.outboundCode, source: .directCamera, stunURL: stun)
            await host.receive(viewer.outboundCode, source: .directCamera, stunURL: stun)
            await viewer.receive(host.outboundCode, source: .directCamera, stunURL: stun)
            try await waitForConnection(host: host, viewer: viewer)
            XCTAssertEqual(viewer.videoPreference, ScreenVideoPreference(quality: .medium, minimumFPS: 0.5))
            XCTAssertEqual(host.videoPreference, ScreenVideoPreference(quality: .low, minimumFPS: 0.5))
            XCTAssertFalse(host.isSharing)

            host.captureDidStart(nil)
            ScreenQualityPreferences.save(.high, for: .send, in: hostPreferences)
            try await waitFor("The new sender ceiling reapplies the existing viewer preference") {
                host.videoPreference == ScreenVideoPreference(quality: .medium, minimumFPS: 0.5)
            }
            ScreenQualityPreferences.save(.high, in: viewerPreferences)
            try await waitFor("An active QR screen receives the viewer's new preference") { host.videoPreference.quality == .high }
            for fps: Double in [2.5, 11] {
                ScreenQualityPreferences.saveMinimumFPS(fps, in: viewerPreferences)
                try await waitFor("An active QR screen can request a different cadence without changing quality") {
                    host.videoPreference == ScreenVideoPreference(quality: .high, minimumFPS: fps)
                }
            }
            ScreenQualityPreferences.save(.low, in: viewerPreferences)
            try await waitFor("An active QR screen can decrease bandwidth") { host.videoPreference.quality == .low }
            XCTAssertTrue(host.isSharing)
            XCTAssertFalse(host.permitsRemoteControl)
            await assertRejected("A sender cannot change the receiving device's preference") {
                try await host.transport.requestVideoQuality(.init(quality: .high))
            }
        }
    }

    func testStillDesktopNegotiatesCodecReplaysOnRequestAndFallsBackWithoutNewCapture() async throws {
        try await withPeers { host, viewer, stun in
            host.startHost()
            await viewer.receive(host.outboundCode, source: .directCamera, stunURL: stun)
            await host.receive(viewer.outboundCode, source: .directCamera, stunURL: stun)
            await viewer.receive(host.outboundCode, source: .directCamera, stunURL: stun)
            try await waitForConnection(host: host, viewer: viewer)
            let preferred: GuestVideoCodec = GuestVideoCodec.canDecodeHEVC ? .hevc : .h264
            try await waitFor("Viewer's codec preference reaches the Mac") { host.transport.requestedVideoCodec == preferred }
            let requireHardware = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary
            let canEncode = VTCopySupportedPropertyDictionaryForEncoder(width: 320, height: 192, codecType: kCMVideoCodecType_HEVC,
                                                                        encoderSpecification: requireHardware, encoderIDOut: nil,
                                                                        supportedPropertiesOut: nil) == noErr
            let initialCodec: GuestVideoCodec = canEncode ? preferred : .h264
            let receive = try XCTUnwrap(viewer.transport.onGuestVideoPacket)
            var packets = [GuestVideoPacket]()
            viewer.transport.onGuestVideoPacket = { data in
                if let packet = GuestVideoPacket.parse(data) { packets.append(packet) }
                receive(data)
            }
            let recording = try await startSyntheticDisplay(on: host)
            try recording.emitFrame(1, width: 320, height: 192)
            try await waitFor("One captured picture is decoded") {
                viewer.receivedImage?.width == 320 && viewer.receivedVideoCodec == initialCodec
            }
            let initial = try XCTUnwrap(packets.last)
            XCTAssertTrue(initial.isKeyFrame)
            try await viewer.transport.requestGuestVideoKeyframe()
            try await waitFor("Viewer receives an independent replay without another capture") {
                packets.contains { $0.streamID == initial.streamID && $0.sequence > initial.sequence && $0.isKeyFrame }
            }
            if initialCodec == .hevc {
                try await viewer.transport.setGuestVideoCodec(.h264, screenID: nil)
                try await waitFor("Downgrading sends the cached picture in a fresh H.264 stream") {
                    viewer.receivedVideoCodec == .h264 && packets.last?.streamID != initial.streamID && packets.last?.isKeyFrame == true
                }
            }
            let compact = try XCTUnwrap(ScreenVideoViewport(width: 200, height: 150))
            try await viewer.transport.requestVideoViewport(compact)
            try await waitFor("A small viewport resizes the still desktop over the same connection") {
                viewer.receivedImage?.width == 200 && viewer.receivedImage?.height == 120
            }
            let zoomed = try XCTUnwrap(ScreenVideoViewport(width: 400, height: 300))
            try await viewer.transport.requestVideoViewport(zoomed)
            try await waitFor("Magnifying the viewer restores available source detail without upscaling") {
                viewer.receivedImage?.width == 320 && viewer.receivedImage?.height == 192
            }
            XCTAssertEqual(viewer.phase, .connected)
            XCTAssertEqual(host.phase, .connected)
        }
    }

    func testLiveQRConnectsAndDeliversOnlyHostScreenFrames() async throws {
        try await withPeers { host, viewer, stunURL in
            host.startHost()
            XCTAssertEqual(host.phase, .hostInvitation)
            let invitation = try scan(host.outboundCode, kind: .guestInvitation)
            await viewer.receive(invitation, source: .directCamera, stunURL: stunURL)
            XCTAssertEqual(viewer.phase, .viewerOffer, viewer.errorMessage ?? "")
            XCTAssertFalse(viewer.requiresComparison)

            let offer = try scan(viewer.outboundCode, kind: .guestOffer)
            await host.receive(offer, source: .directCamera, stunURL: stunURL)
            XCTAssertEqual(host.phase, .hostAnswer, host.errorMessage ?? "")
            XCTAssertFalse(host.requiresComparison)
            XCTAssertFalse(host.isSelectingScreen)
            XCTAssertFalse(host.isSharing)

            let answer = try scan(host.outboundCode, kind: .guestAnswer)
            await viewer.receive(answer, source: .directCamera, stunURL: stunURL)
            try await waitForConnection(host: host, viewer: viewer)
            try await host.transport.sendDisplayName("Shared Mac")
            try await viewer.transport.sendDisplayName("Local Duo")
            try await waitFor("Names update independently in both directions on the same QR connection") {
                viewer.peerDisplayName == "Shared Mac" && host.peerDisplayName == "Local Duo"
            }
            assertExchangeCleared(host)
            assertExchangeCleared(viewer)
            // A display that has disappeared must not redirect the share to the main display.
            await host.startSharing(displayID: kCGNullDirectDisplay)
            XCTAssertEqual(host.phase, .connected)
            XCTAssertFalse(host.isSharing)
            XCTAssertFalse(host.isSelectingScreen)
            XCTAssertNotNil(host.errorMessage)
            XCTAssertNil(viewer.receivedImage)
            await host.setRemoteControlAllowed(true)
            XCTAssertFalse(host.permitsRemoteControl)
            XCTAssertFalse(viewer.canSendRemoteControl)
            let packets = try await GuestVideoTestSource.packets(width: 640, height: 360, count: 2)
            let keyframe = packets[0]
            let interFrame = packets[1]
            XCTAssertTrue(GuestVideoPacket.isKeyFrame(keyframe))
            XCTAssertFalse(GuestVideoPacket.isKeyFrame(interFrame))
            await assertRejected("Viewer cannot announce a host capture") {
                try await viewer.transport.setGuestScreenAvailable(true)
            }
            await assertRejected("Viewer screen frame") { _ = try await viewer.transport.sendGuestVideoPacket(keyframe) }
            await assertRejected("Viewer message") { try await viewer.transport.send("guest message") }
            await assertRejected("Host message") { try await host.transport.send("host message") }
            let hostTerminal = try XCTUnwrap(host.terminalSession)
            let viewerTerminal = try XCTUnwrap(viewer.terminalSession)
            try await waitFor("Guest terminal channel is ready") { viewerTerminal.terminalChannelReady && hostTerminal.terminalChannelReady }
            // A viewer cannot grant itself shell access by sending a host-only frame.
            try await viewer.transport.sendTerminal(.permission(true))
            try await viewer.transport.sendTerminal(.requestTabs)
            try await waitFor("Mac rejects the unauthorized guest catalog request") { viewerTerminal.remoteTerminalTabsAvailable }
            XCTAssertFalse(hostTerminal.guestTerminalAllowed)
            XCTAssertFalse(viewerTerminal.remoteTerminalAllowed)
            XCTAssertTrue(viewerTerminal.remoteTerminalTabs.isEmpty)
            XCTAssertFalse(hostTerminal.allowRemoteTerminal)

            XCTAssertFalse(viewer.remoteScreenAvailable)
            host.captureDidStart(nil)
            try await waitFor("Viewer learns screen availability before the first frame") {
                viewer.remoteScreenAvailable
            }
            XCTAssertNil(viewer.receivedImage)
            let keyframeDelivery = try await host.transport.sendGuestVideoPacket(keyframe)
            XCTAssertEqual(keyframeDelivery, .delivered)
            try await waitFor("Viewer decodes the host's H.264 keyframe") { viewer.receivedImage?.width == 640 }
            XCTAssertEqual(viewer.receivedImage?.height, 360)
            XCTAssertNil(host.receivedImage)

            let initialImage = try XCTUnwrap(viewer.receivedImage)
            let interFrameDelivery = try await host.transport.sendGuestVideoPacket(interFrame)
            XCTAssertEqual(interFrameDelivery, .delivered)
            try await waitFor("Viewer decodes a changed inter frame") {
                guard let image = viewer.receivedImage else { return false }
                return image.dataProvider?.data as Data? != initialImage.dataProvider?.data as Data?
            }

            try await host.transport.resetGuestVideo()
            try await waitFor("A video reset blanks the viewer while connected") { viewer.receivedImage == nil }
            XCTAssertEqual(viewer.phase, .connected)
            let unsyncedDelivery = try await host.transport.sendGuestVideoPacket(interFrame)
            XCTAssertEqual(unsyncedDelivery, .waitingForKeyframe)

            let newPackets = try await GuestVideoTestSource.packets(width: 320, height: 192)
            let newKeyframe = try XCTUnwrap(newPackets.first)
            let initialStream = try XCTUnwrap(GuestVideoPacket.parse(keyframe)).streamID
            let resumedStream = try XCTUnwrap(GuestVideoPacket.parse(newKeyframe))
            XCTAssertTrue(resumedStream.isKeyFrame)
            XCTAssertNotEqual(resumedStream.streamID, initialStream)
            let resumedDelivery = try await host.transport.sendGuestVideoPacket(newKeyframe)
            XCTAssertEqual(resumedDelivery, .delivered)
            try await waitFor("A different-size keyframe restarts video") { viewer.receivedImage?.width == 320 }
            XCTAssertEqual(viewer.receivedImage?.height, 192)

            // Hold an old delivery callback as if a frame were dispatched before disconnect.
            let lateFrame = try XCTUnwrap(viewer.transport.onGuestVideoPacket)
            let lateReset = try XCTUnwrap(viewer.transport.onGuestVideoReset)
            host.stopScreenSharing()
            try await waitFor("Stopping capture revokes viewing and clears its last image") {
                !viewer.remoteScreenAvailable && viewer.receivedImage == nil
            }
            lateFrame(newKeyframe)
            try await Task.sleep(for: .milliseconds(250))
            XCTAssertNil(viewer.receivedImage)
            XCTAssertEqual(viewer.phase, .connected)
            host.stop()
            try await waitFor("Host disconnect ends the viewer") { viewer.phase == .ended }
            assertEnded(host)
            assertEnded(viewer)
            lateReset()
            lateFrame(keyframe)
            try await Task.sleep(for: .milliseconds(250))
            XCTAssertNil(viewer.receivedImage)
            await assertRejected("Screen frame after disconnect") {
                _ = try await host.transport.sendGuestVideoPacket(keyframe)
            }
        }
    }

    func testGuestTerminalNeedsNewMacConsentForEachConnection() async throws {
        try await withPeers { host, viewer, stun in
            for session in 1...2 {
                host.startHost()
                await viewer.receive(host.outboundCode, source: .directCamera, stunURL: stun)
                await host.receive(viewer.outboundCode, source: .directCamera, stunURL: stun)
                await viewer.receive(host.outboundCode, source: .directCamera, stunURL: stun)
                try await waitForConnection(host: host, viewer: viewer)
                let mac = try XCTUnwrap(host.terminalSession)
                let phone = try XCTUnwrap(viewer.terminalSession)
                try await waitFor("Guest terminal channel opens") { mac.terminalChannelReady && phone.terminalChannelReady }
                XCTAssertFalse(mac.guestTerminalAllowed)
                XCTAssertFalse(phone.remoteTerminalAllowed)
                XCTAssertFalse(viewer.remoteScreenAvailable)
                if session == 1 {
                    XCTAssertFalse(mac.guestTerminalInputConsent)
                    mac.setGuestTerminalAllowed(true, acceptsInput: true)
                    try await waitFor("Viewer receives this session's terminal grant") { phone.remoteTerminalAllowed }
                    XCTAssertFalse(viewer.remoteScreenAvailable)
                    phone.openTerminal(columns: 80, rows: 24)
                    try await waitFor("Guest shell starts after approval") { phone.terminalState == .active && mac.remoteTerminalAttached }
                    XCTAssertEqual(phone.remoteTerminalAppearance, TerminalProfileStore.shared.profile)
                    XCTAssertFalse(host.isSharing)
                    XCTAssertFalse(host.permitsRemoteControl)
                    host.captureDidStart(nil)
                    try await waitFor("Sharing can start in parallel with an active shell") { viewer.remoteScreenAvailable }
                    host.stopScreenSharing()
                    try await waitFor("Stopping screen sharing preserves the terminal grant") { !viewer.remoteScreenAvailable }
                    XCTAssertTrue(phone.remoteTerminalAllowed)
                    XCTAssertEqual(phone.terminalState, .active)
                    phone.sendTerminalInput(Data("printf 'JIKA-%s-%s\\n' GUEST TERMINAL\n".utf8))
                    let limit = ContinuousClock.now + .seconds(8)
                    var snapshot = ""
                    while !snapshot.contains("JIKA-GUEST-TERMINAL") && ContinuousClock.now < limit {
                        snapshot = String(decoding: try await phone.terminalDisplay.snapshot(), as: UTF8.self)
                        try await Task.sleep(for: .milliseconds(40))
                    }
                    XCTAssertTrue(snapshot.contains("JIKA-GUEST-TERMINAL"))
                    let guestTab = try XCTUnwrap(phone.selectedRemoteTerminalTabID)
                    mac.setGuestTerminalInputAllowed(false)
                    try await waitFor("Read-only guests cannot close shells") { !phone.remoteTerminalInputAllowed }
                    XCTAssertFalse(phone.canCloseRemoteTerminalTab(guestTab))
                    let receive = phone.transport.onEvent
                    var rejected = false
                    phone.transport.onEvent = { event in
                        receive?(event)
                        if case .terminal(.tabDetails) = event { XCTFail("Guest received shell metadata") }
                        if case let .terminal(.tabCloseRejected(id)) = event, id == guestTab { rejected = true }
                    }
                    try await phone.transport.sendTerminal(.requestPermission(wantsTabDetails: true))
                    try await phone.transport.sendTerminal(.requestTabs)
                    try await phone.transport.sendTerminal(.closeTab(tabID: guestTab))
                    try await waitFor("Host rejects a read-only guest's close request") { rejected }
                    XCTAssertEqual(phone.remoteTerminalTabs.map(\.id), [guestTab])
                    mac.setGuestTerminalInputAllowed(true)
                    try await waitFor("Guest may manage tabs again") { phone.canCloseRemoteTerminalTab(guestTab) }
                    phone.closeRemoteTerminalTab(guestTab)
                    try await waitFor("Closing the last guest shell keeps the connection available") {
                        phone.remoteTerminalTabs.isEmpty && phone.canCreateRemoteTerminalTab
                    }
                    XCTAssertEqual(viewer.phase, .connected)
                    phone.createRemoteTerminalTab()
                    try await waitFor("Guest creates a fresh shell in the same connection") { phone.terminalState == .active }
                    phone.transport.onEvent = receive
                    XCTAssertNotEqual(phone.selectedRemoteTerminalTabID, guestTab)
                    host.captureDidStart(nil)
                    try await waitFor("Sharing starts again on the same connection") { viewer.remoteScreenAvailable }
                    mac.setGuestTerminalAllowed(false, acceptsInput: false)
                    XCTAssertFalse(mac.guestTerminalInputConsent)
                    try await waitFor("Guest grant is revoked") {
                        !phone.remoteTerminalAllowed && phone.terminalState != .active && !mac.remoteTerminalAttached
                    }
                    XCTAssertNil(phone.remoteTerminalAppearance)
                    XCTAssertTrue(viewer.remoteScreenAvailable)
                    XCTAssertEqual(host.phase, .connected)
                    XCTAssertEqual(viewer.phase, .connected)
                    mac.setGuestTerminalAllowed(true, acceptsInput: false)
                    try await waitFor("Viewer receives the fresh grant") { phone.remoteTerminalAllowed }
                }
                viewer.stop()
                try await waitFor("Guest disconnect clears permission") { host.phase == .ended }
                XCTAssertFalse(mac.guestTerminalAllowed)
                XCTAssertFalse(phone.remoteTerminalAllowed)
                XCTAssertFalse(viewer.remoteScreenAvailable)
                XCTAssertNil(host.terminalSession)
                XCTAssertNil(viewer.terminalSession)
            }
        }
    }

    func testTransferredCodesRequireBothApprovalsBeforeConnection() async throws {
        try await withPeers { host, viewer, stunURL in
            host.startHost()
            await viewer.receive(host.outboundCode, source: .transferred, stunURL: stunURL)
            XCTAssertEqual(viewer.phase, .viewerOffer, viewer.errorMessage ?? "")
            XCTAssertTrue(viewer.requiresComparison)
            await host.receive(viewer.outboundCode, source: .transferred, stunURL: stunURL)
            XCTAssertEqual(host.phase, .hostApproval, host.errorMessage ?? "")
            XCTAssertTrue(host.requiresComparison)
            XCTAssertTrue(host.outboundCode.isEmpty)
            let code = try XCTUnwrap(host.comparisonCode)
            XCTAssertEqual(code, viewer.comparisonCode)
            XCTAssertFalse(host.isSelectingScreen)
            XCTAssertFalse(host.isSharing)

            await host.approve(stunURL: stunURL)
            XCTAssertEqual(host.phase, .hostAnswer, host.errorMessage ?? "")
            await viewer.receive(host.outboundCode, source: .transferred, stunURL: stunURL)
            XCTAssertEqual(viewer.phase, .viewerApproval, viewer.errorMessage ?? "")
            XCTAssertEqual(host.phase, .hostAnswer)
            XCTAssertTrue(viewer.requiresComparison)
            XCTAssertEqual(viewer.comparisonCode, code)
            XCTAssertNil(viewer.receivedImage)
            let packets = try await GuestVideoTestSource.packets(width: 320, height: 192)
            let keyframe = try XCTUnwrap(packets.first)
            await assertRejected("Host screen frame before viewer approval") {
                _ = try await host.transport.sendGuestVideoPacket(keyframe)
            }

            await viewer.approve(stunURL: stunURL)
            try await waitForConnection(host: host, viewer: viewer)
            assertExchangeCleared(host)
            assertExchangeCleared(viewer)
            host.captureDidStart(nil)
            try await waitFor("Mac starts sharing after both approvals") { viewer.remoteScreenAvailable }
            let delivery = try await host.transport.sendGuestVideoPacket(keyframe)
            XCTAssertEqual(delivery, .delivered)
            try await waitFor("Viewer receives the approved host's picture") { viewer.receivedImage != nil }

            viewer.stop()
            try await waitFor("Viewer disconnect ends the host") { host.phase == .ended }
            assertEnded(host)
            assertEnded(viewer)
        }
    }

    func testManualGuestEntryPointsConnectUsingOnlyLocalCandidates() async throws {
        func externalSTUN() throws -> String? {
            XCTFail("The manual route requested external STUN configuration")
            throw APNSGatewayError.invalidURL
        }
        let suite = "JIKA.ManualGuestRoute." + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        ConnectionRoute.apns.setEnabled(false, in: preferences)
        let hosts = MacGuestReception(preferences: preferences), viewers = OutgoingGuests(preferences: preferences)
        let host = try hosts.open(.manual, stunURL: externalSTUN)
        let client = try viewers.open(.manual, stunURL: externalSTUN)
        XCTAssertNil(host.stunURL)
        XCTAssertNil(client.stunURL)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 192, height: 80),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { hosts.remove(host); client.model.stop(); window.close() }
        let registered = SessionModel(role: .mac, identityProvider: { throw CocoaError(.featureUnsupported) },
                                      cloudPreferences: preferences)
        let badge = NSHostingView(rootView: MacConnectedDeviceBadge(
            model: registered, guests: hosts, openPermissions: {}
        ))
        let badgeWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 240, height: 44),
                                   styleMask: .borderless, backing: .buffered, defer: false)
        badgeWindow.isReleasedWhenClosed = false
        badgeWindow.contentView = badge
        defer { badgeWindow.close() }
        XCTAssertLessThan(badge.fittingSize.width, 1)
        let container = try XCTUnwrap(window.contentView)
        for (index, peer) in [host.model, client.model].enumerated() {
            peer.transport.webView.frame = NSRect(x: index * 96, y: 0, width: 96, height: 80)
            container.addSubview(peer.transport.webView)
        }
        await client.model.startManualOffer(stunURL: client.stunURL)
        guard client.model.phase == .viewerOffer else { return XCTFail(client.model.errorMessage ?? "No manual Offer") }
        await host.model.receiveManualOffer(client.model.outboundCode, stunURL: host.stunURL)
        guard host.model.phase == .hostApproval else { return XCTFail(host.model.errorMessage ?? "No manual Answer") }
        client.model.receiveManualAnswer(host.model.outboundCode)
        XCTAssertEqual(client.model.phase, .viewerApproval)
        XCTAssertEqual(client.model.comparisonCode, try XCTUnwrap(host.model.comparisonCode))
        await host.model.approve(stunURL: host.stunURL)
        await client.model.approve(stunURL: client.stunURL)
        try await waitForConnection(host: host.model, viewer: client.model)
        try await waitFor("A connected incoming guest appears in the unified title bar") { badge.fittingSize.width > 30 }
        ConnectionRoute.guest.setEnabled(false, in: preferences)
        XCTAssertEqual(host.model.phase, .ended)
        XCTAssertEqual(client.model.phase, .ended)
        XCTAssertNil(host.model.terminalSession)
        XCTAssertNil(client.model.terminalSession)
        try await waitFor("Disconnecting the last guest removes the title bar badge") { badge.fittingSize.width < 1 }
    }

    func testManualOfferFromUnregisteredViewerNeedsBothApprovalsAndFreshShellConsent() async throws {
        let registry = UserDefaults.standard.dictionary(forKey: "pairedPublicKeys.v2") as NSDictionary?
        for hostFirst in [false, true] {
            try await withPeers { host, viewer, stun in
                await viewer.startManualOffer(stunURL: stun)
                XCTAssertEqual(viewer.phase, .viewerOffer, viewer.errorMessage ?? "")
                let deadline = try XCTUnwrap(viewer.exchangeDeadline)
                XCTAssertFalse(viewer.outboundCode.isEmpty)
                await host.receiveManualOffer(viewer.outboundCode, stunURL: stun)
                XCTAssertEqual(host.phase, .hostApproval, host.errorMessage ?? "")
                XCTAssertEqual(host.exchangeDeadline, deadline)
                let answer = host.outboundCode
                XCTAssertFalse(answer.isEmpty)
                let sizes = XCTAttachment(string: "Offer \(viewer.outboundCode.utf8.count), Answer \(answer.utf8.count)")
                sizes.name = "Manual guest code lengths"
                sizes.lifetime = .keepAlways
                add(sizes)
                viewer.receiveManualAnswer(answer)
                XCTAssertEqual(viewer.phase, .viewerApproval, viewer.errorMessage ?? "")
                XCTAssertTrue(viewer.requiresComparison)
                XCTAssertTrue(host.requiresComparison)
                XCTAssertEqual(viewer.comparisonCode, try XCTUnwrap(host.comparisonCode))

                var routeConnected = false
                let receive = host.transport.onEvent
                host.transport.onEvent = { event in
                    receive?(event)
                    if case .connected = event { routeConnected = true }
                }
                let first = hostFirst ? host : viewer
                let second = hostFirst ? viewer : host
                await first.approve(stunURL: stun)
                if !hostFirst {
                    try await waitFor("WebRTC connects while Mac is still comparing the guest code") { routeConnected }
                    XCTAssertEqual(host.phase, .hostApproval)
                    XCTAssertEqual(viewer.phase, .connecting)
                }
                XCTAssertNil(host.connectedAt)
                XCTAssertNil(viewer.connectedAt)
                XCTAssertNil(host.peerDisplayName)
                XCTAssertNil(viewer.peerDisplayName)
                XCTAssertNil(host.terminalSession)
                XCTAssertNil(viewer.terminalSession)
                XCTAssertFalse(host.isSharing)
                XCTAssertFalse(host.permitsRemoteControl)
                XCTAssertNil(viewer.receivedImage)
                await second.approve(stunURL: stun)
                try await waitForConnection(host: host, viewer: viewer)
                try await viewer.transport.requestVideoQuality(.init(quality: .low, minimumFPS: 15))
                try await waitFor("An approved manual guest can request a lower video rate") {
                    host.videoPreference == ScreenVideoPreference(quality: .low, minimumFPS: 15)
                }
                assertExchangeCleared(host)
                assertExchangeCleared(viewer)
                let mac = try XCTUnwrap(host.terminalSession)
                let phone = try XCTUnwrap(viewer.terminalSession)
                XCTAssertTrue(mac.registeredPeerFingerprints.isEmpty)
                XCTAssertTrue(phone.registeredPeerFingerprints.isEmpty)
                try await waitFor("Manual guest terminal channel is ready") {
                    phone.terminalChannelReady && mac.terminalChannelReady
                }
                XCTAssertFalse(mac.guestTerminalAllowed)
                XCTAssertFalse(phone.remoteTerminalAllowed)
                XCTAssertFalse(viewer.remoteScreenAvailable)
                try await viewer.transport.sendTerminal(.requestTabs)
                try await waitFor("Mac denies guest shell access before approval") { phone.remoteTerminalTabsAvailable }
                XCTAssertTrue(phone.remoteTerminalTabs.isEmpty)
                XCTAssertFalse(mac.remoteTerminalAttached)
                XCTAssertFalse(mac.guestTerminalInputConsent)
                XCTAssertFalse(host.guestControlRequested)
                mac.setGuestTerminalAllowed(true, acceptsInput: false)
                try await waitFor("Mac grants access to this manual guest") { phone.remoteTerminalAllowed }
                phone.openTerminal(columns: 80, rows: 24)
                try await waitFor("Manual guest opens its temporary shell") {
                    phone.terminalState == .active && mac.remoteTerminalAttached
                }
                mac.setGuestTerminalAllowed(false, acceptsInput: false)
                try await waitFor("Mac revokes access without disconnecting") {
                    !phone.remoteTerminalAllowed && !mac.remoteTerminalAttached
                }
                host.captureDidStart(nil)
                try await waitFor("Manual guest receives only the screen grant") { viewer.remoteScreenAvailable }
                XCTAssertFalse(phone.remoteTerminalAllowed)
                host.stopScreenSharing()
                try await waitFor("Manual guest observes the screen grant revoked") { !viewer.remoteScreenAvailable }
                XCTAssertEqual(viewer.phase, .connected)
                viewer.stop()
                try await waitFor("The manual guest disconnects") { host.phase == .ended }
                XCTAssertNil(viewer.terminalSession)
                XCTAssertNil(host.terminalSession)
                XCTAssertEqual(UserDefaults.standard.dictionary(forKey: "pairedPublicKeys.v2") as NSDictionary?,
                               registry)
            }
        }
    }

    func testManualHostRemainsAvailableWhileUnreachableOfferWaitsForApproval() async throws {
        try await withPeers { host, viewer, stun in
            let transport = viewer.transport
            let original = try await transport.createGuestOffer(stunURL: stun)
            // Only the viewer can reach the host. The advertised viewer address is unusable.
            var candidates = 0
            let unreachable = original.components(separatedBy: "\r\n").compactMap { line -> String? in
                guard line.hasPrefix("a=candidate:") else { return line }
                candidates += 1
                return candidates == 1 ? "a=candidate:1 1 UDP 2122260223 192.0.2.53 40002 typ host" : nil
            }.joined(separator: "\r\n")
            XCTAssertGreaterThan(candidates, 0)
            let identity = try GuestIdentity.ManualViewer()
            let offer = try identity.makeOffer(sdp: unreachable)
            // Observe the real WK peer without adding a test hook to Transport.
            _ = try await host.transport.webView.evaluateJavaScript("""
                const originalSetRemote = RTCPeerConnection.prototype.setRemoteDescription;
                RTCPeerConnection.prototype.setRemoteDescription = function(description) {
                    window.observedGuestPeer = this;
                    return originalSetRemote.call(this, description);
                };
                true
                """)
            await host.receiveManualOffer(offer, stunURL: stun)
            XCTAssertEqual(host.phase, .hostApproval, host.errorMessage ?? "")
            let initialSDP = try await host.transport.webView.evaluateJavaScript("observedGuestPeer.remoteDescription.sdp") as? String
            XCTAssertFalse(try XCTUnwrap(initialSDP).contains("a=candidate:"))
            let answer = try identity.readAnswer(host.outboundCode)
            XCTAssertEqual(try XCTUnwrap(identity.comparisonCode), try XCTUnwrap(host.comparisonCode))

            // Exceed the observed WebKit ICE checking budget for an unreachable candidate.
            try await Task.sleep(for: .seconds(20))
            XCTAssertEqual(host.phase, .hostApproval, host.errorMessage ?? "")
            XCTAssertNil(host.terminalSession)
            var confirmed = false
            transport.onGuestManualPeerConfirmed = { confirmed = true }
            var screenAvailable = false
            transport.onGuestScreenAvailable = { screenAvailable = $0 }
            await host.approve(stunURL: stun)
            try await transport.acceptAnswer(sdp: answer)
            try await waitFor("Approved host confirms the recovered guest path") { confirmed }
            XCTAssertNil(host.terminalSession)
            try await transport.confirmManualGuestPeer()
            try await waitFor("Both approvals activate guest services") { host.phase == .connected }
            let terminal = try XCTUnwrap(host.terminalSession)
            try await waitFor("The established guest terminal channel is usable") { terminal.terminalChannelReady }
            XCTAssertFalse(terminal.guestTerminalAllowed)
            host.captureDidStart(nil)
            try await waitFor("The established guest receives the screen sharing announcement") { screenAvailable }
        }
    }

    func testCancelDropsPendingOfferAndRejectsItOnTheNextInvitation() async throws {
        try await withPeers { host, viewer, stunURL in
            host.startHost()
            let originalInvitation = try GuestIdentity.readInvitation(host.outboundCode)
            await viewer.receive(host.outboundCode, source: .transferred, stunURL: stunURL)
            let originalOffer = viewer.outboundCode
            await host.receive(originalOffer, source: .transferred, stunURL: stunURL)
            XCTAssertEqual(host.phase, .hostApproval, host.errorMessage ?? "")

            host.stop()
            viewer.stop()
            await host.approve(stunURL: stunURL)
            await viewer.approve(stunURL: stunURL)
            assertEnded(host)
            assertEnded(viewer)

            host.startHost()
            XCTAssertEqual(host.phase, .hostInvitation)
            let refreshedInvitation = try GuestIdentity.readInvitation(host.outboundCode)
            XCTAssertNotEqual(originalInvitation.id, refreshedInvitation.id)
            await host.receive(originalOffer, source: .transferred, stunURL: stunURL)
            XCTAssertEqual(host.phase, .hostInvitation)
            XCTAssertNotNil(host.errorMessage)
            XCTAssertNil(host.comparisonCode)
            XCTAssertFalse(host.isSelectingScreen)
            XCTAssertFalse(host.isSharing)
        }
    }

    private func startSyntheticDisplay(on host: GuestConnectionModel, allowControl: Bool = false) async throws -> GuestDisplaySleepTests.Recording {
        var environment = GuestScreenCapture.Environment()
        let bounds = CGRect(x: 0, y: 0, width: 320, height: 192)
        environment.center = NotificationCenter()
        environment.sessionActive = { true }
        environment.hasAccess = { true }
        environment.displayState = { _ in .awake(bounds) }
        environment.inputBounds = { _ in bounds }
        var recording: GuestDisplaySleepTests.Recording?
        environment.makeRecorder = { _, _, _, onStop in
            let created = GuestDisplaySleepTests.Recording(onStop: onStop)
            recording = created
            return created
        }
        let input = allowControl ? GuestScreenInput(environment: .init(isTrusted: { true }, permitsInteraction: { true },
            bounds: { _ in bounds }, focusedApplication: { _ in nil }, post: { _ in true })) : nil
        if allowControl { environment.hasAccessibilityAccess = { true } }
        await host.startSharing(displayID: 91, environment: environment, input: input)
        try await waitFor("Synthetic display is ready") { recording != nil }
        return try XCTUnwrap(recording)
    }

    private func withPeers(hostPreferences: UserDefaults = .standard, viewerPreferences: UserDefaults = .standard,
                           hostMicrophone: ScreenMicrophoneSession? = nil, viewerMicrophone: ScreenMicrophoneSession? = nil,
                           _ test: (GuestConnectionModel, GuestConnectionModel, String) async throws -> Void) async throws {
        let stun = try LoopbackSTUN()
        let host = GuestConnectionModel(qualityPreferences: hostPreferences, microphone: hostMicrophone)
        let viewer = GuestConnectionModel(qualityPreferences: viewerPreferences, microphone: viewerMicrophone)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 192, height: 80),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer {
            host.stop()
            viewer.stop()
            window.close()
            stun.stop()
        }
        let container = try XCTUnwrap(window.contentView)
        for (index, peer) in [host, viewer].enumerated() {
            peer.transport.webView.frame = NSRect(x: index * 96, y: 0, width: 96, height: 80)
            container.addSubview(peer.transport.webView)
        }
        try await test(host, viewer, stun.url)
    }

    private func scan(_ token: String, kind: SignalQR.Kind) throws -> String {
        let frames = try SignalQR.frames(for: token, kind: kind)
        var assembler = SignalQR.Assembler(kind: kind)
        var received: String?
        for frame in frames.reversed() {
            received = try assembler.add(frame) ?? received
        }
        return try XCTUnwrap(received)
    }

    private func waitForConnection(host: GuestConnectionModel, viewer: GuestConnectionModel) async throws {
        try await waitFor("Host and viewer connect") {
            if host.phase == .ended || viewer.phase == .ended { return true }
            return host.phase == .connected && viewer.phase == .connected
        }
        XCTAssertEqual(host.phase, .connected, host.errorMessage ?? "")
        XCTAssertEqual(viewer.phase, .connected, viewer.errorMessage ?? "")
        let expectedName = DeviceDisplayName.current
        try await waitFor("Both approved guests receive the current device name") {
            host.peerDisplayName == expectedName && viewer.peerDisplayName == expectedName
        }
        let hostKeys = try XCTUnwrap(host.localPublicKeys)
        let viewerKeys = try XCTUnwrap(viewer.localPublicKeys)
        XCTAssertNotEqual(hostKeys.fingerprint, viewerKeys.fingerprint)
        XCTAssertEqual(host.peerPublicKeys, viewerKeys)
        XCTAssertEqual(viewer.peerPublicKeys, hostKeys)
        XCTAssertNotNil(host.connectedAt)
        XCTAssertNotNil(viewer.connectedAt)
        XCTAssertFalse(host.isSelectingScreen)
        XCTAssertFalse(host.isSharing)
        XCTAssertNil(viewer.receivedImage)
    }

    private func waitFor(_ description: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(12)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail(description)
                throw TestTimeout()
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private struct TestTimeout: Error {}

    private func assertExchangeCleared(_ peer: GuestConnectionModel, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(peer.outboundCode.isEmpty, file: file, line: line)
        XCTAssertNil(peer.comparisonCode, file: file, line: line)
        XCTAssertFalse(peer.requiresComparison, file: file, line: line)
    }

    private func assertEnded(_ peer: GuestConnectionModel, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(peer.phase, .ended, file: file, line: line)
        XCTAssertNil(peer.peerDisplayName, file: file, line: line)
        XCTAssertNil(peer.connectedAt, file: file, line: line)
        XCTAssertNil(peer.localPublicKeys, file: file, line: line)
        XCTAssertNil(peer.peerPublicKeys, file: file, line: line)
        assertExchangeCleared(peer, file: file, line: line)
        XCTAssertNil(peer.receivedImage, file: file, line: line)
        XCTAssertFalse(peer.isSharing, file: file, line: line)
        XCTAssertFalse(peer.isSelectingScreen, file: file, line: line)
        XCTAssertNil(peer.transport.onGuestVideoPacket, file: file, line: line)
        XCTAssertNil(peer.transport.onGuestVideoReset, file: file, line: line)
        XCTAssertNil(peer.transport.onGuestVideoKeyframeRequested, file: file, line: line)
    }

    private func assertRejected(_ description: String, file: StaticString = #filePath, line: UInt = #line,
                                _ action: () async throws -> Void) async {
        do {
            try await action()
            XCTFail("\(description) succeeded", file: file, line: line)
        } catch {
            // The call must fail even while the guest picture channel is connected.
        }
    }
}
