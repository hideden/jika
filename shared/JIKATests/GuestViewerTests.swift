#if os(iOS)
import CoreMedia
import Combine
import CryptoKit
import SwiftUI
import UIKit
import XCTest
@testable import JIKA

@MainActor
final class GuestViewerTests: XCTestCase {
    func testGuestRouteToggleClosesViewerWithoutEndingRegisteredScreen() async throws {
        let suite = "JIKA.PhoneGuestRoute." + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let guests = OutgoingGuests(preferences: prefs)
        let qr = try guests.open(.qr) { nil }
        let manual = try guests.open(.manual) { nil }
        let session = SessionModel(role: .phone, identityProvider: { throw CocoaError(.featureUnsupported) }, cloudPreferences: prefs)
        var registeredEnded = false
        let screen = GuestConnectionModel(registeredSession: session, id: UUID(), isHost: false,
                                          preference: .init(), qualityPreferences: prefs) { registeredEnded = true }
        defer { screen.stop() }

        ConnectionRoute.apns.setEnabled(false, in: prefs)
        XCTAssertEqual(qr.phase, .ended)
        XCTAssertEqual(manual.phase, .idle)
        XCTAssertThrowsError(try guests.open(.code) { nil })
        ConnectionRoute.guest.setEnabled(false, in: prefs)
        XCTAssertEqual(manual.phase, .ended)
        XCTAssertThrowsError(try guests.open(.manual) { nil })
        XCTAssertEqual(screen.phase, .connected)
        XCTAssertFalse(registeredEnded)
        ConnectionRoute.guest.setEnabled(true, in: prefs)
        XCTAssertNotEqual(try guests.open(.manual) { nil }.id, manual.id)
        XCTAssertThrowsError(try guests.open(.qr) { nil })
    }

    func testSwipeModeUsesViewerIdiomAndHostCapability() {
        XCTAssertEqual(ScreenSwipeMode.defaultMode(for: .phone), .shortcut)
        XCTAssertEqual(ScreenSwipeMode.defaultMode(for: .pad), .direct)
        XCTAssertEqual(ScreenSwipeMode.shortcut.effective(supportsDirect: true), .shortcut)
        XCTAssertEqual(ScreenSwipeMode.direct.effective(supportsDirect: false), .shortcut)
        XCTAssertEqual(ScreenSwipeMode.direct.effective(supportsDirect: true), .direct)
    }

    func testLegacySwipePreferencesMigrateOnce() throws {
        let suite = "JIKA.SwipeMigration." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for threeFingerShortcuts in [false, true] {
            defaults.removePersistentDomain(forName: suite)
            defaults.set(threeFingerShortcuts, forKey: "screen.threeFingerSwipe.shortcuts")
            defaults.set(ScreenSwipeMode.direct.rawValue, forKey: "screen.fourFingerSwipe.mode")
            ScreenSwipeMode.migratePreferences(in: defaults)
            XCTAssertEqual(defaults.integer(forKey: ScreenSwipeFingerCount.preferenceKey), threeFingerShortcuts ? 3 : 4)
            XCTAssertEqual(defaults.string(forKey: ScreenSwipeMode.preferenceKey),
                           (threeFingerShortcuts ? ScreenSwipeMode.shortcut : .direct).rawValue)
            defaults.set(3, forKey: ScreenSwipeFingerCount.preferenceKey)
            defaults.set(ScreenSwipeMode.direct.rawValue, forKey: ScreenSwipeMode.preferenceKey)
            ScreenSwipeMode.migratePreferences(in: defaults)
            XCTAssertEqual(defaults.integer(forKey: ScreenSwipeFingerCount.preferenceKey), 3)
            XCTAssertEqual(defaults.string(forKey: ScreenSwipeMode.preferenceKey), ScreenSwipeMode.direct.rawValue)
        }
    }

    func testSwipeFingerSelectionPersistsAcrossSettingsAndPreservesSendMode() async throws {
        let suite = "JIKA.SwipePreferences." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(ScreenSwipeMode.direct.rawValue, forKey: ScreenSwipeMode.preferenceKey)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true }

        func show(_ view: some View) async throws -> UISegmentedControl {
            let host = UIHostingController(rootView: view.defaultAppStorage(defaults))
            window.rootViewController = host
            window.isHidden = false
            let deadline = ContinuousClock.now + .seconds(3)
            repeat {
                host.view.layoutIfNeeded()
                if let control = findView(UISegmentedControl.self, in: host.view) { return control }
                try await Task.sleep(for: .milliseconds(20))
            } while ContinuousClock.now < deadline
            return try XCTUnwrap(findView(UISegmentedControl.self, in: host.view))
        }
        let inViewer = try await show(ScreenViewerSettings(receivedSize: nil, directSwipeFingerCounts: [4]))
        XCTAssertEqual(inViewer.selectedSegmentIndex, 1)
        inViewer.selectedSegmentIndex = 0
        inViewer.sendActions(for: .valueChanged)
        XCTAssertEqual(defaults.integer(forKey: ScreenSwipeFingerCount.preferenceKey), 3)
        XCTAssertEqual(defaults.string(forKey: ScreenSwipeMode.preferenceKey), ScreenSwipeMode.direct.rawValue)

        let inSettings = try await show(Form { ScreenQualitySettings() })
        XCTAssertEqual(inSettings.selectedSegmentIndex, 0)
        inSettings.selectedSegmentIndex = 1
        inSettings.sendActions(for: .valueChanged)
        XCTAssertEqual(defaults.integer(forKey: ScreenSwipeFingerCount.preferenceKey), 4)
        XCTAssertEqual(defaults.string(forKey: ScreenSwipeMode.preferenceKey), ScreenSwipeMode.direct.rawValue)
    }

    func testSwipePreferencesUpdateTheConnectedViewer() async throws {
        let suite = "GuestViewerSwipes." + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let viewer = GuestConnectionModel(qualityPreferences: preferences)
        let host = Transport()
        let stun = try LoopbackSTUN()
        let window = try makeViewerWindow(viewer, host: host)
        defer {
            viewer.stop()
            window.isHidden = true
            Task { await host.close() }
            stun.stop()
        }
        var controlReady = false
        host.onGuestControlAvailable = { controlReady = $0 }
        try await connectGuestViewer(viewer, host: host, stun: stun)
        try await waitFor("Screen control channel is ready") { viewer.phase == .connected && controlReady }
        try await host.setGuestScreenAvailable(true)
        try await waitFor("The host has announced its screen") { viewer.remoteScreenAvailable }
        let packets = try await GuestVideoTestSource.packets(width: 160, height: 96, count: 2)
        _ = try await host.sendGuestVideoPacket(packets[0])
        let grant = UUID()
        try await host.setGuestControlGrant(grant, directTrackpad: true)
        try await waitFor("The screen is visible and controllable") { viewer.screenInputTarget != nil }

        let settings = UserDefaults.standard
        let countKey = ScreenSwipeFingerCount.preferenceKey, modeKey = ScreenSwipeMode.preferenceKey
        let previousCount = settings.object(forKey: countKey), previousMode = settings.object(forKey: modeKey)
        defer {
            settings.set(previousCount, forKey: countKey)
            settings.set(previousMode, forKey: modeKey)
        }
        settings.set(ScreenSwipeFingerCount.four.rawValue, forKey: countKey)
        settings.set(ScreenSwipeMode.shortcut.rawValue, forKey: modeKey)
        try await withScreenViewer(viewer, window: window) { controller in
            try await waitFor("The screen keyboard is ready") {
                self.findView(ScreenKeyboardResponder.self, in: controller.view)?.isFirstResponder == true
            }
            let surface = try XCTUnwrap(findView(GuestRemoteTouchSurface.TouchView.self, in: controller.view))
            let gesture = try XCTUnwrap(surface.gestureRecognizers?.compactMap { $0 as? ScreenMultiFingerGesture }.first)
            let keyboard = try XCTUnwrap(findView(ScreenKeyboardResponder.self, in: controller.view))
            let systemEditing = keyboard.editingInteractionConfiguration
            XCTAssertEqual(gesture.fingerCount, .four)
            XCTAssertFalse(gesture.directEnabled)
            for count in [ScreenSwipeFingerCount.three, .four] {
                settings.set(count.rawValue, forKey: countKey)
                for mode in [ScreenSwipeMode.shortcut, .direct] {
                    settings.set(mode.rawValue, forKey: modeKey)
                    try await waitFor("The viewer recognizes \(count.rawValue) fingers") { gesture.fingerCount == count }
                    try await waitFor("The selected fingers use \(mode.rawValue) with host support \(viewer.directSwipeFingerCounts)") {
                        gesture.directEnabled == (mode == .direct)
                    }
                    XCTAssertTrue(keyboard.isFirstResponder)
                    XCTAssertFalse(keyboard.wakeOnInput)
                    XCTAssertEqual(keyboard.editingInteractionConfiguration, count == .three ? .none : systemEditing)
                }
            }
            try await host.setGuestControlGrant(grant, directTrackpad: false)
            try await waitFor("Losing direct support switches to shortcuts for the selected finger count") {
                gesture.fingerCount == .four && !gesture.directEnabled
            }
            XCTAssertEqual(settings.string(forKey: modeKey), ScreenSwipeMode.direct.rawValue)
        }
    }

    func testMountedScreenReportsItsPixelViewportBeforeTheFirstFrameAndAfterResize() async throws {
        let viewer = GuestConnectionModel()
        let host = Transport()
        let stun = try LoopbackSTUN()
        let window = try makeViewerWindow(viewer, host: host)
        defer {
            viewer.stop()
            window.isHidden = true
            Task { await host.close() }
            stun.stop()
        }
        var hostControlAvailable = false
        host.onGuestControlAvailable = { hostControlAvailable = $0 }
        try await connectGuestViewer(viewer, host: host, stun: stun)
        try await waitFor("Both QR screen peers are connected") { viewer.phase == .connected && hostControlAvailable }
        try await host.setGuestScreenAvailable(true)
        try await waitFor("The host announces screen sharing") { viewer.remoteScreenAvailable }

        func page(width: CGFloat, height: CGFloat) -> some View {
            ScreenStreamView(model: viewer)
                .frame(width: width, height: height)
                .environment(\.displayScale, 3)
                .environment(\.scenePhase, .active)
        }
        let parent = try XCTUnwrap(window.rootViewController)
        let controller = UIHostingController(rootView: page(width: 180, height: 240))
        parent.addChild(controller)
        controller.view.frame = parent.view.bounds
        parent.view.addSubview(controller.view)
        controller.didMove(toParent: parent)
        defer {
            controller.willMove(toParent: nil)
            controller.view.removeFromSuperview()
            controller.removeFromParent()
        }

        try await waitFor("The host receives the iPhone viewport in pixels before sending an image") {
            host.requestedVideoViewport == ScreenVideoViewport(width: 540, height: 720)
        }
        XCTAssertNil(viewer.receivedImage)
        controller.rootView = page(width: 300, height: 160)
        try await waitFor("A wider but shorter layout updates the same connection") {
            host.requestedVideoViewport == ScreenVideoViewport(width: 900, height: 480)
        }
        XCTAssertNil(viewer.receivedImage)
    }

    func testIPhoneGuestCodeJoinRejectsRegistrationCodeAndWaitsForFingerprintApproval() async throws {
        let stun = try LoopbackSTUN()
        let guests = OutgoingGuests()
        let viewer = try guests.open(.code) { stun.url }.model
        let host = try GuestIdentity.Host()
        let hostTransport = Transport()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.isHidden = false
        defer {
            viewer.stop()
            window.isHidden = true
            Task { await hostTransport.close() }
            stun.stop()
        }
        let container = try XCTUnwrap(window.rootViewController?.view)
        for (index, transport) in [viewer.transport, hostTransport].enumerated() {
            transport.webView.frame = CGRect(x: index * 96, y: 0, width: 96, height: 80)
            container.addSubview(transport.webView)
        }

        let suite = UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let keys = Curve25519.Signing.PrivateKey().rawRepresentation + Curve25519.KeyAgreement.PrivateKey().rawRepresentation
        let owner = try PairingIdentity(keyMaterial: keys, defaults: prefs, now: Date.init)
        func issue(_ mode: KeyExchangeMode, guestCode: String? = nil) throws -> KeyExchangeInvite {
            try KeyExchangeBridge.makeInvite(identity: owner, token: String(repeating: "ab", count: 32), environment: "sandbox",
                                             gatewayURL: "https://gateway.example", mode: mode, guestCode: guestCode, method: .code)
        }
        let registration = try issue(.registration)
        await viewer.joinGuestKeyInvitation(registration.qr, source: .transferred, stunURL: stun.url, method: .code) { _ in
            XCTFail("A permanent registration code opened the guest exchange")
            throw APNSGatewayError.invalidQR
        }
        XCTAssertEqual(viewer.phase, .idle)
        XCTAssertEqual(viewer.errorMessage, L("pairing.code.paste.hint"))

        let guest = try issue(.guest, guestCode: host.invitation.token)
        let registrationForm = SessionModel(role: .phone, identityProvider: { owner }, cloudStore: TestCloudMailbox(),
                                            cloudPreferences: prefs, pushRouteStore: TestPushRoutes(),
                                            openRegistration: { _, _, _ in
            XCTFail("A guest code opened the device registration exchange")
            throw APNSGatewayError.invalidResponse
        })
        let registered = await registrationForm.joinMacRegistrationCode(guest.qr)
        XCTAssertFalse(registered)
        XCTAssertEqual(registrationForm.registrationError, L("guest.code.paste.hint"))

        let (replies, replyWriter) = AsyncStream<String>.makeStream()
        let (requests, requestWriter) = AsyncStream<String>.makeStream()
        let socket = RegistrationTestSocket(UUID(), inbound: replies, outbound: requestWriter)
        let responder = Task {
            defer { replyWriter.finish() }
            var messages = requests.makeAsyncIterator()
            guard let code = await messages.next() else { throw APNSGatewayError.invalidResponse }
            let offer = try host.readOffer(code)
            XCTAssertTrue(offer.requiresComparison)
            XCTAssertEqual(offer.comparisonCode, viewer.comparisonCode)
            let answer = try await hostTransport.createGuestAnswer(sdp: offer.sdp, stunURL: stun.url)
            replyWriter.yield(try host.makeAnswer(sdp: answer, requiresComparison: true))
            let acknowledgement = await messages.next()
            XCTAssertEqual(acknowledgement, "guest-answer-received-v1")
        }
        defer { requestWriter.finish(); responder.cancel() }
        await viewer.joinGuestKeyInvitation(guest.qr, source: .transferred, stunURL: stun.url, method: .code) { invite in
            XCTAssertEqual(invite.id, guest.id)
            return socket
        }
        guard viewer.phase == .viewerApproval else {
            XCTFail("Expected viewer approval, got \(viewer.phase), \(viewer.errorMessage ?? "no error")")
            return
        }
        try await responder.value
        XCTAssertNil(viewer.connectedAt)
        XCTAssertTrue(viewer.requiresComparison)
        await viewer.approve(stunURL: stun.url)
        try await waitFor("iPhone guest connects after fingerprint approval") { viewer.phase == .connected }
        XCTAssertTrue(owner.registeredPeerFingerprints.isEmpty)
        XCTAssertFalse(viewer.canSendRemoteControl)
    }

    func testSlowVideoBridgeLowersCadenceBeforeResolutionAndRestoresDetailFirst() async throws {
        let stun = try LoopbackSTUN()
        let host = Transport()
        let viewer = Transport()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.isHidden = false
        defer {
            window.isHidden = true
            Task { await host.close(); await viewer.close() }
            stun.stop()
        }
        let container = try XCTUnwrap(window.rootViewController?.view)
        for (index, peer) in [viewer, host].enumerated() {
            peer.webView.frame = CGRect(x: 96 * index, y: 0, width: 96, height: 80)
            container.addSubview(peer.webView)
        }
        var hostConnected = false
        var viewerConnected = false
        var screenAvailable = false
        host.onEvent = { if case .connected = $0 { hostConnected = true } }
        viewer.onEvent = { if case .connected = $0 { viewerConnected = true } }
        viewer.onGuestScreenAvailable = { screenAvailable = $0 }
        let offer = try await viewer.createGuestOffer(stunURL: stun.url, preference: .init(quality: .medium))
        let answer = try await host.createGuestAnswer(sdp: offer, stunURL: stun.url)
        try await viewer.acceptAnswer(sdp: answer)
        try await waitFor("Guest screen channel is connected on both ends") { hostConnected && viewerConnected }
        try await host.setGuestScreenAvailable(true)
        try await waitFor("Host's shared screen is available") { screenAvailable }

        var imageWidth: Int?
        let receiver = GuestVideoSession(transport: viewer, isHost: false, onImage: { image, _ in imageWidth = image?.width },
                                         onFailure: { XCTFail($0) })
        let sender = GuestVideoSession(transport: host, isHost: true, onImage: { _, _ in }, onFailure: { XCTFail($0) })
        defer { sender.stop(); receiver.stop() }
        sender.setPreference(.init(quality: .medium))
        let frames = try (0..<2).map { try GuestVideoTestSource.makeBuffer(width: 1024, height: 640, index: $0) }

        // Slow down the real bridge without reporting SCTP congestion: the encoder's
        // bounded output queue will fill only if the desktop is actually producing frames.
        _ = try await host.webView.evaluateJavaScript("""
            window.testVideoDelay = 230;
            const realSend = window.jika.sendGuestVideoPacket;
            window.jika.sendGuestVideoPacket = async (...args) => {
                if (window.testVideoDelay) await new Promise(resolve => setTimeout(resolve, window.testVideoDelay));
                return realSend.apply(window.jika, args);
            };
            true
            """)
        sender.encode(frames[0], at: CMClockGetTime(CMClockGetHostTimeClock()))
        try await waitFor("Still frame is delivered at full selected resolution") { imageWidth == 1024 }
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(sender.encodingProfile, GuestVideoProfile(quality: .medium, framesPerSecond: 60))

        var profiles = [sender.encodingProfile]
        let motion = Task {
            var index = 0
            while !Task.isCancelled {
                sender.encode(frames[index % 2], at: CMClockGetTime(CMClockGetHostTimeClock()))
                index += 1
                if profiles.last != sender.encodingProfile { profiles.append(sender.encodingProfile) }
                try await Task.sleep(for: .milliseconds(23))
            }
        }
        defer { motion.cancel() }
        let floor = GuestVideoProfile(quality: .medium, framesPerSecond: 10)
        try await waitFor("Maintain detail down to 10 fps") { sender.encodingProfile == floor }
        _ = try await host.webView.evaluateJavaScript("window.testVideoDelay = 0")
        try await Task.sleep(for: .seconds(2))
        XCTAssertEqual(sender.encodingProfile, floor)
        XCTAssertEqual(imageWidth, 1024)

        _ = try await host.webView.evaluateJavaScript("window.testVideoDelay = 230")
        try await waitFor("Reduce resolution only when the 10 fps queue is still backing up") {
            sender.encodingProfile == GuestVideoProfile(quality: .low, framesPerSecond: 10)
        }
        _ = try await host.webView.evaluateJavaScript("window.testVideoDelay = 0")
        try await waitFor("Receive the smaller keyframe over the same WebRTC channel") { imageWidth == 640 }
        let expected = [60.0, 30, 20, 15, 10].map { GuestVideoProfile(quality: .medium, framesPerSecond: $0) }
        XCTAssertEqual(profiles, expected + [GuestVideoProfile(quality: .low, framesPerSecond: 10)])
        try await waitFor("Restore resolution before increasing cadence", timeout: .seconds(20)) {
            sender.encodingProfile == floor && imageWidth == 1024
        }
    }

    func testControlQueueOverflowAndBackpressurePreserveGrant() async throws {
        let viewer = GuestConnectionModel()
        let hostTransport = Transport()
        let stun = try LoopbackSTUN()
        let window = try makeViewerWindow(viewer, host: hostTransport)
        defer {
            viewer.stop()
            Task { await hostTransport.close() }
            window.isHidden = true
            stun.stop()
        }
        let grant = UUID()
        var receivedInput: [GuestInputFrame] = []
        var hostControlAvailable = false
        hostTransport.onGuestControlAvailable = { hostControlAvailable = $0 }
        hostTransport.onGuestInput = { receivedGrant, frame in
            XCTAssertEqual(receivedGrant, grant)
            receivedInput.append(frame)
        }
        try await connectGuestViewer(viewer, host: hostTransport, stun: stun)
        try await waitFor("Control channel ready") { viewer.phase == .connected && hostControlAvailable }
        try await hostTransport.setGuestScreenAvailable(true)
        try await waitFor("Screen is available") { viewer.remoteScreenAvailable }
        try await hostTransport.setGuestControlGrant(grant)
        try await waitFor("Viewer receives control grant") { viewer.canSendRemoteControl }

        // Fill the native queue in one main-actor turn. The already-delivered
        // modifier must be cancelled before the next click on the same grant.
        let overflowClick = GuestInputFrame.click(x: 0.12, y: 0.34)
        var interruptedGrants: [UUID] = []
        hostTransport.onGuestInputInterrupted = {
            XCTAssertEqual(receivedInput, [.heldModifiers([.shift])])
            interruptedGrants.append($0)
        }
        viewer.accessoryInput.tap(.shift, count: 2)
        try await waitFor("Host holds Shift before congestion") { receivedInput == [.heldModifiers([.shift])] }
        for _ in 0..<70 { viewer.enqueueRemoteControl(.key(.a, modifiers: [])) }
        viewer.accessoryInput.tap(.option, count: 2)
        try await waitFor("Overflow cancels held inputs before accepting a fresh gesture") {
            interruptedGrants == [grant] && viewer.accessoryInput.state(of: .option) == .off
        }
        viewer.enqueueRemoteControl(overflowClick)
        try await waitFor("Host receives input after queue overflow without a new grant") { receivedInput.last == overflowClick }
        XCTAssertEqual(interruptedGrants, [grant])
        XCTAssertEqual(receivedInput, [.heldModifiers([.shift]), overflowClick])
        XCTAssertEqual(viewer.accessoryInput.state(of: .shift), .off)
        XCTAssertTrue(hostControlAvailable)
        XCTAssertTrue(viewer.canSendRemoteControl)
        receivedInput.removeAll()
        hostTransport.onGuestInputInterrupted = nil
        // A burst that fits the queue must keep all discrete keys in order, even
        // when the bridge temporarily asks the sender to slow down.
        let burst = (0..<56).map { GuestInputFrame.text(String($0)) }
        for frame in burst { viewer.enqueueRemoteControl(frame) }
        try await waitFor("Host receives all queued keys in order") { receivedInput.count == burst.count }
        XCTAssertEqual(receivedInput, burst)
    }

    func testScreenMenuPasteReleasesModifiersAndQueuesLongMultilineTextForTheOriginalTarget() async throws {
        let viewer = GuestConnectionModel()
        let host = Transport()
        let stun = try LoopbackSTUN()
        let window = try makeViewerWindow(viewer, host: host)
        defer {
            viewer.stop()
            Task { await host.close() }
            window.isHidden = true
            stun.stop()
        }
        var ready = false
        var received: [GuestInputFrame] = []
        host.onGuestControlAvailable = { ready = $0 }
        host.onGuestInput = { _, frame in received.append(frame) }
        try await connectGuestViewer(viewer, host: host, stun: stun)
        try await waitFor("Guest control channel ready") { viewer.phase == .connected && ready }
        try await host.setGuestScreenAvailable(true)
        try await waitFor("Guest screen announced") { viewer.remoteScreenAvailable }
        let pictures = try await GuestVideoTestSource.packets(width: 160, height: 96, count: 1)
        _ = try await host.sendGuestVideoPacket(pictures[0])
        try await waitFor("View-only screen has an image") { viewer.receivedImage != nil }
        XCTAssertNil(viewer.screenInputTarget)
        XCTAssertFalse(viewer.pasteScreenText("view only", target: UUID()))
        try await host.setGuestControlGrant(UUID())
        try await waitFor("Screen accepts explicit input") { viewer.screenInputTarget != nil }
        let target = try XCTUnwrap(viewer.screenInputTarget)
        viewer.accessoryInput.tap(.shift, count: 2)
        let text = String(repeating: "日\t本\r\n", count: 18) + "終"
        XCTAssertTrue(viewer.pasteScreenText(text, target: target))
        viewer.enqueueRemoteControl(.key(.escape, modifiers: []))
        try await waitFor("Following input drains after the full paste") { received.last == .key(.escape, modifiers: []) }
        let expected = [.heldModifiers([.shift]), .heldModifiers([])] + ScreenKeyboardResponder.frames(forCommittedText: text)
        XCTAssertEqual(received, expected + [.key(.escape, modifiers: [])])
        try await host.setGuestControlGrant(nil)
        try await waitFor("Grant revoked") { viewer.screenInputTarget == nil }
        try await host.setGuestControlGrant(UUID())
        try await waitFor("Replacement grant is live") { viewer.screenInputTarget != nil }
        XCTAssertFalse(viewer.pasteScreenText("stale clipboard", target: target))
    }

    func testScreenPasswordPanelSubmitsToOriginalControlTarget() async throws {
        let viewer = GuestConnectionModel()
        let host = Transport()
        let stun = try LoopbackSTUN()
        let window = try makeViewerWindow(viewer, host: host)
        defer {
            viewer.stop()
            Task { await host.close() }
            window.isHidden = true
            stun.stop()
        }
        let grant = UUID()
        var controlReady = false
        var received: [GuestInputFrame] = []
        host.onGuestControlAvailable = { controlReady = $0 }
        host.onGuestInput = { _, frame in received.append(frame) }
        try await connectGuestViewer(viewer, host: host, stun: stun)
        try await waitFor("Guest screen control channel is ready") { viewer.phase == .connected && controlReady }
        try await host.setGuestScreenAvailable(true)
        try await waitFor("Guest screen announced") { viewer.remoteScreenAvailable }
        let pictures = try await GuestVideoTestSource.packets(width: 160, height: 96, count: 2)
        _ = try await host.sendGuestVideoPacket(pictures[0])
        try await host.setGuestControlGrant(grant)
        try await waitFor("Visible, controllable guest screen") { viewer.screenInputTarget != nil }
        let target = try XCTUnwrap(viewer.screenInputTarget)
        XCTAssertFalse(viewer.submitScreenPassword("a\u{2028}b", target: target))
        XCTAssertFalse(viewer.submitScreenPassword("a\tb", target: target))
        let value = String(repeating: "🔑", count: 70) + " a-Z! "
        let expected: [GuestInputFrame] = [.text(String(repeating: "🔑", count: 64)),
                                            .text(String(repeating: "🔑", count: 6) + " a-Z! "), .key(.returnKey, modifiers: [])]

        try await withScreenViewer(viewer, window: window) { controller in
            @MainActor func openPanel() async throws -> (UITextField, UIButton) {
                try await waitFor("The screen controls present their microphone") {
                    self.element("screen.closed.dictation", in: controller.view) is UIButton
                }
                let microphone = try XCTUnwrap(element("screen.closed.dictation", in: controller.view) as? UIButton)
                XCTAssertEqual(microphone.accessibilityHint, L("keyboard.password.input.hold"))
                XCTAssertTrue(microphone.gestureRecognizers?.contains { $0 is UILongPressGestureRecognizer } == true)
                let hold = try XCTUnwrap(microphone.accessibilityCustomActions?.first)
                XCTAssertEqual(hold.name, L("keyboard.password.input"))
                microphone.sendAction(hold.selector, to: hold.target, for: nil)
                try await waitFor("Hold opens the local credential panel") {
                    self.element("password.input.field", in: controller.view) is UITextField
                }
                let field = try XCTUnwrap(element("password.input.field", in: controller.view) as? UITextField)
                XCTAssertEqual(field.textContentType, .password)
                XCTAssertFalse(field.isSecureTextEntry)
                return (field, try XCTUnwrap(element("password.input.send", in: controller.view) as? UIButton))
            }
            let (field, send) = try await openPanel()
            field.text = value
            field.sendActions(for: .editingChanged)
            try await waitFor("Valid local input enables Send") { send.isEnabled }
            let firstImage = try XCTUnwrap(viewer.receivedImage)
            _ = try await host.sendGuestVideoPacket(pictures[1])
            try await waitFor("The picture changes while the field stays open") { viewer.receivedImage !== firstImage }
            XCTAssertEqual(viewer.screenInputTarget, target)
            XCTAssertTrue(received.isEmpty)
            send.sendActions(for: .touchUpInside)
            try await waitFor("The original host receives the Unicode text and one Return") { received == expected }

            let (staleField, staleSend) = try await openPanel()
            staleField.text = "other account"
            staleField.sendActions(for: .editingChanged)
            try await waitFor("The second local entry is ready") { staleSend.isEnabled }
            try await host.setGuestControlGrant(nil)
            try await waitFor("Control was revoked") { viewer.screenInputTarget == nil }
            try await host.setGuestControlGrant(UUID())
            try await waitFor("A replacement control grant is live") { viewer.screenInputTarget != nil }
            XCTAssertFalse(viewer.submitScreenPassword("stale", target: target))
            staleSend.sendActions(for: .touchUpInside)
            viewer.enqueueRemoteControl(.key(.tab, modifiers: []))
            try await waitFor("New input drains on the replacement grant") { received.last == .key(.tab, modifiers: []) }
            XCTAssertEqual(received, expected + [.key(.tab, modifiers: [])])
            XCTAssertTrue(element("password.input.field", in: controller.view) === staleField)
            XCTAssertEqual(staleField.text, "other account")
        }
    }

    func testCursorSwitchUsesTheDecodedFrameAndWorksWithoutInputPermission() async throws {
        let suite = "GuestCursorTests-" + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        XCTAssertEqual(ScreenCursorPreferences.mode(in: preferences), .embedded)
        ScreenCursorPreferences.save(.local, in: preferences)
        let viewer = GuestConnectionModel(qualityPreferences: preferences)
        let host = Transport()
        let stun = try LoopbackSTUN()
        let window = try makeViewerWindow(viewer, host: host)
        defer {
            viewer.stop()
            Task { await host.close() }
            window.isHidden = true
            stun.stop()
        }
        var requested: Bool?
        host.onGuestCursorEmbeddingRequested = { requested = $0 }
        try await connectGuestViewer(viewer, host: host, stun: stun)
        try await waitFor("Saved iOS preference reaches the host") { viewer.phase == .connected && requested == false }
        XCTAssertFalse(viewer.canSendRemoteControl)
        try await host.setGuestScreenAvailable(true)
        try await waitFor("Guest screen is shared") { viewer.remoteScreenAvailable }
        let sender = GuestVideoSession(transport: host, isHost: true, onImage: { _, _ in }, onFailure: { XCTFail($0) })
        defer { sender.stop() }
        let still = try GuestVideoTestSource.makeBuffer(width: 240, height: 128, index: 1)
        sender.encode(still, at: .zero, cursorMode: .embedded)
        try await waitFor("Previous composed frame remains embedded") { viewer.receivedImage != nil }
        try await host.sendGuestCursorPosition(CGPoint(x: 0.5, y: 0.25))
        try await waitFor("Read-only viewer receives the desktop pointer") { viewer.remoteCursorPosition != nil }
        XCTAssertEqual(viewer.activeCursorMode, .embedded)
        XCTAssertEqual(try XCTUnwrap(viewer.remoteCursorPosition).x, 0.5, accuracy: 0.0001)
        sender.encode(still, at: CMTime(value: 1, timescale: 30), cursorMode: .local)
        try await waitFor("First clean decoded frame activates iOS drawing") { viewer.activeCursorMode == .local }
        try await host.sendGuestCursorPosition(nil)
        try await waitFor("Mac cursor outside the shared display hides overlay") { viewer.remoteCursorPosition == nil }
        ScreenCursorPreferences.save(.embedded, in: preferences)
        try await waitFor("Switch back over the same channel") { requested == true }
        sender.encode(still, at: CMTime(value: 2, timescale: 30), cursorMode: .embedded)
        try await waitFor("Composed frame hides the local cursor") { viewer.activeCursorMode == .embedded }
        XCTAssertEqual(viewer.phase, .connected)
        XCTAssertFalse(viewer.canSendRemoteControl)
    }

    func testIPhoneViewerRendersHostImageAfterLiveQRAndClearsItOnDisconnect() async throws {
        let stun = try LoopbackSTUN()
        let guests = OutgoingGuests()
        let guest = try guests.open(.qr) { stun.url }
        let viewer = guest.model
        let host = try GuestIdentity.Host()
        let hostTransport = Transport()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.isHidden = false
        defer {
            viewer.stop()
            hostTransport.onEvent = nil
            Task { await hostTransport.close() }
            window.isHidden = true
            stun.stop()
        }
        let container = try XCTUnwrap(window.rootViewController?.view)
        for (index, transport) in [viewer.transport, hostTransport].enumerated() {
            transport.webView.frame = CGRect(x: index * 96, y: 0, width: 96, height: 80)
            container.addSubview(transport.webView)
        }

        var hostConnected = false
        var hostControlAvailable = false
        var receivedInput = [GuestInputFrame]()
        let grant = UUID()
        var expectedGrant = grant
        hostTransport.onGuestControlAvailable = { hostControlAvailable = $0 }
        hostTransport.onGuestInput = { receivedGrant, frame in
            XCTAssertEqual(receivedGrant, expectedGrant)
            receivedInput.append(frame)
        }
        var hostFailure: String?
        hostTransport.onEvent = { event in
            switch event {
            case .connected: hostConnected = true
            case .failed(let message): hostFailure = message
            default: break
            }
        }

        let invitation = try scan(host.invitation.token, kind: .guestInvitation)
        await viewer.receive(invitation, source: .directCamera, stunURL: stun.url)
        XCTAssertEqual(viewer.phase, .viewerOffer, viewer.errorMessage ?? "")
        XCTAssertEqual(viewer.exchangeDeadline, host.invitation.expiresAt)
        XCTAssertFalse(viewer.requiresComparison)
        XCTAssertFalse(viewer.isHost)
        let viewerOffer = try scan(viewer.outboundCode, kind: .guestOffer)
        let offer = try host.readOffer(viewerOffer)
        XCTAssertFalse(offer.requiresComparison)
        let answer = try await hostTransport.createGuestAnswer(sdp: offer.sdp, stunURL: stun.url)
        let code = try scan(host.makeAnswer(sdp: answer), kind: .guestAnswer)
        let signals: [(SignalQR.Kind, String)] = [
            (.guestInvitation, invitation), (.guestOffer, viewerOffer), (.guestAnswer, code),
        ]
        let sizes = try signals.map { kind, token in
            let frames = try SignalQR.frames(for: token, kind: kind)
            return "\(kind.rawValue): \(token.utf8.count) characters, \(frames.count) QR frames"
        }
        let report = XCTAttachment(string: (sizes + [
            "Offer SDP: \(offer.sdp.utf8.count) bytes", "Answer SDP: \(answer.utf8.count) bytes",
        ]).joined(separator: "\n"))
        report.name = "Guest QR sizes"
        report.lifetime = .keepAlways
        add(report)
        await viewer.receive(code, source: .directCamera, stunURL: stun.url)
        try await waitFor("WebKit peer connection") {
            (hostConnected && viewer.phase == .connected) || hostFailure != nil || viewer.phase == .ended
        }
        XCTAssertTrue(hostConnected, hostFailure ?? "")
        XCTAssertEqual(viewer.phase, .connected, viewer.errorMessage ?? "")
        try await hostTransport.sendDisplayName("Studio Mac")
        try await waitFor("The QR row shows the connected Mac's name") { guests.sessions.first?.name == "Studio Mac" }
        var observedRename = false
        let observation = guests.objectWillChange.sink {
            if guests.sessions.first?.name == "Office Mac" { observedRename = true }
        }
        defer { observation.cancel() }
        try await hostTransport.sendDisplayName("Office Mac")
        try await waitFor("An already-visible QR row refreshes on rename") { observedRename }
        XCTAssertEqual(guests.sessions.map(\.id), [guest.id])
        XCTAssertNil(viewer.exchangeDeadline)
        XCTAssertFalse(viewer.requiresComparison)
        XCTAssertNil(viewer.comparisonCode)
        XCTAssertTrue(viewer.outboundCode.isEmpty)
        XCTAssertNil(viewer.receivedImage)
        XCTAssertFalse(viewer.remoteScreenAvailable)
        try await hostTransport.setGuestScreenAvailable(true)
        try await waitFor("Mac announces its screen before a viewer receives a frame") { viewer.remoteScreenAvailable }

        // Detailed desktops produce keyframes bigger than the previous 256 KiB
        // limit and interframes that individually exceed the normal queue budget.
        let initialPackets = try await GuestVideoTestSource.packets(width: 1280, height: 800, count: 2, detailed: true)
        let keyframe = initialPackets[0]
        XCTAssertTrue(GuestVideoPacket.isKeyFrame(keyframe))
        XCTAssertGreaterThan(keyframe.count, 256 * 1024)
        let deliverToDecoder = try XCTUnwrap(viewer.transport.onGuestVideoPacket)
        var reassembledPacket: Data?
        viewer.transport.onGuestVideoPacket = { packet in
            reassembledPacket = packet
            deliverToDecoder(packet)
        }
        let initialDelivery = try await hostTransport.sendGuestVideoPacket(keyframe)
        XCTAssertEqual(initialDelivery, .delivered)
        try await waitFor("The viewer reassembles every keyframe chunk") { reassembledPacket != nil }
        XCTAssertEqual(reassembledPacket, keyframe)
        try await waitFor("iPhone receives decoded H.264 image") { viewer.receivedImage?.width == 1280 }
        XCTAssertEqual(viewer.receivedImage?.height, 800)
        let firstMetrics = try XCTUnwrap(viewer.receivedVideoCounters)
        XCTAssertEqual(firstMetrics.packetBytes, UInt64(keyframe.count))
        XCTAssertEqual(firstMetrics.presentedFrames, 1)
        let firstImage = try XCTUnwrap(viewer.receivedImage)
        XCTAssertNil(viewer.screenThumbnail.snapshot, "Receiving a packet must not mark the screen as viewed")
        let parent = try XCTUnwrap(window.rootViewController)
        let streamHost = UIHostingController(rootView: ScreenStreamView(model: viewer))
        parent.addChild(streamHost)
        streamHost.view.frame = container.bounds
        container.addSubview(streamHost.view)
        streamHost.didMove(toParent: parent)
        try await waitFor("The visible screen supplies the connection card with a thumbnail") {
            viewer.screenThumbnail.snapshot != nil
        }
        let firstPreview = try XCTUnwrap(viewer.screenThumbnail.snapshot)
        XCTAssertEqual([firstPreview.image.width, firstPreview.image.height], [640, 400])
        XCTAssertEqual([firstPreview.sourceWidth, firstPreview.sourceHeight], [1280, 800])
        let detailedUpdate = initialPackets[1]
        XCTAssertFalse(GuestVideoPacket.isKeyFrame(detailedUpdate))
        XCTAssertGreaterThan(detailedUpdate.count, 48 * 1024)
        let updateDelivery = try await hostTransport.sendGuestVideoPacket(detailedUpdate)
        XCTAssertEqual(updateDelivery, .delivered)
        try await waitFor("The viewer receives and displays the detailed update") {
            reassembledPacket == detailedUpdate && viewer.receivedImage !== firstImage
        }
        viewer.transport.onGuestVideoPacket = deliverToDecoder
        streamHost.willMove(toParent: nil)
        streamHost.view.removeFromSuperview()
        streamHost.removeFromParent()

        try await waitFor("Control channel ready") { hostControlAvailable }
        XCTAssertFalse(viewer.canSendRemoteControl)
        viewer.enqueueRemoteControl(.text("before grant"))
        try await hostTransport.setGuestControlGrant(grant)
        try await waitFor("iPhone receives host consent") { viewer.canSendRemoteControl }
        try await withScreenViewer(viewer, window: window) { host in
            try await checkFloatingDraft(in: host, window: window) { receivedInput }
        }
        XCTAssertEqual(receivedInput, [.text("Draft"), .text("More")])
        receivedInput.removeAll()
        let emoji = String(repeating: "🐈", count: 200)
        let empty = await ScreenDictationDraft.insert("\n\t", on: viewer, grant: grant)
        XCTAssertFalse(empty)
        let greeting = JapaneseSample.text("greeting.morning")
        let accepted = await ScreenDictationDraft.insert(emoji + "\n" + greeting + "\t", on: viewer, grant: grant)
        XCTAssertTrue(accepted)
        try await waitFor("Only the confirmed draft text reaches the shared screen") {
            receivedInput.last == .text(greeting)
        }
        let inserted = receivedInput.compactMap { frame -> String? in
            if case .text(let text) = frame { return text }
            return nil
        }
        XCTAssertEqual(inserted.count, receivedInput.count)
        XCTAssertEqual(inserted.joined(), emoji + greeting)
        XCTAssertTrue(receivedInput.allSatisfy(\.isValid))
        receivedInput.removeAll()
        let accessory = viewer.accessoryInput
        accessory.tap(.command)
        accessory.tap(.command, count: 2)
        accessory.send(.key(.tab, modifiers: []))
        accessory.tap(.shift)
        accessory.send(.click(x: 0.4, y: 0.6))
        let lockedInputs: [GuestInputFrame] = [.heldModifiers([.command]), .key(.tab, modifiers: []),
            .modifiedPointer(.click, x: 0.4, y: 0.6, modifiers: [.shift])]
        try await waitFor("Command stays held over the live input channel") { receivedInput.count >= lockedInputs.count }
        XCTAssertEqual(receivedInput, lockedInputs)
        func page(_ phase: ScenePhase) -> some View {
            PhoneScreenViewerLayout(screen: viewer) { Color.black }
                .environment(\.scenePhase, phase)
        }
        let pageHost = UIHostingController(rootView: page(.active))
        parent.addChild(pageHost)
        pageHost.view.frame = container.bounds
        container.addSubview(pageHost.view)
        pageHost.didMove(toParent: parent)
        pageHost.view.layoutIfNeeded()
        await Task.yield()
        pageHost.rootView = page(.background)
        pageHost.view.layoutIfNeeded()
        try await waitFor("Backgrounding releases Command through the same guest channel") {
            receivedInput.last == .heldModifiers([])
        }
        XCTAssertEqual(accessory.state(of: .command), .off)
        XCTAssertEqual(receivedInput, lockedInputs + [.heldModifiers([])])
        pageHost.rootView = page(.active)
        pageHost.view.layoutIfNeeded()
        await Task.yield()
        accessory.tap(.option)
        accessory.tap(.option, count: 2)
        try await waitFor("A fresh Option lock is accepted after returning") { receivedInput.last == .heldModifiers([.option]) }
        pageHost.willMove(toParent: nil)
        pageHost.view.removeFromSuperview()
        pageHost.removeFromParent()
        try await waitFor("Leaving the viewer releases Option without a disconnect") { receivedInput.last == .heldModifiers([]) }
        XCTAssertTrue(viewer.canSendRemoteControl)
        receivedInput.removeAll()
        accessory.tap(.command)
        accessory.tap(.command, count: 2)
        try await waitFor("Option release permits a new Command lock on this grant") { receivedInput.last == .heldModifiers([.command]) }
        let preSleepDecoder = try XCTUnwrap(viewer.transport.onGuestVideoPacket)
        // As in the live viewer, a synchronous UI observer can release its locks
        // before the model finishes handling the display transition.
        let releaseOnSleep = viewer.$isRemoteDisplayAsleep.filter { $0 }.sink { _ in accessory.releaseAll() }
        defer { releaseOnSleep.cancel() }
        try await hostTransport.resetGuestVideo()
        try await hostTransport.setGuestDisplayAsleep(true)
        try await waitFor("Display sleep clears the picture on the live QR connection") {
            viewer.isRemoteDisplayAsleep && viewer.receivedImage == nil
        }
        XCTAssertEqual(viewer.phase, .connected)
        XCTAssertTrue(viewer.remoteScreenAvailable)
        XCTAssertNil(viewer.screenThumbnail.snapshot)
        XCTAssertTrue(viewer.canSendRemoteControl)
        let asleepDelivery = try await hostTransport.sendGuestVideoPacket(keyframe)
        XCTAssertEqual(asleepDelivery, .waitingForKeyframe)
        preSleepDecoder(keyframe)
        viewer.enqueueRemoteControl(.click(x: 0.5, y: 0.5))
        viewer.enqueueRemoteControl(.text("during display sleep"))
        viewer.requestRemoteDisplayWake()
        try await waitFor("The authorized wake tap reaches the host") { receivedInput.contains(.wakeDisplay) }
        XCTAssertEqual(receivedInput, [.heldModifiers([.command]), .heldModifiers([]), .wakeDisplay])
        XCTAssertEqual(accessory.state(of: .command), .off)
        XCTAssertTrue(viewer.isRemoteDisplayAsleep, "Only the host can confirm that its display has woken")
        XCTAssertNil(viewer.receivedImage)
        receivedInput.removeAll()
        try await hostTransport.setGuestDisplayAsleep(false)
        try await waitFor("Host confirms the QR session resumed") { !viewer.isRemoteDisplayAsleep }
        viewer.requestRemoteDisplayWake()

        let resumedPackets = try await GuestVideoTestSource.packets(width: 160, height: 96, count: 2)
        let resumedKeyframe = resumedPackets[0]
        let interFrame = resumedPackets[1]
        XCTAssertTrue(GuestVideoPacket.isKeyFrame(resumedKeyframe))
        XCTAssertFalse(GuestVideoPacket.isKeyFrame(interFrame))
        let resumedDelivery = try await hostTransport.sendGuestVideoPacket(resumedKeyframe)
        XCTAssertEqual(resumedDelivery, .delivered)
        try await waitFor("Video resumes at the new dimensions") { viewer.receivedImage?.width == 160 }
        XCTAssertEqual(viewer.receivedImage?.height, 96)
        let input: [GuestInputFrame] = [.movePointer(x: 0.4, y: 0.25), .click(x: 0.5, y: 0.25), .doubleClick(x: 0.7, y: 0.5),
                                       .beginDrag(x: 0.2, y: 0.5),
                                       .endDrag(x: 0.4, y: 0.7), .text("Olá")]
        viewer.enqueueRemoteControl(.movePointer(x: 0.2, y: 0.25))
        for frame in input { viewer.enqueueRemoteControl(frame) }
        try await waitFor("Host receives iPhone input in order") { receivedInput.count >= input.count }
        XCTAssertEqual(receivedInput, input)
        let resumedGrant = UUID()
        let receiveGrant = try XCTUnwrap(viewer.transport.onGuestControlGrant)
        var didResume = false
        viewer.transport.onGuestControlGrant = { value in
            receiveGrant(value)
            didResume = value == resumedGrant
        }
        expectedGrant = resumedGrant
        try await hostTransport.setGuestControlGrant(resumedGrant)
        try await waitFor("Viewer adopts the new grant on the same QR connection") { didResume }
        XCTAssertTrue(viewer.canSendRemoteControl)
        let stale = await ScreenDictationDraft.insert("Permission expired while drafting", on: viewer, grant: grant)
        XCTAssertFalse(stale)
        try await viewer.transport.sendGuestInput(.scroll(x: 0.5, y: 0.25, deltaX: 0, deltaY: 10), grant: grant)
        let freshClick = GuestInputFrame.click(x: 0.1, y: 0.8)
        viewer.enqueueRemoteControl(freshClick)
        try await waitFor("Host accepts a fresh click after resume") { receivedInput.last == freshClick }
        XCTAssertEqual(receivedInput, input + [freshClick])
        try await hostTransport.setGuestDisplayAsleep(true)
        try await waitFor("The viewer sees the second sleep") { viewer.isRemoteDisplayAsleep }
        try await hostTransport.setGuestControlGrant(nil)
        try await waitFor("Host revocation reaches iPhone") { !viewer.canSendRemoteControl }
        viewer.requestRemoteDisplayWake()
        viewer.enqueueRemoteControl(.text("after revoke"))
        try await hostTransport.resetGuestVideo()
        var requestedReadOnlyKeyframe = false
        hostTransport.onGuestVideoKeyframeRequested = { requestedReadOnlyKeyframe = true }
        try await hostTransport.setGuestDisplayAsleep(false)
        try await waitFor("Local display wake preserves a revocation made during sleep") { !viewer.isRemoteDisplayAsleep }
        XCTAssertFalse(viewer.canSendRemoteControl)
        try await waitFor("The host receives the read-only viewer's wake keyframe request") { requestedReadOnlyKeyframe }
        let readOnlyDelivery = try await hostTransport.sendGuestVideoPacket(resumedKeyframe)
        XCTAssertEqual(readOnlyDelivery, .delivered)
        try await waitFor("Read-only QR viewer receives a fresh keyframe") { viewer.receivedImage?.width == 160 }
        await viewer.transport.closeGuestControlChannel()
        try await waitFor("Host observes control closing") { !hostControlAvailable }
        let previousImage = try XCTUnwrap(viewer.receivedImage)
        let interFrameDelivery = try await hostTransport.sendGuestVideoPacket(interFrame)
        XCTAssertEqual(interFrameDelivery, .delivered)
        try await waitFor("Screen still updates in view-only mode") {
            guard let image = viewer.receivedImage else { return false }
            return image.dataProvider?.data as Data? != previousImage.dataProvider?.data as Data?
        }
        XCTAssertEqual(receivedInput, input + [freshClick])

        // Exercise the same bounded sender used by the Mac capture callback,
        // including a privacy reset followed immediately by fresh source pixels.
        let sender = GuestVideoSession(transport: hostTransport, isHost: true,
                                       onImage: { _, _ in XCTFail("Host received a guest image") },
                                       onFailure: { XCTFail($0) })
        defer { sender.stop() }
        // Exercise the same backpressure result that a full SCTP send buffer
        // returns. After two drops the real data channel can accept the frame.
        _ = try await hostTransport.webView.evaluateJavaScript("""
            window.probeVideoAttempts = [];
            const sendVideo = window.jika.sendGuestVideoPacket;
            window.jika.sendGuestVideoPacket = function (...args) {
                window.probeVideoAttempts.push(performance.now());
                if (window.probeVideoAttempts.length <= 2) return "congested";
                window.jika.sendGuestVideoPacket = sendVideo;
                return sendVideo.apply(this, args);
            };
            true
            """)
        let still = try GuestVideoTestSource.makeBuffer(width: 240, height: 128, index: 1)
        sender.encode(still, at: CMClockGetTime(CMClockGetHostTimeClock()))
        try await waitFor("stationary screen retries congestion through the real guest channel") {
            viewer.receivedImage?.width == 240
        }
        let retryTimes = try await hostTransport.webView.evaluateJavaScript("window.probeVideoAttempts")
        let times = try XCTUnwrap(retryTimes as? [Double])
        XCTAssertEqual(times.count, 3)
        if times.count == 3 { XCTAssertGreaterThanOrEqual(times[2] - times[0], 140, "coalesce repeated requests") }
        let notifications = NotificationCenter.default
        let preBackgroundFrame = try XCTUnwrap(viewer.transport.onGuestVideoPacket)
        viewer.didPresentScreenImage(try XCTUnwrap(viewer.receivedImage))
        try await waitFor("A newly viewed source replaces the old preview") {
            viewer.screenThumbnail.snapshot?.sourceWidth == 240
        }
        let stationaryPreview = try XCTUnwrap(viewer.screenThumbnail.snapshot).image
        viewer.endScreenPresentation()
        notifications.post(name: UIApplication.willResignActiveNotification, object: self)
        XCTAssertEqual(viewer.receivedImage?.width, 240)
        notifications.post(name: UIApplication.didEnterBackgroundNotification, object: self)
        XCTAssertEqual(viewer.phase, .connected)
        XCTAssertNil(viewer.receivedImage)
        XCTAssertNil(viewer.transport.onGuestVideoPacket)
        XCTAssertTrue(viewer.screenThumbnail.snapshot?.image === stationaryPreview)
        viewer.transport.onGuestVideoReset?()
        XCTAssertNil(viewer.screenThumbnail.snapshot, "A host reset must discard the card even in the background")
        XCTAssertNil(viewer.transport.onGuestVideoPacket, "A host privacy reset must not reactivate background decoding")
        try await waitFor("The host paused video for the background viewer") { hostTransport.guestVideoViewerPaused }
        _ = try await viewer.transport.webView.evaluateJavaScript("""
            const updateViewer = window.jika.setGuestVideoViewerPaused;
            window.jika.setGuestVideoViewerPaused = function(token, args) {
                if (args.paused === "0") {
                    window.jika.setGuestVideoViewerPaused = updateViewer;
                    throw Error("media bridge resuming");
                }
                return updateViewer(token, args);
            };
            true
            """)
        notifications.post(name: UIApplication.didBecomeActiveNotification, object: self)
        preBackgroundFrame(keyframe)
        try await waitFor("A transient resume failure does not leave the host paused") { !hostTransport.guestVideoViewerPaused }
        try await waitFor("The foreground viewer recovers a stationary desktop without a new capture") {
            viewer.receivedImage?.width == 240
        }
        XCTAssertEqual(viewer.phase, .connected)
        XCTAssertFalse(viewer.canSendRemoteControl, "Returning to the live picture must preserve the host's revocation")

        // A peer can ask for several recovery frames just before the capture
        // becomes private. No scheduled replay may cross the screen reset.
        hostTransport.onGuestVideoKeyframeRequested?()
        hostTransport.onGuestVideoKeyframeRequested?()
        sender.suspendCapture()
        try await waitFor("capture reset clears the displayed picture") { viewer.receivedImage == nil }
        try await viewer.transport.requestGuestVideoKeyframe()
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertNil(viewer.receivedImage)
        try await sendUntilDisplayed(width: 208, sender: sender, viewer: viewer)
        XCTAssertEqual(viewer.phase, .connected)

        hostTransport.onGuestVideoQualityRequested = { sender.setPreference($0) }
        defer { hostTransport.onGuestVideoQualityRequested = nil }
        try await sendUntilDisplayed(width: 2560, height: 1600, sender: sender, viewer: viewer)
        // The desktop is now stationary. A viewer changing quality must receive a new
        // picture at that size over the same channel without another capture event.
        for quality in [GuestVideoQuality.medium, .low, .high] {
            try await viewer.transport.requestVideoQuality(.init(quality: quality))
            let size = quality.maximumSize
            try await waitFor("The iPhone receives the newly requested resolution") {
                viewer.receivedImage?.width == size.long && viewer.receivedImage?.height == size.short
            }
        }
        XCTAssertEqual(viewer.phase, .connected)

        let lateFrame = try XCTUnwrap(viewer.transport.onGuestVideoPacket)
        let lateReset = try XCTUnwrap(viewer.transport.onGuestVideoReset)
        notifications.post(name: UIApplication.didEnterBackgroundNotification, object: self)
        try await hostTransport.setGuestScreenAvailable(false)
        try await waitFor("Withdrawing the screen grant clears its last image on iPhone") {
            !viewer.remoteScreenAvailable && viewer.receivedImage == nil
        }
        hostTransport.onGuestVideoKeyframeRequested = { XCTFail("Screen access was revoked in the background") }
        notifications.post(name: UIApplication.didBecomeActiveNotification, object: self)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertNil(viewer.receivedImage)
        await hostTransport.close()
        try await waitFor("iPhone removes its QR row after the Mac disconnects") {
            viewer.phase == .ended && guests.sessions.isEmpty
        }
        XCTAssertNil(viewer.receivedImage)
        XCTAssertNil(viewer.transport.onGuestVideoPacket)
        XCTAssertNil(viewer.transport.onGuestVideoReset)
        lateReset()
        lateFrame(keyframe)
        notifications.post(name: UIApplication.didEnterBackgroundNotification, object: self)
        notifications.post(name: UIApplication.didBecomeActiveNotification, object: self)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertNil(viewer.receivedImage)
        XCTAssertNil(viewer.transport.onGuestVideoPacket)
    }

    func testRegisteredScreenThumbnailSurvivesClosingViewerAndExpiresWithGrant() async throws {
        let suite = UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        func identity() throws -> PairingIdentity {
            let keys = Curve25519.Signing.PrivateKey().rawRepresentation + Curve25519.KeyAgreement.PrivateKey().rawRepresentation
            return try PairingIdentity(keyMaterial: keys, defaults: prefs, now: Date.init)
        }
        let local = try identity()
        try local.pair(with: identity().pairingCode)
        let session = SessionModel(role: .phone, identityProvider: { local }, cloudPreferences: prefs)
        let web = session.transport.webView
        let deadline = ContinuousClock.now + .seconds(8)
        while (try? await web.evaluateJavaScript("typeof window.jika === 'object'")) as? Bool != true {
            guard ContinuousClock.now < deadline else { throw TestTimeout() }
            try await Task.sleep(for: .milliseconds(20))
        }
        _ = try await web.evaluateJavaScript("""
            window.jika.createOffer = () => 'test offer';
            window.jika.openRegisteredScreen = window.jika.closeRegisteredScreen = () => '';
            true
            """)
        await session.createOffer()
        session.transport.onEvent?(.connected(route: "test"))
        session.transport.onRegisteredScreenGrant?(UUID())
        let screen = try await session.openRegisteredScreen()
        XCTAssertTrue(screen.screenThumbnail === session.screenThumbnail)
        let packets = try await GuestVideoTestSource.packets(width: 960, height: 320, count: 2)
        session.transport.onGuestVideoPacket?(packets[0])
        try await waitFor("First registered frame decoded") { screen.receivedImage != nil }
        let first = try XCTUnwrap(screen.receivedImage)
        XCTAssertNil(session.screenThumbnail.snapshot)
        screen.didPresentScreenImage(first)
        try await waitFor("First registered frame captured") { session.screenThumbnail.snapshot != nil }
        let initial = try XCTUnwrap(session.screenThumbnail.snapshot)
        XCTAssertEqual([initial.image.width, initial.image.height], [640, 213])
        XCTAssertEqual([initial.sourceWidth, initial.sourceHeight], [960, 320])
        session.transport.onGuestVideoPacket?(packets[1])
        try await waitFor("A newer registered frame decoded") { screen.receivedImage !== first }
        screen.didPresentScreenImage(try XCTUnwrap(screen.receivedImage))
        XCTAssertTrue(session.screenThumbnail.snapshot?.image === initial.image)
        session.closeRegisteredScreen(screen)
        try await waitFor("Closing the viewer preserves its last presented frame") {
            guard let image = session.screenThumbnail.snapshot?.image else { return false }
            return image !== initial.image
        }
        let last = try XCTUnwrap(session.screenThumbnail.snapshot).image
        let again = try await session.openRegisteredScreen()
        XCTAssertTrue(again.screenThumbnail.snapshot?.image === last)
        session.transport.onGuestVideoPacket?(packets[0])
        try await waitFor("The reopened viewer receives its own frame") { again.receivedImage != nil }
        let reopened = try XCTUnwrap(again.receivedImage)
        again.didPresentScreenImage(reopened)
        try await waitFor("Reopening refreshes the preview") { session.screenThumbnail.snapshot?.image !== last }
        session.transport.onRegisteredScreenGrant?(nil)
        again.didPresentScreenImage(reopened)
        again.endScreenPresentation()
        XCTAssertNil(session.screenThumbnail.snapshot)
        XCTAssertNil(session.registeredScreen)
        await session.reset()
    }

    private func sendUntilDisplayed(width: Int, height: Int = 128, sender: GuestVideoSession, viewer: GuestConnectionModel) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        var index = 0
        while viewer.receivedImage?.width != width && ContinuousClock.now < deadline {
            let pixels = try GuestVideoTestSource.makeBuffer(width: width, height: height, index: index)
            sender.encode(pixels, at: CMClockGetTime(CMClockGetHostTimeClock()))
            index += 1
            try await Task.sleep(for: .milliseconds(35))
        }
        XCTAssertEqual(viewer.receivedImage?.width, width)
    }

    private func scan(_ token: String, kind: SignalQR.Kind) throws -> String {
        var assembler = SignalQR.Assembler(kind: kind)
        var result: String?
        for frame in try SignalQR.frames(for: token, kind: kind).reversed() {
            result = try assembler.add(frame) ?? result
        }
        return try XCTUnwrap(result, "QR assembly did not return a code")
    }

    private func checkFloatingDraft(in host: UIViewController, window: UIWindow,
                                    receivedInput: () -> [GuestInputFrame]) async throws {
        try await waitFor("The closed screen row presents its microphone", timeout: .seconds(4)) {
            element("screen.closed.dictation", in: host.view) is UIButton
        }
        let surface = try XCTUnwrap(findView(GuestRemoteTouchSurface.TouchView.self, in: host.view))
        func videoBounds() -> CGRect {
            host.view.layoutIfNeeded()
            return surface.convert(surface.bounds, to: window)
        }
        let collapsedVideo = videoBounds()
        let microphone = try XCTUnwrap(element("screen.closed.dictation", in: host.view) as? UIButton)
        let point = microphone.convert(CGPoint(x: microphone.bounds.midX, y: microphone.bounds.midY), to: window)
        XCTAssertTrue(window.hitTest(point, with: nil) === microphone)
        microphone.sendActions(for: .touchUpInside)
        try await waitFor("The draft and its one-row controls are visible together") {
            element("screen.dictation.editor", in: host.view) is VoiceDraftTextView
                && element("screen.dictation.controls.dictation", in: host.view) is UIButton
        }
        host.view.layoutIfNeeded()
        let field = try XCTUnwrap(element("screen.dictation.editor", in: host.view) as? VoiceDraftTextView)
        let rowMicrophone = try XCTUnwrap(element("screen.dictation.controls.dictation", in: host.view))
        let fieldRect = field.convert(field.bounds, to: window)
        let rowRect = rowMicrophone.convert(rowMicrophone.bounds, to: window)
        XCTAssertGreaterThan(fieldRect.width, 100)
        XCTAssertGreaterThan(fieldRect.height, 20)
        XCTAssertLessThan(fieldRect.maxY, rowRect.minY)
        XCTAssertGreaterThanOrEqual(rowRect.height, 40)
        XCTAssertEqual(field.mode, .closed)
        XCTAssertEqual(videoBounds().maxY, collapsedVideo.maxY, accuracy: 1,
                       "Opening only the floating draft keeps the video and touch surface in place")
        XCTAssertNil(element("screen.closed.dictation", in: host.view), "Only the local row handles taps while drafting")
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = "Live screen with floating draft and closed keyboard row"
        attachment.lifetime = .keepAlways
        add(attachment)

        field.modeChanged(.custom)
        try await waitFor("The local custom keyboard and the live touch surface share an edge") {
            guard let keys = element("screen.dictation.customKeyboard", in: host.view) as? ScreenRepeatKeyboard,
                  keys.isReady, keys.bounds.height > 60 else { return false }
            let video = videoBounds()
            let footer = keys.convert(keys.bounds, to: window)
            return video.height < collapsedVideo.height - 12 && abs(video.maxY - footer.minY) < 2
        }
        field.modeChanged(.system)
        do {
            try await waitFor("The local system keyboard and its single row also resize the stream") {
                guard let mic = element("screen.dictation.controls.dictation", in: host.view),
                      field.isFirstResponder, host.view.keyboardLayoutGuide.layoutFrame.height > 100 else { return false }
                let video = videoBounds()
                let row = mic.convert(mic.bounds, to: window)
                return video.height < collapsedVideo.height - 50 && abs(video.maxY - row.minY) < 4
            }
        } catch {
            let mic = element("screen.dictation.controls.dictation", in: host.view)
            XCTFail("firstResponder=\(field.isFirstResponder) mode=\(field.mode) keyboardGuide=\(host.view.keyboardLayoutGuide.layoutFrame) collapsed=\(collapsedVideo) video=\(videoBounds()) controls=\(String(describing: mic.map { $0.convert($0.bounds, to: window) }))")
            throw error
        }
        field.modeChanged(.closed)
        try await waitFor("Hiding the local keyboard restores the same touch and video bounds") {
            field.mode == .closed && abs(videoBounds().height - collapsedVideo.height) < 2
        }
        let insert = try XCTUnwrap(element("screen.dictation.insert", in: host.view) as? UIButton)
        var confirmed = [GuestInputFrame]()
        for text in ["Draft", "More"] {
            field.becomeFirstResponder()
            field.insertText(text)
            try await waitFor("The draft is ready for explicit insertion") { field.text == text && insert.isEnabled }
            XCTAssertEqual(receivedInput(), confirmed)
            insert.sendActions(for: .touchUpInside)
            confirmed.append(.text(text))
            try await waitFor("The host receives the draft exactly once") { receivedInput() == confirmed }
            try await waitFor("The open draft is cleared") { field.text.isEmpty }
            try await waitFor("An empty draft cannot be inserted again") { !insert.isEnabled }
            XCTAssertTrue(element("screen.dictation.editor", in: host.view) === field)
        }
        field.becomeFirstResponder()
        field.insertText("Unsent")
        field.resignFirstResponder()
    }

    private func withScreenViewer(_ viewer: GuestConnectionModel, window: UIWindow,
                                  perform: @MainActor (UIViewController) async throws -> Void) async throws {
        let previousKeyWindow = window.windowScene?.keyWindow
        window.makeKeyAndVisible()
        defer { previousKeyWindow?.makeKey() }
        let parent = try XCTUnwrap(window.rootViewController)
        let host = UIHostingController(rootView: ScreenStreamPage(screen: viewer)
            .environment(\.scenePhase, .active)
            .environment(\.voiceDraftAutoStartsRecording, false))
        parent.addChild(host)
        host.view.frame = parent.view.bounds
        parent.view.addSubview(host.view)
        host.didMove(toParent: parent)
        defer {
            host.willMove(toParent: nil)
            host.view.removeFromSuperview()
            host.removeFromParent()
        }
        try await perform(host)
    }

    private func findView<T: UIView>(_ type: T.Type, in view: UIView) -> T? {
        if let match = view as? T { return match }
        return view.subviews.lazy.compactMap { self.findView(type, in: $0) }.first
    }

    func element(_ identifier: String, in view: UIView) -> UIView? {
        if view.accessibilityIdentifier == identifier { return view }
        return view.subviews.lazy.compactMap { self.element(identifier, in: $0) }.first
    }

    private func makeViewerWindow(_ viewer: GuestConnectionModel, host: Transport) throws -> UIWindow {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = try XCTUnwrap(scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first)
        let window = UIWindow(windowScene: scene)
        let controller = UIViewController()
        window.rootViewController = controller
        window.isHidden = false
        for (index, peer) in [viewer.transport, host].enumerated() {
            peer.webView.frame = CGRect(x: index * 96, y: 0, width: 96, height: 80)
            controller.view.addSubview(peer.webView)
        }
        return window
    }

    private func connectGuestViewer(_ viewer: GuestConnectionModel, host: Transport, stun: LoopbackSTUN) async throws {
        // A cold Simulator can start its WebContent processes after the app has launched.
        let deadline = ContinuousClock.now + .seconds(30)
        for peer in [viewer.transport, host] {
            while (try? await peer.webView.evaluateJavaScript("typeof window.jika === 'object'")) as? Bool != true {
                guard ContinuousClock.now < deadline else {
                    XCTFail("Waiting for the bundled WebRTC page to load")
                    throw TestTimeout()
                }
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        let identity = try GuestIdentity.Host()
        await viewer.receive(identity.invitation.token, source: .directCamera, stunURL: stun.url)
        XCTAssertEqual(viewer.phase, .viewerOffer, viewer.errorMessage ?? "")
        let offer = try identity.readOffer(viewer.outboundCode)
        let answer = try await host.createGuestAnswer(sdp: offer.sdp, stunURL: stun.url)
        await viewer.receive(try identity.makeAnswer(sdp: answer), source: .directCamera, stunURL: stun.url)
    }

    private func waitFor(_ description: String, timeout: Duration = .seconds(12), _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail(description)
                throw TestTimeout()
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private struct TestTimeout: Error {}
}
#endif
