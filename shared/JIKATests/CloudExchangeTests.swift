import CloudKit
import Combine
import CoreMedia
import CryptoKit
import XCTest
import WebKit
#if os(macOS)
import AppKit
import Quartz
import Vision
import Network
import SwiftUI
#else
import SwiftUI
import UIKit
import QuickLook
#endif
@testable import JIKA

@MainActor
final class TestCloudMailbox: CloudSignalStore {
    let sharesAppleAccount: Bool
    var slots: [String: CloudSignal] = [:]
    var offers: [CloudSignal] = []
    var answers: [String] = []
    var offerPairs: [String] = []
    var answerPairs: [String] = []
    var fetchedPairs: [String] = []
    var check: () async throws -> Void = {}

    init(sharesAppleAccount: Bool = false) {
        self.sharesAppleAccount = sharesAppleAccount
    }

    func checkAccount() async throws { try await check() }
    func confirmsSameAppleAccount() async throws -> Bool { sharesAppleAccount }
    func fetch(pair: String) async throws -> CloudSignal? {
        fetchedPairs.append(pair)
        return slots[pair]
    }
    func putOffer(_ offer: CloudSignal, pair: String) async throws {
        offers.append(offer)
        offerPairs.append(pair)
        slots[pair] = offer
    }
    func putAnswer(_ token: String, for attempt: UUID, pair: String) async throws {
        guard slots[pair]?.id == attempt else { throw CocoaError(.fileNoSuchFile) }
        slots[pair]?.answer = token
        answers.append(token)
        answerPairs.append(pair)
    }
    func clear(attempt: UUID, pair: String) async throws {
        if slots[pair]?.id == attempt { slots.removeValue(forKey: pair) }
    }
}

@MainActor
final class CloudExchangeTests: XCTestCase {
    private func device(protocolVersions: [Int] = JIKAProtocolVersion.supported,
                        defaultRoutes: Bool = false) throws -> (PairingIdentity, UserDefaults) {
        let name = "JIKA.cloud.test." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        // These fixtures exercise the user's choice of cloud/push-only routes.
        if !defaultRoutes { ConnectionRoute.signaling.setEnabled(false, in: defaults) }
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: name) }
        let keys = Curve25519.Signing.PrivateKey().rawRepresentation + Curve25519.KeyAgreement.PrivateKey().rawRepresentation
        return (try PairingIdentity(keyMaterial: keys, defaults: defaults, now: Date.init,
                                    supportedProtocolVersions: protocolVersions), defaults)
    }

    private func devices(using store: TestCloudMailbox, initiatorRole: SessionModel.Role = .phone,
                         initiallyPaired: Bool = true, receiveQuality: GuestVideoQuality = .high,
                         minimumFPS: Double = ScreenQualityPreferences.defaultMinimumFPS) throws -> (SessionModel, SessionModel) {
        let (sender, senderPreferences) = try device()
        let (recipient, recipientPreferences) = try device()
        ScreenQualityPreferences.save(receiveQuality, in: senderPreferences)
        ScreenQualityPreferences.saveMinimumFPS(minimumFPS, in: senderPreferences)
        if initiallyPaired {
            try sender.pair(with: recipient.pairingCode)
            try recipient.pair(with: sender.pairingCode)
        }
        let initiator = SessionModel(role: initiatorRole, identityProvider: { sender }, cloudStore: store,
                                     cloudPollInterval: .milliseconds(25), cloudPreferences: senderPreferences,
                                     pushRouteStore: TestPushRoutes(),
                                     sendPush: { _, _, _, _ in XCTFail("iCloud signaling sent an offer through the Worker") })
        let listener = SessionModel(role: .mac, identityProvider: { recipient }, cloudStore: store,
                                    cloudPollInterval: .milliseconds(25), cloudPreferences: recipientPreferences,
                                    pushRouteStore: TestPushRoutes(),
                                    sendAnswer: { _, _, _, _, _ in XCTFail("iCloud signaling sent an answer through the Worker") })
        return (initiator, listener)
    }

    private func assertPushTimeline(_ model: SessionModel, _ expected: [PushProgressStage],
                                    file: StaticString = #filePath, line: UInt = #line) throws {
        let attemptID = try XCTUnwrap(model.pushProgress.attempts.first?.id, file: file, line: line)
        let idField = "attempt=\(attemptID)"
        let names = DebugLogStore.shared.entries.compactMap { entry -> String? in
            let fields = entry.line.split(separator: " ")
            guard fields.count >= 3, fields[1].hasPrefix("push.") else { return nil }
            let beginsAttempt = fields.count >= 4 && fields[2].hasPrefix("direction=") && fields[3] == idField
            let advancesAttempt = fields.count == 3 && fields[2] == idField
            guard beginsAttempt || advancesAttempt else { return nil }
            return String(fields[1].dropFirst("push.".count))
        }
        XCTAssertEqual(names, expected.map(\.diagnosticName), file: file, line: line)
    }

    private func waitUntil(_ condition: () -> Bool, timeout: Duration = .seconds(8),
                           file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline else {
                return try XCTUnwrap(condition() ? () : nil, "Timed out after \(timeout) waiting for this condition", file: file, line: line)
            }
            try await Task.sleep(for: .milliseconds(25))
        }
    }

    private func withLoopbackDevices(_ devices: [SessionModel], hideMacWindow: Bool = false,
                                     unmountedDevice: SessionModel? = nil, stunDelayMS: Int = 0,
                                     run test: () async throws -> Void) async throws {
        let stun = try LoopbackSTUN(delayMS: stunDelayMS)
        defer { stun.stop() }
        #if os(macOS)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 220, height: 160),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let container = try XCTUnwrap(window.contentView)
        window.orderFront(nil)
        defer { window.close() }
        #else
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.isHidden = false
        let container = try XCTUnwrap(window.rootViewController?.view)
        defer { window.isHidden = true }
        #endif
        for device in devices {
            device.stunAddress = stun.url
            if device === unmountedDevice {
                XCTAssertNil(device.transport.webView.window)
                continue
            }
            device.transport.webView.frame = CGRect(x: 0, y: 0, width: 100, height: 80)
            container.addSubview(device.transport.webView)
        }
        #if os(macOS)
        if hideMacWindow {
            window.orderOut(nil)
            XCTAssertFalse(window.isVisible)
            for device in devices { XCTAssertTrue(device.transport.webView.window === window) }
        }
        #endif
        do {
            try await test()
        } catch {
            for device in devices {
                device.stopCloudListening()
                await device.reset()
            }
            throw error
        }
    }

    #if os(iOS)
    func testOfflinePhoneDeviceDetailsShowBrowserAndFilePoliciesSeparately() async throws {
        let (viewer, mac) = try devices(using: TestCloudMailbox())
        let peer = mac.ownFingerprint
        let registration = try XCTUnwrap(viewer.mcpRegistration(for: peer))
        viewer.cloudPreferences.set("allow", forKey: PeerPresentationPolicy.key(for: registration, browser: true))
        viewer.cloudPreferences.set("deny", forKey: PeerPresentationPolicy.key(for: registration, browser: false))
        let connections = OutgoingConnections(setup: viewer, localDiscovery: nil)
        let details = NavigationStack {
            PhoneRegisteredDeviceSettings(connections: connections, name: "Studio Mac", fingerprint: peer)
        }
        let rows = try await renderedRows(details, height: 580, named: "Offline device details")
        let policyRows = rows.filter { ["Browser", "Open automatically", "Files and images", "Decline"].contains($0) }
        XCTAssertEqual(policyRows, ["Browser", "Open automatically", "Files and images", "Decline"], rows.description)
        XCTAssertNil(connections.link(for: peer))
    }

    func testPhoneOpensBrowserAndImageAbovePresentedScreen() async throws {
        let (viewer, host) = try devices(using: TestCloudMailbox())
        let presenter = PhonePeerPresenter()
        try await withLoopbackDevices([viewer, host]) {
            host.enableAutomaticCloudListening()
            defer { host.stopCloudListening() }
            viewer.connectUsingCloud()
            try await waitUntil({ viewer.browser.tabStore != nil }, timeout: .seconds(25))
            viewer.browser.receive(.permission(grant: UUID()))
            let registration = try XCTUnwrap(viewer.browserDataStoreIdentifier)
            let key = PeerPresentationPolicy.key(for: registration, browser: true)
            let scene = try XCTUnwrap(viewer.transport.webView.window?.windowScene)
            let window = try XCTUnwrap(viewer.transport.webView.window)
            window.makeKeyAndVisible()
            presenter.owningWindow = window
            let parent = try XCTUnwrap(scene.keyWindow?.rootViewController)
            let currentScreen = UIViewController()
            currentScreen.modalPresentationStyle = .fullScreen
            parent.present(currentScreen, animated: false)
            defer { presenter.dismiss(); currentScreen.dismiss(animated: false) }
            let content = PeerPresentation.browser("http://127.0.0.1:8080/demo")
            var claims = 0
            var receiptLog: [String] = []
            let observe = NotificationCenter.default.publisher(for: PeerPresentationRequest.received).sink { notification in
                guard let request = notification.object as? PeerPresentationRequest, request.model === viewer else { return }
                receiptLog.append("request current=\(request.current) foreground=\(scene.activationState.rawValue) window=\(viewer.transport.webView.window != nil)")
                presenter.present(request)
                if request.claimed { claims += 1 }
            }
            defer { observe.cancel() }
            viewer.cloudPreferences.set(PeerPresentationPolicy.deny.rawValue, forKey: key)
            viewer.files.receive(.present(id: UUID(), content: content))
            XCTAssertEqual(claims, 0)
            viewer.cloudPreferences.set(PeerPresentationPolicy.allow.rawValue, forKey: key)
            viewer.files.receive(.present(id: UUID(), content: content))
            try await waitUntil { currentScreen.presentedViewController?.viewIfLoaded?.window != nil }
            XCTAssertEqual(claims, 1)
            let shown = try XCTUnwrap(currentScreen.presentedViewController)
            @MainActor func containsBrowser(_ view: UIView) -> Bool {
                if view is WKWebView { return true }
                for child in view.subviews where containsBrowser(child) { return true }
                return false
            }
            try await waitUntil { containsBrowser(shown.view) && !shown.isBeingPresented && shown.transitionCoordinator == nil }
            let menu = UIViewController()
            menu.modalPresentationStyle = .popover
            menu.popoverPresentationController?.sourceView = shown.view
            menu.popoverPresentationController?.sourceRect = CGRect(x: 16, y: 16, width: 24, height: 24)
            shown.present(menu, animated: false)
            try await waitUntil { menu.viewIfLoaded?.window != nil }
            presenter.dismiss()
            try await waitUntil { currentScreen.presentedViewController == nil && currentScreen.view.window != nil }
            XCTAssertTrue(parent.presentedViewController === currentScreen)
            let folder = UUID()
            let previewID = UUID()
            let image = UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).pngData { context in
                UIColor.red.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
            }
            var previewState: PeerPresentationState?
            let replacementID = UUID()
            var replacementState: PeerPresentationState?
            host.transport.onFileTransferFrame = { frame in
                switch frame {
                case let .presentationResult(id, state) where id == previewID:
                    previewState = state
                case let .presentationResult(id, state) where id == replacementID:
                    replacementState = state
                case let .request(grant, _, id, request) where grant == folder:
                    receiptLog.append("file request " + String(describing: request))
                    let body: FileTransferResponse
                    switch request {
                    case .openRead(path: ["build.png"]): body = .opened(size: Int64(image.count))
                    case .read: body = .chunk(image)
                    case .finish: body = .ok
                    default: body = .failure("Unexpected file request")
                    }
                    Task { try await host.transport.sendFileFrame(.response(id: id, body: body)) }
                default: break
                }
            }
            try await host.transport.sendFileFrame(.permission(grant: folder, access: .readOnly, name: "Builds"))
            try await waitUntil { viewer.files.hasFolder(folder) }
            viewer.cloudPreferences.set(PeerPresentationPolicy.allow.rawValue,
                                        forKey: PeerPresentationPolicy.key(for: registration, browser: false))
            try await host.transport.sendFileFrame(.present(id: previewID, content: .preview(folder: folder, path: ["build.png"])))
            try await waitUntil { previewState != nil }
            guard previewState == .opened else {
                return XCTFail("Preview state \(String(describing: previewState)), claims \(claims), folder \(viewer.files.hasFolder(folder)), \(receiptLog)")
            }
            @MainActor func preview(in controller: UIViewController) -> QLPreviewController? {
                if let preview = controller as? QLPreviewController { return preview }
                for child in controller.children {
                    if let match = preview(in: child) { return match }
                }
                return nil
            }
            let displayed = try XCTUnwrap(currentScreen.presentedViewController)
            let quickLook = try XCTUnwrap(preview(in: displayed))
            let item = try XCTUnwrap(quickLook.dataSource?.previewController(quickLook, previewItemAt: 0))
            let url = try XCTUnwrap(item.previewItemURL)
            XCTAssertEqual(try Data(contentsOf: url), image)
            // A newer request takes over the same screen instead of being turned away.
            let claimsBefore = claims
            try await host.transport.sendFileFrame(.present(id: replacementID, content: .preview(folder: folder, path: ["build.png"])))
            try await waitUntil { replacementState != nil }
            XCTAssertEqual(replacementState, .opened)
            XCTAssertEqual(claims, claimsBefore + 1)
            XCTAssertTrue(currentScreen.presentedViewController === displayed)
            try await waitUntil {
                guard let shown = preview(in: displayed),
                      let next = shown.dataSource?.previewController(shown, previewItemAt: 0).previewItemURL else { return false }
                return next != url
            }
            presenter.dismiss()
            try await waitUntil { currentScreen.presentedViewController == nil && currentScreen.view.window != nil }

            let terminalScreen = UIHostingController(rootView:
                PhoneRegisteredTerminal(model: viewer, browser: viewer.browser, peerName: "Mac", onReturn: {})
                    .environmentObject(presenter))
            currentScreen.addChild(terminalScreen)
            terminalScreen.view.frame = CGRect(x: 0, y: 0, width: 660, height: 780)
            currentScreen.view.addSubview(terminalScreen.view)
            terminalScreen.didMove(toParent: currentScreen)
            try await waitUntil { terminalScreen.viewIfLoaded?.window != nil && containsBrowser(terminalScreen.view) }
            @MainActor func browserPage(in view: UIView) -> WKWebView? {
                if let web = view as? WKWebView, web.navigationDelegate is RemoteBrowserTab { return web }
                for child in view.subviews {
                    if let page = browserPage(in: child) { return page }
                }
                return nil
            }
            viewer.files.receive(.present(id: UUID(), content: content))
            try await waitUntil { browserPage(in: terminalScreen.view) != nil }
            let page = try XCTUnwrap(browserPage(in: terminalScreen.view))
            let browserRequest = try XCTUnwrap(presenter.terminalRequest)
            try await waitUntil { abs(page.bounds.width - 330) <= 2 }
            XCTAssertNil(terminalScreen.presentedViewController)
            terminalScreen.view.frame.size.width = 390
            try await waitUntil { abs(page.bounds.width - 390) <= 2 && page.window != nil }
            terminalScreen.view.frame.size.width = 660
            try await waitUntil { abs(page.bounds.width - 330) <= 2 && page.window != nil }
            presenter.closeTerminalRequest(browserRequest)
            try await waitUntil { browserPage(in: terminalScreen.view) == nil }
            viewer.files.receive(.present(id: UUID(), content: .preview(folder: folder, path: ["build.png"])))
            try await waitUntil { preview(in: terminalScreen) != nil }
            let inlinePreview = try XCTUnwrap(preview(in: terminalScreen))
            try await waitUntil { abs(inlinePreview.view.bounds.width - 330) <= 2 }
            let inlineItem = try XCTUnwrap(inlinePreview.dataSource?.previewController(inlinePreview, previewItemAt: 0))
            let inlineURL = try XCTUnwrap(inlineItem.previewItemURL)
            terminalScreen.view.frame.size.width = 390
            try await waitUntil {
                guard let controller = preview(in: terminalScreen), controller.view.window != nil else { return false }
                // Quick Look reserves the device's safe-area margins.
                return controller.view.bounds.width >= terminalScreen.view.bounds.width * 0.9
            }
            let compactPreview = try XCTUnwrap(preview(in: terminalScreen))
            XCTAssertEqual(compactPreview.dataSource?.previewController(compactPreview, previewItemAt: 0).previewItemURL, inlineURL)
            XCTAssertEqual(try Data(contentsOf: inlineURL), image)
            XCTAssertNil(terminalScreen.presentedViewController)
            // The terminal's pane also shows the newest request.
            viewer.files.receive(.present(id: UUID(), content: content))
            try await waitUntil { browserPage(in: terminalScreen.view) != nil && preview(in: terminalScreen) == nil }
            XCTAssertEqual(presenter.terminalRequest?.content, content)
            XCTAssertNil(terminalScreen.presentedViewController)
            presenter.closeTerminalRequest(try XCTUnwrap(presenter.terminalRequest))
            try await waitUntil { preview(in: terminalScreen) == nil && terminalScreen.view.window != nil }
            viewer.files.receive(.present(id: UUID(), content: content))
            try await waitUntil { browserPage(in: terminalScreen.view) != nil }
            viewer.browser.receive(.permission(grant: nil))
            try await waitUntil { presenter.terminalRequest == nil && browserPage(in: terminalScreen.view) == nil }
            XCTAssertTrue(containsBrowser(terminalScreen.view), "The terminal WebView stays mounted")
            await viewer.reset()
            await host.reset()
        }
    }

    func testPhoneBrowserReopensPinnedTabsInOrder() async throws {
        let (viewer, host) = try devices(using: TestCloudMailbox())
        let firstURL = try XCTUnwrap(URL(string: "https://example.invalid/first"))
        let secondURL = try XCTUnwrap(URL(string: "https://example.invalid/unpinned"))
        let thirdURL = try XCTUnwrap(URL(string: "https://example.invalid/third"))

        try await withLoopbackDevices([viewer, host]) {
            host.enableAutomaticCloudListening()
            defer { host.stopCloudListening() }
            viewer.connectUsingCloud()
            try await waitUntil({ viewer.browser.tabStore != nil }, timeout: .seconds(25))

            let store = try XCTUnwrap(viewer.browser.tabStore)
            store.save(BrowserTabSession(pages: [
                .init(url: firstURL, title: "First", pinned: true),
                .init(url: secondURL, title: "Previously saved without a pin"),
                .init(url: thirdURL, title: "Third", pinned: true)
            ], selectedIndex: 2))
            let browser = RemoteBrowserTabs(session: viewer.browser)
            defer { browser.stop() }
            XCTAssertEqual(browser.tabs.map(\.url), [firstURL, thirdURL])
            XCTAssertEqual(browser.selectedTab.url, thirdURL)

            let tab = browser.selectedTab
            browser.togglePinned(tab)
            XCTAssertFalse(tab.isPinned)
            XCTAssertTrue(browser.selectedTab === tab)
            XCTAssertEqual(store.read()?.pages.map(\.url), [firstURL])
            browser.togglePinned(tab)
            XCTAssertTrue(tab.isPinned)

            let blank = browser.addTab()
            browser.togglePinned(blank)
            XCTAssertFalse(blank.isPinned)
            XCTAssertEqual(browser.tabs.count, 3)
            browser.stop()

            let reopened = RemoteBrowserTabs(session: viewer.browser)
            defer { reopened.stop() }
            XCTAssertEqual(reopened.tabs.map(\.url), [firstURL, thirdURL])
            XCTAssertTrue(reopened.tabs.allSatisfy(\.isPinned))
            XCTAssertEqual(reopened.selectedTab.url, firstURL)
            reopened.togglePinned(try XCTUnwrap(reopened.tabs.last))
            reopened.togglePinned(reopened.selectedTab)
            XCTAssertNil(store.read())
            await viewer.reset()
            await host.reset()
        }
    }
    #endif

    #if os(iOS) && !targetEnvironment(simulator)
    /// Opt-in two-device regression. The specified, already-paired Mac must be on this iPhone's hotspot.
    func testRegisteredMacOnPhysicalPersonalHotspot() async throws {
        guard let target = ProcessInfo.processInfo.environment["JIKA_TEST_HOTSPOT_MAC"]?.uppercased(),
              target.utf8.count == 32, target.allSatisfy(\.isHexDigit) else {
            throw XCTSkip("Set JIKA_TEST_HOTSPOT_MAC to the registered test Mac's fingerprint.")
        }
        let (_, preferences) = try device()
        let mailbox = TestCloudMailbox()
        let phone = SessionModel(role: .phone, cloudStore: mailbox, cloudPreferences: preferences,
                                 pushRouteStore: TestPushRoutes())
        XCTAssertTrue(phone.registeredPeerFingerprints.contains(target))
        let home = OutgoingConnections(setup: phone)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.isHidden = false
        defer { window.isHidden = true }
        let lastEntry = DebugLogStore.shared.entries.last?.id ?? 0
        defer {
            let events = DebugLogStore.shared.entries.filter { $0.id > lastEntry && $0.line.contains(" direct.") }
            let attachment = XCTAttachment(string: events.map(\.line).joined(separator: "\n"))
            attachment.name = "Direct connection stages"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        XCTAssertTrue(home.availableLocalRoutes.contains(.hotspot))
        let link = try XCTUnwrap(home.connect(to: target))
        window.rootViewController?.view.addSubview(link.model.transport.webView)
        do {
            try await waitUntil({ [.connected, .ended].contains(link.model.phase) || link.model.cloudBusy }, timeout: .seconds(45))
            XCTAssertEqual(link.model.phase, .connected, link.model.error ?? "")
            XCTAssertEqual(link.model.localDirectRoute, .hotspot)
            XCTAssertTrue(mailbox.offers.isEmpty)
            if link.model.phase == .connected {
                // getStats and the peer's encrypted address report may follow the channel-open event.
                let deadline = ContinuousClock.now + .seconds(3)
                var sample = try await link.model.transport.connectionStatistics()
                while .now < deadline && sample.peerObservedLocalCandidate == nil {
                    try await Task.sleep(for: .milliseconds(200))
                    sample = try await link.model.transport.connectionStatistics()
                }
                XCTAssertTrue(sample.hasDirectUDPCandidatePair)
                let peer = try XCTUnwrap(sample.remoteDiagramIP ?? sample.remoteCandidate?.numericSignaledAddresses.first)
                XCTAssertEqual(LANInterfaceAddresses.routeSource(to: peer, port: try XCTUnwrap(sample.remoteCandidate?.port)), "172.20.10.1")
                let observed = sample.peerObservedLocalCandidate?.address == "172.20.10.1"
                if sample.peerObservedLocalCandidate != nil { XCTAssertTrue(observed) }
                let path = XCTAttachment(string: "UDP host pair; hotspot source confirmed by routing. Peer observed hotspot source: \(observed).")
                path.name = "Selected hotspot path"
                path.lifetime = .keepAlways
                add(path)
            }
        } catch {
            await home.disconnect(target)
            throw error
        }
        await home.disconnect(target)
    }
    #endif

    private func localHotspotFixture() throws -> HotspotICEAddresses {
        // Both WebKit peers run on this device; use its real IP and each peer's bound UDP port.
        let ips = LANInterfaceAddresses.current().shareableLAN
        let ip = try XCTUnwrap(ips.first(where: { !$0.contains(":") }) ?? ips.first)
        return try XCTUnwrap(HotspotICEAddresses(local: ip, peer: ip))
    }

    func testWebKitUDPPortCanAuthenticateLocalICECheckBeforeAnswer() async throws {
        let (phone, _) = try devices(using: TestCloudMailbox())
        let addresses = try localHotspotFixture()
        try await withLoopbackDevices([phone]) {
            let offer = try await phone.transport.createOffer(stunURL: nil, hotspotAddresses: addresses)
            let port = await LocalICEPortProof.verifiedPort(in: offer, address: addresses.local)
            XCTAssertNotNil(port)
            let wrongPassword = offer.replacingOccurrences(of: "a=ice-pwd:", with: "a=ice-pwd:incorrect")
            let unauthenticated = await LocalICEPortProof.verifiedPort(in: wrongPassword, address: addresses.local)
            XCTAssertNil(unauthenticated)
            await phone.reset()
        }
    }

    func testGatewayCanProveBothWebKitSocketsWhileOrdinaryICEIsChecking() async throws {
        let (phone, mac) = try devices(using: TestCloudMailbox())
        let addresses = try localHotspotFixture()
        let stun = try LoopbackSTUN()
        defer { stun.stop() }
        // Let both real peers install the other description but send connectivity
        // checks only to the loopback STUN fixture, which has neither peer's ICE keys.
        let port = try XCTUnwrap(stun.url.split(separator: ":").last)
        func ordinaryChecks(_ sdp: String) -> String {
            sdp.components(separatedBy: "\r\n").compactMap { line in
                if line.hasPrefix("a=x-jika-gateway-") || line.hasPrefix("a=x-jika-stun-port-varies:") { return nil }
                if line.hasPrefix("a=candidate:") { return "a=candidate:1 1 udp 2130706431 127.0.0.1 \(port) typ host" }
                return line
            }.joined(separator: "\r\n")
        }
        try await withLoopbackDevices([phone, mac]) {
            let offer = try await phone.transport.createOffer(stunURL: stun.url)
            let answer = try await mac.transport.createAnswer(sdp: ordinaryChecks(offer), stunURL: stun.url)
            try await phone.transport.acceptAnswer(sdp: ordinaryChecks(answer))
            for sdp in [offer, answer] {
                let port = await LocalICEPortProof.verifiedPort(in: sdp, address: addresses.local, includeRelatedPorts: true)
                XCTAssertNotNil(port)
            }
            await phone.reset()
            await mac.reset()
        }
    }


    #if DEBUG
    func testUnreachablePrivateServerPrefersICloudAndOnlyUsesPushWhenNeeded() async throws {
        try await exerciseUnreachableServer(push: true, cloud: true, expected: .cloud)
        try await exerciseUnreachableServer(push: true, cloud: false, expected: .push)
        try await exerciseUnreachableServer(push: false, cloud: true, expected: .cloud)
        try await exerciseUnreachableServer(push: true, cloud: true, expected: .cloud, staleToken: true)
        try await exerciseUnreachableServer(push: true, cloud: true, expected: .push, sameAccount: false)
    }

    func testUnreachableServerStaysOnSelectedRouteWithoutEligibleAppleServices() async throws {
        try await exerciseUnreachableServer(push: false, cloud: false, expected: nil)
        try await exerciseUnreachableServer(push: true, cloud: true, expected: nil,
                                            staleToken: true, sameAccount: false)
    }

    private func exerciseUnreachableServer(push: Bool, cloud useCloud: Bool,
                                           expected: SessionModel.OutgoingSignalingMethod?,
                                           staleToken: Bool = false, sameAccount: Bool = true) async throws {
        let (client, preferences) = try device(), (host, _) = try device()
        let routes = TestPushRoutes(), cloud = TestCloudMailbox()
        try registerBilateral(client, with: host, clientRoutes: routes, hostRoutes: TestPushRoutes())
        ConnectionRoute.signaling.setEnabled(true, in: preferences)
        ConnectionRoute.icloud.setEnabled(useCloud, in: preferences)
        ConnectionRoute.apns.setEnabled(push, in: preferences)
        preferences.set(true, forKey: "connection.preferPush") // Saved by an older version.
        var pushes = 0
        let phone = SessionModel(role: .phone, identityProvider: { client }, cloudStore: cloud,
                                 cloudPreferences: preferences, pushRouteStore: routes,
                                 sendPush: { _, _, _, _ in pushes += 1 })
        if push { phone.updatePushDeviceToken(Data(repeating: staleToken ? 9 : 1, count: 32)) }
        if sameAccount { phone.personalDevices = [PersonalDevice(id: host.fingerprint, name: "Host", kind: .mac)] }
        let endpoint = try SignalingServer.endpoint("ws://127.0.0.1:1/v1/signal")
        let card = try SignalingCard(identity: host, endpoint: endpoint, key: .init())
        try phone.saveCustomExchangeServer(endpoint)
        try phone.saveSignalDestination(code: card.encode(by: host))
        XCTAssertEqual(phone.preferredOutgoingSignaling(for: host.fingerprint), .signaling)
        XCTAssertEqual(phone.preferredAppleRoute(for: host.fingerprint), expected)
        var attempts = [LocalDirectRoute]()
        let home = OutgoingConnections(setup: phone, localDiscovery: .init(availableRoutes: { [.hotspot] },
            connect: { _, route in attempts.append(route); return false }))
        try await withLoopbackDevices([phone]) {
            let link = try XCTUnwrap(home.connect(to: host.fingerprint))
            try XCTUnwrap(phone.transport.webView.superview).addSubview(link.model.transport.webView)
            XCTAssertTrue(home.connect(to: link.id)?.model === link.model)
            try await waitUntil({ link.model.phase == .ended || pushes > 0 || !cloud.offers.isEmpty }, timeout: .seconds(15))
            XCTAssertEqual(attempts, [.hotspot])
            XCTAssertEqual(pushes, expected == .push ? 1 : 0)
            XCTAssertEqual(cloud.offers.count, expected == .cloud ? 1 : 0)
            if let expected {
                let progress = try XCTUnwrap(link.model.connectionProgress)
                XCTAssertEqual(progress.method, expected)
                XCTAssertEqual(progress.fallbackFrom, .hotspot)
                XCTAssertTrue(progress.afterMissingServerReceipt)
                XCTAssertTrue(progress.fallbackCaption?.contains(L("signal.settings.title")) == true)
                XCTAssertNil(link.model.error)
            } else {
                XCTAssertEqual(link.model.phase, .ended)
                XCTAssertNotNil(link.model.error)
            }
            if expected != .cloud { XCTAssertTrue(cloud.fetchedPairs.isEmpty) }
            XCTAssertTrue(cloud.answers.isEmpty)
            XCTAssertEqual(phone.signalEndpoint(for: link.id), endpoint)
            await home.disconnect(link.id)
        }
        try phone.removeSignalDestination(host.fingerprint)
        XCTAssertFalse(phone.signalBook.usesOfficial)
        try phone.selectExchangeServer(.jika)
        XCTAssertEqual(phone.preferredOutgoingSignaling(for: host.fingerprint), .signaling)
        try phone.selectExchangeServer(.custom)
        if let expected { XCTAssertEqual(phone.preferredOutgoingSignaling(for: host.fingerprint), expected) }
    }
    #endif

    #if os(macOS) && DEBUG
    // The default tests never call a public service. Set the test-runner variable
    // to "development" for an explicit test against the separate dev deployment.
    func testRegisteredSignalingFromPhoneWithoutPushOrCloud() async throws {
        try await exerciseSignalingServer(role: .phone)
    }

    func testRegisteredSignalingFromAnotherMacWithoutPushOrCloud() async throws {
        try await exerciseSignalingServer(role: .mac)
    }

    func testServerReceptionRequiresAnIncomingRegistration() async throws {
        let (local, preferences) = try device(), (other, _) = try device()
        let routes = TestPushRoutes()
        ConnectionRoute.signaling.setEnabled(true, in: preferences)
        let receiver = SessionModel(role: .mac, identityProvider: { local }, cloudStore: TestCloudMailbox(),
                                    cloudPreferences: preferences, pushRouteStore: routes)
        let home = OutgoingConnections(setup: receiver, localDiscovery: nil)
        defer { withExtendedLifetime(home) {} }
        let endpoint = try SignalingServer.endpoint("ws://127.0.0.1:1/v1/signal")
        receiver.enableConcurrentRegisteredReception()
        try receiver.saveCustomExchangeServer(endpoint)
        XCTAssertEqual(receiver.signalStatus, .noPeers)
        try registerBilateral(local, with: other, clientRoutes: routes, hostRoutes: TestPushRoutes())
        receiver.loadIdentity()
        XCTAssertEqual(receiver.signalStatus, .noPeers)
        try routes.remove(for: other.fingerprint)
        receiver.refreshSignalReception()
        try await waitUntil { receiver.signalStatus == .connecting || receiver.signalStatus == .retrying }
        let error = await receiver.unregisterDevice(other.fingerprint)
        XCTAssertNil(error)
        XCTAssertEqual(receiver.signalStatus, .noPeers)
        XCTAssertEqual(receiver.signalBook.host?.endpoint, endpoint)
        ConnectionRoute.signaling.setEnabled(false, in: preferences)
        XCTAssertEqual(receiver.signalStatus, .off)
        XCTAssertNil(receiver.signalBook.host)
        ConnectionRoute.signaling.setEnabled(true, in: preferences)
        XCTAssertEqual(receiver.signalStatus, .noPeers)
        XCTAssertEqual(receiver.signalBook.receiver?.endpoint, endpoint)
    }

    func testPrivateHandshakeBeforePairingWithoutAppleServices() async throws {
        try await exerciseHandshake(backend: "node", role: .phone)
    }

    func testMacHandshakeOverOriginalServer() async throws {
        try await exerciseHandshake(backend: "node-v1", role: .mac)
    }

    func testPrivateWorkerHandshake() async throws {
        try await exerciseHandshake(backend: "cloudflare", role: .phone)
    }

    private func startPairingFixture(host: SessionModel, backend: String, others: [SessionModel] = []) throws -> (URL, () -> Void) {
        let service = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("jika-signaling")
        let nodes = ["/opt/homebrew/opt/node@24/bin/node", "/opt/homebrew/bin/node", "/usr/local/bin/node"]
        guard let node = nodes.first(where: FileManager.default.isExecutableFile(atPath:)),
              FileManager.default.fileExists(atPath: service.appendingPathComponent("node_modules/miniflare").path) else {
            throw XCTSkip("The local server requires npm ci and Node.js 24.")
        }
        let port = Int.random(in: 49152...65000)
        let endpoint = try SignalingServer.endpoint("ws://127.0.0.1:\(port)")
        let receivers = [host] + others
        let room = try receivers.map { try $0.signalHostCard(for: endpoint).card.room }.joined(separator: ",")
        let process = Process(), input = Pipe(), output = Pipe()
        process.currentDirectoryURL = service
        process.executableURL = URL(fileURLWithPath: node)
        process.arguments = ["test/loopback.js", backend, room, String(port)]
        process.environment = ["PATH": "/usr/bin:/bin", "TMPDIR": NSTemporaryDirectory(), "HOME": NSHomeDirectory()]
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        let url = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard url == endpoint.absoluteString else {
            if process.isRunning { process.terminate() }
            throw URLError(.cannotConnectToHost)
        }
        return (endpoint, {
            for receiver in receivers { receiver.stopSignalReception() }
            try? input.fileHandleForWriting.close()
            if process.isRunning { process.waitUntilExit() }
        })
    }

    func testOneInvitationCanOnlyBeClaimedOnceAcrossPushAndExchange() async throws {
        try await exerciseJointClaim(.qr, exchangeFirst: false)
        try await exerciseJointClaim(.qr, exchangeFirst: true)
    }

    func testUniversalInvitationCodeWithExchangeDisabledRequiresBothApprovals() async throws {
        try await exerciseJointClaim(.code, exchangeFirst: false)
        try await exerciseJointClaim(.qr, exchangeFirst: false, pasteQR: true)
    }

    private func exerciseJointClaim(_ method: KeyRegistrationMethod, exchangeFirst: Bool, pasteQR: Bool = false) async throws {
        let (owner, hostPrefs) = try device(defaultRoutes: true)
        let (caller, prefs) = try device(), (other, _) = try device()
        for p in [prefs, hostPrefs] { ConnectionRoute.icloud.setEnabled(false, in: p) }
        let mailbox = TestCloudMailbox()
        weak var destination: SessionModel?
        weak var recipient: SessionModel?
        var delivered: KeyExchangeNotice?
        var noticeTask: Task<Void, Never>?
        var channel: RegistrationTestSocket?
        let deliver: @MainActor (URLRequest) throws -> Void = { request in
            let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
            let notice = try XCTUnwrap(KeyExchangeNotice(userInfo: ["x": XCTUnwrap(wire["proof"]), "frame": XCTUnwrap(wire["frame"])]))
            let target = try XCTUnwrap(destination)
            delivered = notice
            noticeTask = Task { await target.receiveRegistrationNotice(notice) }
        }
        let open: SessionModel.OpenRegistration = { ticket, notice, _ in
            if notice != nil { return try XCTUnwrap(channel) }
            let attempt = UUID()
            let (a, sendA) = AsyncStream<String>.makeStream()
            let (b, sendB) = AsyncStream<String>.makeStream()
            channel = RegistrationTestSocket(attempt, inbound: a, outbound: sendB)
            try deliver(KeyExchangeBridge.request(invite: ticket, attempt: attempt, op: "channel-offer", identity: nil, frame: "YWJj"))
            return RegistrationTestSocket(attempt, inbound: b, outbound: sendA)
        }
        var replies = 0
        let host = SessionModel(role: .mac, identityProvider: { owner }, cloudStore: mailbox, cloudPreferences: hostPrefs,
            pushRouteStore: TestPushRoutes(), openRegistration: open, sendRegistrationPush: { request in
                let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
                let signed = try XCTUnwrap(wire["request"] as? [String: String])
                let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: APNSGateway.decodeBase64URL(
                    XCTUnwrap(signed["body"]))) as? [String: Any])
                let accepted = await recipient?.receiveBilateralRegistration(["kind": try XCTUnwrap(fields["kind"]),
                    "session": try XCTUnwrap(fields["session"]), "s": try XCTUnwrap(fields["signal"])])
                XCTAssertEqual(accepted, true)
                replies += 1
            })
        let phone = SessionModel(role: .phone, identityProvider: { caller }, cloudStore: mailbox, cloudPreferences: prefs,
            pushRouteStore: TestPushRoutes(), openRegistration: open, sendRegistrationPush: { request in try deliver(request) })
        recipient = phone
        destination = host
        let (url, stop) = try startPairingFixture(host: host, backend: "node")
        defer { noticeTask?.cancel(); channel?.close(); phone.cancelKeyRegistration(); host.cancelKeyRegistration(); stop() }
        host.enableConcurrentRegisteredReception()
        try host.saveCustomExchangeServer(url)
        host.updatePushDeviceToken(Data(repeating: 3, count: 32))
        phone.updatePushDeviceToken(Data(repeating: 5, count: 32))
        let session = try host.issueHandshake(method: method)
        defer { session.cancel() }
        try await waitUntil { session.state == .inviting }
        let invitation = session.invitation
        let hello = try invitation.seal(.hello, proof: invitation.request(by: other), by: other)
        var challenge: String?
        if exchangeFirst { challenge = try await session.answer(hello) }
        let task = Task {
            if method == .code || pasteQR { return await phone.joinMacRegistrationCode(invitation.code) }
            return await phone.joinMacRegistrationQR(invitation.code)
        }
        defer { task.cancel() }
        try await waitUntil { delivered != nil && phone.registrationFingerprintCheck != nil }
        let notice = try XCTUnwrap(delivered)
        XCTAssertNil(phone.handshakeRegistration)
        XCTAssertTrue(host.registeredPeerFingerprints.isEmpty)
        XCTAssertTrue(phone.registeredPeerFingerprints.isEmpty)
        XCTAssertTrue(mailbox.fetchedPairs.isEmpty && mailbox.offers.isEmpty)
        if exchangeFirst {
            await noticeTask?.value
            XCTAssertTrue(host.handshakeRegistration === session)
            XCTAssertNil(host.registrationFingerprintCheck)
            let proof = try invitation.open(XCTUnwrap(challenge), by: other, fromHost: true).proof
            session.confirm()
            let receipt = try await session.answer(invitation.seal(.confirm, proof: proof, by: other))
            session.didSend(receipt)
            phone.cancelKeyRegistration()
            let accepted = await task.value
            XCTAssertFalse(accepted)
            await host.receiveRegistrationNotice(notice)
            XCTAssertEqual(replies, 0)
            XCTAssertEqual(host.registeredPeerFingerprints, [other.fingerprint])
        } else {
            try await waitUntil { host.registrationFingerprintCheck != nil }
            XCTAssertEqual(session.state, .handedToPush)
            XCTAssertNil(host.handshakeRegistration)
            do { _ = try await session.answer(hello); XCTFail("Exchange accepted an APNs claim") }
            catch { XCTAssertEqual(error as? HandshakeIssue, .cancelled) }
            let hostApproval = try XCTUnwrap(host.registrationFingerprintCheck)
            let clientApproval = try XCTUnwrap(phone.registrationFingerprintCheck)
            XCTAssertTrue(hostApproval.comparisonCode == clientApproval.comparisonCode)
            phone.confirmRegistrationFingerprint(clientApproval.id)
            XCTAssertTrue(host.registeredPeerFingerprints.isEmpty)
            host.confirmRegistrationFingerprint(hostApproval.id)
            try await waitUntil { !host.registrationBusy && !phone.registrationBusy }
            let accepted = await task.value
            XCTAssertTrue(accepted, phone.registrationError ?? "")
            XCTAssertTrue(host.registrationComplete, host.registrationError ?? "")
            XCTAssertEqual(replies, method == .qr ? 1 : 0)
            XCTAssertEqual(host.registeredPeerFingerprints, [caller.fingerprint])
            XCTAssertEqual(phone.registeredPeerFingerprints, [owner.fingerprint])
            XCTAssertEqual(phone.preferredAppleRoute(for: owner.fingerprint), .push)
            do { _ = try await session.answer(hello); XCTFail("Used invitation accepted another device") }
            catch { XCTAssertEqual(error as? HandshakeIssue, .cancelled) }
        }
    }

    func testAutomaticPushKeepsBothCloudMacsAndReceiverPermissions() async throws {
        let mailbox = TestCloudMailbox(sharesAppleAccount: true)
        let (viewer, host) = try devices(using: mailbox, initiatorRole: .mac)
        let viewerID = try XCTUnwrap(viewer.mcpRegistration(for: host.ownFingerprint))
        let hostID = try XCTUnwrap(host.mcpRegistration(for: viewer.ownFingerprint))
        let permissions = host.receiverServices(for: viewer.ownFingerprint)
        let other = try device()
        try host.savePairingCode(other.0.pairingCode)
        XCTAssertFalse(host.hasIncomingOnlyRegistration(for: viewer.ownFingerprint))
        try await withLoopbackDevices([viewer, host]) {
            host.enableAutomaticCloudListening()
            defer { host.stopCloudListening() }
            viewer.connectUsingCloud()
            try await waitUntil({ viewer.terminalChannelReady && host.terminalChannelReady }, timeout: .seconds(15))
            XCTAssertEqual(host.registeredConnectionRoute, .icloud)
            XCTAssertFalse(host.allowRemoteTerminal)
            XCTAssertFalse(viewer.canConnectUsingPush(to: host.ownFingerprint))
            host.updatePushDeviceToken(Data(repeating: 3, count: 32))
            viewer.updatePushDeviceToken(Data(repeating: 4, count: 32))
            try await waitUntil { viewer.routeState(.apns, for: host.ownFingerprint) == .configured }
            XCTAssertEqual(host.routeState(.apns, for: viewer.ownFingerprint, incoming: true), .configured)
            XCTAssertEqual(host.routeState(.apns, for: other.0.fingerprint, incoming: true), .notSetUp)
            XCTAssertFalse(host.hasIncomingOnlyRegistration(for: viewer.ownFingerprint))
            XCTAssertFalse(host.canConnectUsingPush(to: viewer.ownFingerprint))
            XCTAssertTrue(host.canInitiateConnection(to: viewer.ownFingerprint))
            XCTAssertEqual(host.receiverServices(for: viewer.ownFingerprint), permissions)
            XCTAssertFalse(host.allowRemoteTerminal)
            XCTAssertEqual(viewer.mcpRegistration(for: host.ownFingerprint), viewerID)
            XCTAssertEqual(host.mcpRegistration(for: viewer.ownFingerprint), hostID)
            await viewer.reset()
            await host.reset()
        }
        ConnectionRoute.signaling.setEnabled(true, in: host.cloudPreferences)
        host.connectionRoutesDidChange()
        XCTAssertTrue(host.canConnectUsingServer(to: viewer.ownFingerprint))
    }

    func testOldICloudWithdrawalCannotRemoveNewExchangePairingWhenChangingRoutes() async throws {
        let (mac, prefs) = try device(defaultRoutes: true), (phone, phonePrefs) = try device(defaultRoutes: true)
        for ud in [prefs, phonePrefs] {
            ConnectionRoute.icloud.setEnabled(false, in: ud)
            ConnectionRoute.apns.setEnabled(false, in: ud)
        }
        let host = SessionModel(role: .mac, identityProvider: { mac }, cloudStore: TestCloudMailbox(),
                                cloudPreferences: prefs, pushRouteStore: TestPushRoutes())
        let client = SessionModel(role: .phone, identityProvider: { phone }, cloudStore: TestCloudMailbox(),
                                  cloudPreferences: phonePrefs, pushRouteStore: TestPushRoutes())
        let home = OutgoingConnections(setup: client, localDiscovery: nil)
        try host.savePairingCode(phone.pairingCode)
        try client.savePairingCode(mac.pairingCode)
        _ = await host.unregisterDevice(phone.fingerprint)
        _ = await client.unregisterDevice(mac.fingerprint)
        let old = try XCTUnwrap(host.personalPairingRevocations[phone.fingerprint])
        let (url, stop) = try startPairingFixture(host: host, backend: "node")
        defer { stop() }
        host.enableConcurrentRegisteredReception()
        try host.saveCustomExchangeServer(url)
        let invite = try host.issueHandshake()
        defer { invite.cancel() }
        try await waitUntil { invite.state == .inviting }
        let join = try client.joinHandshake(invite.invitation.code, reviewedEndpoint: url)
        defer { join.cancel() }
        try await waitUntil { if case .comparing = join.state { return true }; return false }
        invite.confirm()
        join.confirm()
        try await waitUntil { invite.state == .complete && join.state == .complete }
        let registration = try XCTUnwrap(client.mcpRegistration(for: mac.fingerprint))
        XCTAssertNil(try host.personalPairingRevocations[phone.fingerprint])
        XCTAssertNil(try client.personalPairingRevocations[mac.fingerprint])
        ConnectionRoute.icloud.setEnabled(true, in: phonePrefs)
        client.personalDevices = [PersonalDevice(id: mac.fingerprint, name: "Mac", kind: .mac,
                                                 revokedPairings: [phone.fingerprint: old])]
        await client.applyPersonalRevocation(old, from: mac.fingerprint)
        ConnectionRoute.signaling.setEnabled(false, in: phonePrefs)
        XCTAssertEqual(home.targets.filter(\.registered).map(\.id), [mac.fingerprint])
        ConnectionRoute.icloud.setEnabled(false, in: phonePrefs)
        XCTAssertEqual(home.targets.filter(\.registered).map(\.id), [mac.fingerprint])
        XCTAssertFalse(home.canConnect(to: mac.fingerprint))
        ConnectionRoute.signaling.setEnabled(true, in: phonePrefs)
        XCTAssertEqual(client.mcpRegistration(for: mac.fingerprint), registration)
        XCTAssertEqual(client.signalEndpoint(for: mac.fingerprint), url)
        XCTAssertTrue(home.canConnect(to: mac.fingerprint))

        _ = await host.unregisterDevice(phone.fingerprint)
        let current = try XCTUnwrap(host.personalPairingRevocations[phone.fingerprint])
        XCTAssertNotEqual(current, old)
        await client.applyPersonalRevocation(current, from: mac.fingerprint)
        XCTAssertTrue(home.targets.isEmpty)
        XCTAssertNil(client.mcpRegistration(for: mac.fingerprint))
    }

    func testReconfirmingSamePairAddsAndRefreshesPushWithoutChangingAccessOrServer() async throws {
        let (mac, prefs) = try device(defaultRoutes: true), (phone, phonePrefs) = try device(defaultRoutes: true)
        let macRoutes = TestPushRoutes(), phoneRoutes = TestPushRoutes()
        for ud in [prefs, phonePrefs] { ConnectionRoute.icloud.setEnabled(false, in: ud) }
        let host = SessionModel(role: .mac, identityProvider: { mac }, cloudStore: TestCloudMailbox(),
            cloudPreferences: prefs, pushRouteStore: macRoutes, sendRegistrationPush: { _ in XCTFail("Unexpected push") })
        let phoneModel = SessionModel(role: .phone, identityProvider: { phone }, cloudStore: TestCloudMailbox(),
            cloudPreferences: phonePrefs, pushRouteStore: phoneRoutes, sendRegistrationPush: { _ in XCTFail("Unexpected push") })
        let (url, stop) = try startPairingFixture(host: host, backend: "node")
        defer { stop() }
        host.enableConcurrentRegisteredReception()
        try host.saveCustomExchangeServer(url)
        func approveInvitation(push: Bool) async throws {
            let invite = try host.issueHandshake()
            defer { invite.cancel() }
            try await waitUntil { invite.state == .inviting }
            let join = try phoneModel.joinHandshake(invite.invitation.code, reviewedEndpoint: url)
            defer { join.cancel() }
            try await waitUntil { if case .comparing = join.state { return true }; return false }
            XCTAssertEqual(join.state, invite.state)
            XCTAssertEqual(invite.setsUpPush, push)
            join.confirm()
            invite.confirm()
            try await waitUntil { invite.state == .complete && join.state == .complete }
        }
        try await approveInvitation(push: false)
        XCTAssertNil(phoneModel.preferredAppleRoute(for: mac.fingerprint))
        let macID = try XCTUnwrap(mac.browserDataStoreIdentifier(for: phone.fingerprint))
        let phoneID = try XCTUnwrap(phone.browserDataStoreIdentifier(for: mac.fingerprint))
        let originalBook = try SignalingBook.load(phone)
        let selected = try XCTUnwrap(originalBook.activeCard(for: mac.fingerprint))
        XCTAssertTrue(selected.invitationOverride == true)
        XCTAssertTrue(host.hasIncomingOnlyRegistration(for: phone.fingerprint))
        let listed = host.deviceListPeople.flatMap(\.devices).map(\.id)
        for index in [UInt8(1), 2] {
            let macToken = Data(repeating: 0x10 + index, count: 32)
            let phoneToken = Data(repeating: 0x20 + index, count: 32)
            host.updatePushDeviceToken(macToken)
            phoneModel.updatePushDeviceToken(phoneToken)
            XCTAssertNil(phoneModel.preferredAppleRoute(for: mac.fingerprint))
            try await approveInvitation(push: true)
            XCTAssertEqual(phoneModel.preferredAppleRoute(for: mac.fingerprint), .push)
            XCTAssertNil(host.preferredAppleRoute(for: phone.fingerprint))
            let incoming = try XCTUnwrap(macRoutes.route(for: phone.fingerprint, direction: .incoming))
            let outgoing = try XCTUnwrap(phoneRoutes.route(for: mac.fingerprint, direction: .outgoing))
            XCTAssertTrue(incoming.matchesLocal(token: APNSGateway.hexToken(macToken), environment: "sandbox"))
            XCTAssertTrue(outgoing.matchesLocal(token: APNSGateway.hexToken(phoneToken), environment: "sandbox"))
            XCTAssertEqual(mac.browserDataStoreIdentifier(for: phone.fingerprint), macID)
            XCTAssertEqual(phone.browserDataStoreIdentifier(for: mac.fingerprint), phoneID)
            XCTAssertEqual(try SignalingBook.load(phone), originalBook)
            XCTAssertTrue(host.hasIncomingOnlyRegistration(for: phone.fingerprint))
            XCTAssertEqual(host.deviceListPeople.flatMap(\.devices).map(\.id), listed)
            XCTAssertFalse(host.deviceListPeople.flatMap(\.devices).contains { $0.groupTerminalAllowed == true })
        }
        let different = try HandshakeInvite.issue(identity: mac, card: SignalingCard(identity: mac, endpoint: url, key: .init()),
                                                    push: host.registrationPushDestination)
        XCTAssertThrowsError(try phoneModel.previewHandshake(different.code, reviewDifferentServer: true))
        let reversed = try HandshakeInvite.issue(identity: phone, card: SignalingCard(identity: phone, endpoint: url, key: .init()),
                                                   push: host.registrationPushDestination)
        XCTAssertThrowsError(try host.previewHandshake(reversed.code, reviewDifferentServer: true))

        // Removing a peer mid-comparison must not let a pending grant recover trust.
        let invite = try host.issueHandshake()
        defer { invite.cancel() }
        try await waitUntil { invite.state == .inviting }
        let join = try phoneModel.joinHandshake(invite.invitation.code, reviewedEndpoint: url)
        defer { join.cancel() }
        try await waitUntil { if case .comparing = join.state { return true }; return false }
        try mac.forgetPeer(phone.fingerprint, announceToAccount: false)
        try macRoutes.remove(for: phone.fingerprint)
        join.confirm()
        invite.confirm()
        try await waitUntil { if case .failed = invite.state { return true }; return false }
        XCTAssertNil(mac.browserDataStoreIdentifier(for: phone.fingerprint))
        XCTAssertNil(try macRoutes.route(for: phone.fingerprint, direction: .incoming))
    }

    func testJointInvitationRequiresBothApprovalsAndAnUnchangedPushDestination() async throws {
        let (mac, prefs) = try device(defaultRoutes: true), (phone, _) = try device()
        ConnectionRoute.icloud.setEnabled(false, in: prefs)
        let routes = TestPushRoutes()
        let host = SessionModel(role: .mac, identityProvider: { mac }, cloudStore: TestCloudMailbox(),
                                cloudPreferences: prefs, pushRouteStore: routes,
                                sendRegistrationPush: { _ in XCTFail("Unexpected push") })
        let (endpoint, stop) = try startPairingFixture(host: host, backend: "node")
        defer { host.handshakeRegistration?.cancel(); stop() }
        try host.saveCustomExchangeServer(endpoint)
        host.enableConcurrentRegisteredReception()
        let noToken = try host.issueHandshake()
        try await waitUntil { noToken.state == .inviting }
        XCTAssertNil(noToken.invitation.push)
        host.updatePushDeviceToken(Data(repeating: 0x11, count: 32))
        XCTAssertTrue(host.handshakeRegistration === noToken)
        XCTAssertNil(noToken.invitation.push, "An issued invitation must never change silently")
        noToken.cancel()
        for change in ["rotate", "lost", "off"] {
            host.updatePushDeviceToken(Data(repeating: 0x11, count: 32))
            let invite = try host.issueHandshake()
            try await waitUntil { invite.state == .inviting }
            let ticket = invite.invitation
            let hello = try ticket.seal(.hello, proof: ticket.request(by: phone, wantsPush: true), by: phone)
            let response = try await invite.answer(hello)
            let challenge = try ticket.open(response, by: phone, fromHost: true)
            XCTAssertNil(challenge.grant)
            let grant = try APNSGateway.registrationGrant(identity: phone, peerCode: mac.pairingCode,
                                                          local: ("abcd", "sandbox", APNSGateway.phoneTopic), repliesOnly: true)
            let premature = try ticket.seal(.confirm, proof: challenge.proof, by: phone, grant: grant)
            do {
                _ = try await invite.answer(premature)
                XCTFail("A grant arrived before consent")
            } catch { XCTAssertEqual(error as? HandshakeIssue, .invalid) }
            XCTAssertTrue(host.registeredPeerFingerprints.isEmpty)
            invite.confirm()
            let approval = try ticket.seal(.confirm, proof: challenge.proof, by: phone)
            let ready = try await invite.answer(approval)
            let permission = try ticket.open(ready, by: phone, fromHost: true)
            XCTAssertEqual(permission.step, .readyForPush)
            XCTAssertNil(permission.grant)
            XCTAssertNil(try routes.route(for: phone.fingerprint, direction: .incoming))
            switch change {
            case "rotate": host.updatePushDeviceToken(Data(repeating: 0x33, count: 32))
            case "lost": host.reportPushRegistrationFailure(APNSGatewayError.invalidToken)
            default:
                ConnectionRoute.apns.setEnabled(false, in: prefs)
                host.connectionRoutesDidChange()
            }
            XCTAssertNil(host.handshakeRegistration)
            do {
                _ = try await invite.answer(premature)
                XCTFail("A changed notification destination was accepted")
            } catch { XCTAssertEqual(error as? HandshakeIssue, .cancelled) }
            XCTAssertTrue(host.registeredPeerFingerprints.isEmpty)
            XCTAssertNil(try routes.route(for: phone.fingerprint, direction: .incoming))
        }
    }

    func testJointInvitationUsesPrivateWorkerAndEstablishesAppleFallback() async throws {
        try await exerciseJointInvitation(role: .phone, hostPush: true, clientPush: true)
    }

    func testJointInvitationFromMacToMacOnlyAuthorizesTheChosenDirection() async throws {
        try await exerciseJointInvitation(role: .mac, hostPush: true, clientPush: true)
    }

    func testJointInvitationDoesNotSetUpNotificationsWhenEitherSideOptsOut() async throws {
        try await exerciseJointInvitation(role: .phone, hostPush: true, clientPush: false)
        try await exerciseJointInvitation(role: .phone, hostPush: false, clientPush: true)
    }

    func testPushIsAddedOnNextConnectionAfterRegisteringWithDuoPushOff() async throws {
        try await exerciseJointInvitation(role: .phone, hostPush: true, clientPush: false, exerciseLiveSetup: true)
    }

    func testMacHostEnablesPushDuringAnExistingConnection() async throws {
        try await exerciseJointInvitation(role: .mac, hostPush: false, clientPush: true, exerciseLiveSetup: true)
    }

    private func exerciseJointInvitation(role: SessionModel.Role, hostPush: Bool, clientPush: Bool,
                                         exerciseLiveSetup: Bool = false) async throws {
        let (owner, hostPrefs) = try device(defaultRoutes: true)
        let (caller, clientPrefs) = try device(defaultRoutes: true)
        let hostRoutes = TestPushRoutes(), clientRoutes = TestPushRoutes()
        let mailbox = TestCloudMailbox()
        mailbox.check = { XCTFail("Unexpected iCloud access") }
        for (prefs, enabled) in [(hostPrefs, hostPush), (clientPrefs, clientPush)] {
            ConnectionRoute.icloud.setEnabled(false, in: prefs)
            ConnectionRoute.apns.setEnabled(enabled, in: prefs)
        }
        weak var receiver: OutgoingConnections?
        var sends = 0
        let host = SessionModel(role: .mac, identityProvider: { owner }, cloudStore: mailbox, cloudPreferences: hostPrefs,
            pushRouteStore: hostRoutes, sendAnswer: { signal, id, expiry, route, key in
                _ = try APNSGateway.bilateralReplyRequest(signal, session: id, expires: expiry, route: route, identity: key)
                let accepted = await receiver?.receivePushNotification(["kind": "answer", "session": id.uuidString.lowercased(), "s": signal])
                XCTAssertEqual(accepted, true)
            }, sendRegistrationPush: { _ in XCTFail("A handshake must not issue any APNs requests") })
        let directory = InMemoryPersonalDirectory()
        let client = SessionModel(role: role, identityProvider: { caller }, cloudStore: mailbox, cloudPreferences: clientPrefs,
            personalDirectoryFactory: { directory }, pushRouteStore: clientRoutes, sendPush: { signal, expiry, route, key in
                _ = try APNSGateway.pushRequest(signal, expires: expiry, route: route, identity: key)
                sends += 1
                let accepted = await host.receivePushSignal(signal)
                XCTAssertTrue(accepted)
            }, sendRegistrationPush: { _ in XCTFail("A handshake must not issue any APNs requests") })
        let home = OutgoingConnections(setup: client, localDiscovery: nil)
        receiver = home
        if exerciseLiveSetup && role == .phone {
            ConnectionRoute.icloud.setEnabled(true, in: hostPrefs)
            client.startPersonalDiscovery(deviceName: "Duo")
        }
        defer { client.stopPersonalDiscovery() }
        let original = client.signalBook.enrollmentEndpoint
        let (url, stop) = try startPairingFixture(host: host, backend: role == .phone ? "cloudflare" : "node")
        defer { stop() }
        try host.saveCustomExchangeServer(url)
        host.enableConcurrentRegisteredReception()
        let macToken = Data(repeating: 0x11, count: 32), clientToken = Data(repeating: 0x22, count: 32)
        host.updatePushDeviceToken(macToken)
        client.updatePushDeviceToken(clientToken)
        var sheet: NSWindow?
        defer { sheet?.close() }
        let invite: HandshakeRegistration
        let code: String
        if role == .phone && hostPush && clientPush {
            let view = MacDeviceRegistrationSheet(model: host, initialMethod: .qr).defaultAppStorage(hostPrefs)
            let window = NSWindow(contentViewController: NSHostingController(rootView: view))
            window.isReleasedWhenClosed = false
            sheet = window
            window.makeKeyAndOrderFront(nil)
            try await waitUntil { host.handshakeRegistration?.state == .inviting }
            invite = try XCTUnwrap(host.handshakeRegistration)
            code = try await scanHandshakeInvitation(in: window)
            XCTAssertTrue(code == invite.invitation.code)
        } else {
            invite = try host.issueHandshake(method: role == .phone ? .qr : .code)
            try await waitUntil { invite.state == .inviting }
            code = invite.invitation.code
        }
        defer { invite.cancel() }
        XCTAssertEqual(invite.invitation.push != nil, hostPush)
        let preview = try client.previewHandshake(code, reviewDifferentServer: true)
        XCTAssertEqual(preview.card.endpoint, url)
        XCTAssertNil(client.handshakeRegistration)
        XCTAssertThrowsError(try client.joinHandshake(code, reviewedEndpoint: SignalingServer.official))
        let join = try client.joinHandshake(code, reviewedEndpoint: preview.card.endpoint)
        defer { join.cancel() }
        try await waitUntil { if case .comparing = join.state { return true }; return false }
        XCTAssertTrue(join.state == invite.state)
        let both = hostPush && clientPush
        XCTAssertEqual(join.setsUpPush, both)
        XCTAssertEqual(invite.setsUpPush, both)
        join.confirm()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(try hostRoutes.route(for: caller.fingerprint, direction: .incoming))
        XCTAssertNil(try clientRoutes.route(for: owner.fingerprint, direction: .outgoing))
        XCTAssertTrue(host.registeredPeerFingerprints.isEmpty)
        invite.confirm()
        try await waitUntil { join.state == .complete && invite.state == .complete }
        XCTAssertEqual(client.signalBook.enrollmentEndpoint, original)
        XCTAssertEqual(client.signalEndpoint(for: owner.fingerprint), url)
        XCTAssertEqual(try SignalingBook.load(caller).activeCard(for: owner.fingerprint)?.card.endpoint, url)
        XCTAssertFalse(host.canInitiateConnection(to: caller.fingerprint))
        XCTAssertTrue(client.canInitiateConnection(to: owner.fingerprint))
        XCTAssertFalse(host.canConnectUsingPush(to: caller.fingerprint))
        XCTAssertEqual(client.canConnectUsingPush(to: owner.fingerprint), both)
        XCTAssertEqual(client.preferredOutgoingSignaling(for: owner.fingerprint), .signaling)
        XCTAssertEqual(client.preferredAppleRoute(for: owner.fingerprint), both ? .push : nil)
        let incoming = try hostRoutes.route(for: caller.fingerprint, direction: .incoming)
        let outgoing = try clientRoutes.route(for: owner.fingerprint, direction: .outgoing)
        XCTAssertEqual(incoming != nil, both)
        XCTAssertEqual(outgoing != nil, both)
        XCTAssertNil(try clientRoutes.route(for: owner.fingerprint, direction: .incoming))
        XCTAssertNil(try hostRoutes.route(for: caller.fingerprint, direction: .outgoing))
        XCTAssertTrue(mailbox.offers.isEmpty && mailbox.fetchedPairs.isEmpty)
        XCTAssertEqual(sends, 0)
        if exerciseLiveSetup {
            let hostHome = OutgoingConnections(setup: host, localDiscovery: nil)
            defer { withExtendedLifetime(hostHome) {} }
            let callerID = try XCTUnwrap(client.mcpRegistration(for: owner.fingerprint))
            let hostID = try XCTUnwrap(host.mcpRegistration(for: caller.fingerprint))
            func connect(_ expected: ConnectionRoute,
                         check: (SessionModel, SessionModel) async throws -> Void) async throws {
                try await withLoopbackDevices([client, host]) {
                    let container = try XCTUnwrap(host.transport.webView.superview)
                    let observe = host.$incomingRegisteredSessions.sink { list in
                        for next in list where next.transport.webView.superview == nil { container.addSubview(next.transport.webView) }
                    }
                    defer { observe.cancel() }
                    let viewer = try XCTUnwrap(home.connect(to: host.ownFingerprint)?.model)
                    container.addSubview(viewer.transport.webView)
                    try await waitUntil({ viewer.phase == .connected || viewer.phase == .ended }, timeout: .seconds(15))
                    XCTAssertEqual(viewer.phase, .connected, viewer.error ?? "")
                    XCTAssertEqual(viewer.registeredConnectionRoute, expected)
                    let receiving = try XCTUnwrap(host.incomingRegisteredSession(for: caller.fingerprint))
                    try await waitUntil { viewer.terminalChannelReady && receiving.terminalChannelReady }
                    try await check(viewer, receiving)
                    await home.disconnect(host.ownFingerprint)
                    await receiving.reset()
                }
            }
            try await waitUntil { host.signalStatus == .listening }
            if role == .phone {
                // Duo registered and connected over the exchange server with push and iCloud off.
                // Switching all routes off must keep a known device and its learned name.
                try await connect(.signaling) { viewer, _ in
                    try await waitUntil { viewer.peerDisplayName != nil }
                    XCTAssertNil(try hostRoutes.route(for: caller.fingerprint, direction: .incoming))
                    XCTAssertNil(try clientRoutes.route(for: owner.fingerprint, direction: .outgoing))
                }
                ConnectionRoute.signaling.setEnabled(false, in: clientPrefs)
                XCTAssertFalse(home.canConnect(to: owner.fingerprint))
                XCTAssertEqual(home.targets.filter(\.registered).map(\.id), [owner.fingerprint])
                XCTAssertNotNil(client.rememberedDisplayName(for: owner.fingerprint))
                ConnectionRoute.apns.setEnabled(true, in: clientPrefs)
                client.updatePushDeviceToken(clientToken)
                let old = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000000"))
                _ = try await directory.register(PersonalDevice(id: owner.fingerprint, name: "Mac", kind: .mac,
                                                               revokedPairings: [caller.fingerprint: old]))
                ConnectionRoute.icloud.setEnabled(true, in: clientPrefs)
                try await waitUntil { client.personalDevices.contains { $0.id == owner.fingerprint } }
                XCTAssertTrue(directory.isRegistered(caller.fingerprint))
                XCTAssertEqual(home.targets.filter(\.registered).map(\.id), [owner.fingerprint])
                ConnectionRoute.signaling.setEnabled(true, in: clientPrefs)
                XCTAssertEqual(home.targets.filter(\.registered).map(\.id), [owner.fingerprint])
                XCTAssertEqual(client.preferredOutgoingSignaling(for: owner.fingerprint), .signaling)
                XCTAssertFalse(client.canConnectUsingPush(to: owner.fingerprint))
                ConnectionRoute.icloud.setEnabled(false, in: clientPrefs)
                ConnectionRoute.icloud.setEnabled(false, in: hostPrefs)
            }
            try await connect(.signaling) { viewer, receiving in
                if !hostPush {
                    XCTAssertNil(try clientRoutes.route(for: owner.fingerprint, direction: .outgoing))
                    XCTAssertNil(try hostRoutes.route(for: caller.fingerprint, direction: .incoming))
                    ConnectionRoute.apns.setEnabled(true, in: hostPrefs)
                    XCTAssertFalse(receiving.pushDeviceTokenAvailable)
                    host.updatePushDeviceToken(macToken)
                }
                try await waitUntil { client.preferredAppleRoute(for: owner.fingerprint) == .push }
                XCTAssertTrue(receiving.pushDeviceTokenAvailable)
                XCTAssertTrue(viewer.pushDeviceTokenAvailable)
                let outgoing = try XCTUnwrap(clientRoutes.route(for: owner.fingerprint, direction: .outgoing))
                let incoming = try XCTUnwrap(hostRoutes.route(for: caller.fingerprint, direction: .incoming))
                XCTAssertTrue(incoming.usesBilateralPush && outgoing.usesBilateralPush)
                XCTAssertNil(try hostRoutes.route(for: caller.fingerprint, direction: .outgoing))
                XCTAssertNil(try clientRoutes.route(for: owner.fingerprint, direction: .incoming))
                XCTAssertEqual(client.mcpRegistration(for: owner.fingerprint), callerID)
                XCTAssertEqual(host.mcpRegistration(for: caller.fingerprint), hostID)
                XCTAssertFalse(host.canInitiateConnection(to: caller.fingerprint))
                XCTAssertEqual(client.signalEndpoint(for: owner.fingerprint), url)
                XCTAssertEqual(sends, 0)
                // The live link gets even a replacement token. Do not write while one side is off.
                ConnectionRoute.apns.setEnabled(false, in: clientPrefs)
                XCTAssertFalse(viewer.pushDeviceTokenAvailable)
                let newHost = Data(repeating: 0x44, count: 32), newCaller = Data(repeating: 0x55, count: 32)
                host.updatePushDeviceToken(newHost)
                try await Task.sleep(for: .milliseconds(100))
                XCTAssertTrue(try clientRoutes.route(for: owner.fingerprint, direction: .outgoing) == outgoing)
                XCTAssertTrue(try hostRoutes.route(for: caller.fingerprint, direction: .incoming) == incoming)
                ConnectionRoute.apns.setEnabled(true, in: clientPrefs)
                client.updatePushDeviceToken(newCaller)
                try await waitUntil { client.preferredAppleRoute(for: owner.fingerprint) == .push }
                let refreshed = try XCTUnwrap(hostRoutes.route(for: caller.fingerprint, direction: .incoming))
                XCTAssertTrue(refreshed.matchesLocal(token: APNSGateway.hexToken(newHost), environment: "sandbox"))
                XCTAssertNil(host.pushStatus)
                XCTAssertNil(client.pushStatus)
                host.updatePushDeviceToken(macToken)
                try await waitUntil {
                    (try? hostRoutes.route(for: caller.fingerprint, direction: .incoming))?.matchesLocal(
                        token: APNSGateway.hexToken(macToken), environment: "sandbox") == true
                }
                client.updatePushDeviceToken(clientToken)
                try await waitUntil { client.preferredAppleRoute(for: owner.fingerprint) == .push }
                let restoredHost = try XCTUnwrap(clientRoutes.route(for: owner.fingerprint, direction: .outgoing))
                let restoredCaller = try XCTUnwrap(hostRoutes.route(for: caller.fingerprint, direction: .incoming))
                XCTAssertTrue(restoredHost.matchesAuthorization(outgoing, from: owner.pairingCode))
                XCTAssertTrue(restoredCaller.matchesAuthorization(incoming, from: caller.pairingCode))
            }
            ConnectionRoute.signaling.setEnabled(false, in: clientPrefs)
            XCTAssertTrue(home.canConnect(to: owner.fingerprint))
            XCTAssertEqual(client.preferredOutgoingSignaling(for: owner.fingerprint), .push)
            let hostWrites = hostRoutes.saves, clientWrites = clientRoutes.saves
            try await connect(.apns) { _, _ in
                XCTAssertEqual(sends, 1)
                try await Task.sleep(for: .milliseconds(150))
                XCTAssertEqual(hostRoutes.saves, hostWrites)
                XCTAssertEqual(clientRoutes.saves, clientWrites)
            }
            XCTAssertTrue(mailbox.offers.isEmpty && mailbox.fetchedPairs.isEmpty)
            return
        }
        guard both else { return }
        XCTAssertEqual(incoming?.matchesLocal(token: APNSGateway.hexToken(macToken), environment: "sandbox"), true)
        XCTAssertEqual(outgoing?.matchesLocal(token: APNSGateway.hexToken(clientToken), environment: "sandbox"), true)
        ConnectionRoute.signaling.setEnabled(false, in: host.cloudPreferences)
        host.connectionRoutesDidChange()
        XCTAssertEqual(host.signalStatus, .off)
        try await withLoopbackDevices([client, host]) {
            let container = try XCTUnwrap(host.transport.webView.superview)
            let observe = host.$incomingRegisteredSessions.sink { list in
                for next in list where next.transport.webView.superview == nil { container.addSubview(next.transport.webView) }
            }
            defer { observe.cancel() }
            let viewer = try XCTUnwrap(home.connect(to: host.ownFingerprint)?.model)
            container.addSubview(viewer.transport.webView)
            try await waitUntil({ viewer.phase == .connected || viewer.phase == .ended }, timeout: .seconds(15))
            XCTAssertEqual(viewer.phase, .connected, viewer.error ?? "")
            XCTAssertEqual(sends, 1)
            XCTAssertEqual(viewer.registeredConnectionRoute, .apns)
            XCTAssertEqual(viewer.connectionProgress?.afterMissingServerReceipt, true)
            let receiving = try XCTUnwrap(host.incomingRegisteredSession(for: caller.fingerprint))
            try await waitUntil { receiving.phase == .connected }
            await home.disconnect(host.ownFingerprint)
            await receiving.reset()
        }
    }

    func testMissingWorkerListenerFallsBackToOneVerifiedCloudConnection() async throws {
        try await exerciseMissingReceipt(lostAfterAccept: false)
    }

    func testLostReceiptDuringFullExchangeReplacesOnlyTheMatchingPendingSession() async throws {
        try await exerciseMissingReceipt(lostAfterAccept: true)
    }

    private func exerciseMissingReceipt(lostAfterAccept: Bool) async throws {
        let mailbox = TestCloudMailbox(sharesAppleAccount: true)
        let (client, host) = try devices(using: mailbox)
        let home = OutgoingConnections(setup: client, localDiscovery: nil)
        ConnectionRoute.signaling.setEnabled(true, in: host.cloudPreferences)
        let (url, stop) = try startPairingFixture(host: host, backend: lostAfterAccept ? "node-lose-ack-v1" : "cloudflare")
        defer { host.stopCloudListening(); stop() }
        for model in [client, host] {
            ConnectionRoute.apns.setEnabled(false, in: model.cloudPreferences)
            ConnectionRoute.signaling.setEnabled(true, in: model.cloudPreferences)
            try model.saveCustomExchangeServer(url)
        }
        try client.saveSignalDestination(code: host.signalHostCard(for: url).code)
        client.personalDevices = [PersonalDevice(id: host.ownFingerprint, name: "Host", kind: .mac)]
        if !lostAfterAccept { ConnectionRoute.signaling.setEnabled(false, in: host.cloudPreferences) }
        host.enableConcurrentRegisteredReception()
        host.enableAutomaticCloudListening()
        if lostAfterAccept { try await waitUntil { host.signalStatus == .listening } }
        XCTAssertEqual(client.preferredOutgoingSignaling(for: host.ownFingerprint), .signaling)
        try await withLoopbackDevices([client, host]) {
            let container = try XCTUnwrap(host.transport.webView.superview)
            var incomingIDs = Set<ObjectIdentifier>()
            let mount = host.$incomingRegisteredSessions.sink { sessions in
                for session in sessions where session.transport.webView.superview == nil {
                    incomingIDs.insert(ObjectIdentifier(session))
                    session.transport.webView.frame = CGRect(x: 0, y: 0, width: 100, height: 80)
                    container.addSubview(session.transport.webView)
                }
            }
            defer { mount.cancel() }
            let viewer = try XCTUnwrap(home.connect(to: host.ownFingerprint)?.model)
            container.addSubview(viewer.transport.webView)
            var initial: UUID?
            var sawReceipt = false
            let changes = viewer.$phase.sink { phase in
                if phase == .awaitingAnswer && viewer.usesServerSignaling { initial = viewer.offerID }
            }
            let observe = viewer.$connectionProgress.sink {
                if $0?.method == .signaling && $0?.stage == .acknowledged { sawReceipt = true }
            }
            defer { changes.cancel(); observe.cancel() }
            try await waitUntil({ viewer.phase == .connected || viewer.phase == .ended }, timeout: .seconds(18))
            XCTAssertEqual(viewer.phase, .connected, viewer.error ?? "")
            XCTAssertFalse(sawReceipt)
            XCTAssertTrue(viewer.connectionProgress?.afterMissingServerReceipt == true)
            XCTAssertEqual(mailbox.offers.count, 1)
            XCTAssertEqual(mailbox.answers.count, 1)
            let first = try XCTUnwrap(initial)
            XCTAssertNotEqual(first, viewer.offerID)
            XCTAssertEqual(viewer.offerID, mailbox.offers.first?.id)
            XCTAssertEqual(viewer.registeredConnectionRoute, .icloud)
            let incoming = try XCTUnwrap(host.incomingRegisteredSession(for: client.ownFingerprint))
            try await waitUntil { incoming.phase == .connected }
            XCTAssertEqual(incoming.registeredConnectionRoute, .icloud)
            XCTAssertEqual(incoming.replacingConnectionID, first)
            XCTAssertEqual(host.incomingRegisteredSessions.count, 1)
            XCTAssertEqual(incomingIDs.count, lostAfterAccept ? 2 : 1)
            XCTAssertEqual(client.signalEndpoint(for: host.ownFingerprint), url)
            await home.disconnect(host.ownFingerprint)
            await incoming.reset()
        }
    }

    func testSilentListenerFallbackRespectsCancellationAndChangesToSettings() async throws {
        for action in [ReceiptAction.silence, .cancel, .disableCloud, .changeServer] {
            try await exerciseReceiptAction(action)
        }
    }

    func testSignedRejectionNeverFallsBackWithoutAnAck() async throws {
        try await exerciseReceiptAction(.reject)
    }

    private enum ReceiptAction { case silence, cancel, disableCloud, changeServer, reject }

    private func exerciseReceiptAction(_ action: ReceiptAction) async throws {
        let (clientKey, prefs) = try device(defaultRoutes: true), (hostKey, hostPrefs) = try device(defaultRoutes: true)
        try clientKey.pair(with: hostKey.pairingCode)
        try hostKey.pair(with: clientKey.pairingCode)
        let mailbox = TestCloudMailbox(sharesAppleAccount: true)
        let client = SessionModel(role: .phone, identityProvider: { clientKey }, cloudStore: mailbox,
                                  cloudPreferences: prefs, pushRouteStore: TestPushRoutes())
        let host = SessionModel(role: .mac, identityProvider: { hostKey }, cloudStore: mailbox,
                                cloudPreferences: hostPrefs, pushRouteStore: TestPushRoutes())
        let (url, stop) = try startPairingFixture(host: host, backend: "node")
        defer { stop() }
        let card = try host.signalHostCard(for: url)
        try client.saveCustomExchangeServer(url)
        try client.saveSignalDestination(code: card.code)
        client.personalDevices = [PersonalDevice(id: hostKey.fingerprint, name: "Host", kind: .mac)]
        let key = try SignalingBook.hostKey(for: url, identity: hostKey)
        let listener = try SignalSocket(endpoint: url, room: card.card.room)
        defer { listener.close() }
        let caller = try clientKey.signalPair(peer: hostKey.fingerprint, host: false)
            .callerKey(endpoint: url, room: card.card.room)
        try await listener.listen(key: key, peers: [SignalSocket.encode(caller.publicKey.rawRepresentation)], trickle: true)
        let home = OutgoingConnections(setup: client, localDiscovery: nil)
        try await withLoopbackDevices([client]) {
            let link = try XCTUnwrap(home.connectUsingServer(to: host.ownFingerprint))
            try XCTUnwrap(client.transport.webView.superview).addSubview(link.model.transport.webView)
            try await waitUntil { link.model.connectionProgress?.stage == .waitingForAnswer }
            let frame = try await listener.nextOffer()
            let first = try hostKey.readOffer(frame.signal, from: clientKey.fingerprint)
            switch action {
            case .reject:
                let reply = try hostKey.makeConnectionRejection(id: first.id, deadline: first.deadline, reason: .capacity)
                try await listener.answer(reply, for: frame.id)
                try await waitUntil { link.model.phase == .ended }
                XCTAssertEqual(link.model.connectionRejectionReason, .capacity)
            case .silence:
                try await waitUntil { !mailbox.offers.isEmpty || link.model.phase == .ended }
                XCTAssertEqual(mailbox.offers.count, 1)
                XCTAssertNotEqual(mailbox.offers.first?.id, first.id)
                XCTAssertEqual(link.model.replacingConnectionID, first.id)
                XCTAssertTrue(link.model.connectionProgress?.afterMissingServerReceipt == true)
            case .cancel: await home.disconnect(link.id)
            case .disableCloud: ConnectionRoute.icloud.setEnabled(false, in: prefs)
            case .changeServer: try client.selectExchangeServer(.jika)
            }
            if action != .silence {
                if action != .reject { try await Task.sleep(for: .milliseconds(3_300)) }
                XCTAssertTrue(mailbox.offers.isEmpty)
                XCTAssertTrue(mailbox.fetchedPairs.isEmpty)
            }
            await home.disconnect(link.id)
        }
    }

    /// Read the QR from the real invitation form at its natural Mac size.
    /// The temporary capability must never appear in an attachment or log.
    private func scanHandshakeInvitation(in window: NSWindow) async throws -> String {
        let content = try XCTUnwrap(window.contentView)
        let deadline = ContinuousClock.now + .seconds(5)
        repeat {
            try await Task.sleep(for: .milliseconds(150))
            content.layoutSubtreeIfNeeded()
            content.displayIfNeeded()
            let bitmap = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds))
            content.cacheDisplay(in: content.bounds, to: bitmap)
            let request = VNDetectBarcodesRequest()
            request.symbologies = [.qr]
            try VNImageRequestHandler(cgImage: XCTUnwrap(bitmap.cgImage)).perform([request])
            if let value = request.results?.first?.payloadStringValue {
                var reader = SignalQR.Assembler(kind: .keyRegistration)
                return try XCTUnwrap(reader.addRegistration(value))
            }
        } while ContinuousClock.now < deadline
        throw InvitationImageError.unreadable
    }

    private enum InvitationImageError: Error { case unreadable }

    func testLastPrivateRegistrationEndsInvitationAfterReceipt() async throws {
        let mailbox = TestCloudMailbox()
        let (mac, prefs) = try device(), (phone, phonePrefs) = try device()
        for _ in 1..<PairingIdentity.maximumPeers {
            let (peer, _) = try device()
            try mac.pair(with: peer.pairingCode, handshakeDirection: .incoming)
        }
        func setup(_ key: PairingIdentity, _ prefs: UserDefaults, _ role: SessionModel.Role) throws -> SessionModel {
            for route in ConnectionRoute.allCases { route.setEnabled(route == .signaling, in: prefs) }
            let model = SessionModel(role: role, identityProvider: { key }, cloudStore: mailbox,
                cloudPreferences: prefs, pushRouteStore: TestPushRoutes())
            try model.selectExchangeServer(.custom)
            return model
        }
        let host = try setup(mac, prefs, .mac)
        let caller = try setup(phone, phonePrefs, .phone)
        let (url, stop) = try startPairingFixture(host: host, backend: "node-v1")
        defer { stop() }
        host.enableConcurrentRegisteredReception()
        try host.saveCustomExchangeServer(url)
        try caller.saveCustomExchangeServer(url)
        let invite = try host.issueHandshake()
        try await waitUntil { invite.state == .inviting }
        let request = try caller.joinHandshake(invite.invitation.code)
        defer { request.cancel(); invite.cancel() }
        try await waitUntil { if case .comparing = request.state { return true }; return false }
        XCTAssertTrue(request.state == invite.state)
        invite.confirm()
        request.confirm()
        try await waitUntil { request.state == .complete && host.handshakeRegistration == nil }
        XCTAssertEqual(invite.state, .complete)
        XCTAssertEqual(host.registeredPeerFingerprints.count, PairingIdentity.maximumPeers)
        XCTAssertEqual(caller.registeredPeerFingerprints, [host.ownFingerprint])
        try await waitUntil { host.signalStatus == .listening }
    }

    func testClaimedInvitationOnlyResendsItsOwnUnsentReceipt() async throws {
        let (mac, prefs) = try device(), (phone, _) = try device(), (other, _) = try device()
        for route in ConnectionRoute.allCases { route.setEnabled(route == .signaling, in: prefs) }
        let host = SessionModel(role: .mac, identityProvider: { mac }, cloudStore: TestCloudMailbox(),
            cloudPreferences: prefs, pushRouteStore: TestPushRoutes())
        try host.selectExchangeServer(.custom)
        let (url, stop) = try startPairingFixture(host: host, backend: "node")
        defer { stop() }
        host.enableConcurrentRegisteredReception()
        try host.saveCustomExchangeServer(url)
        let invite = try host.issueHandshake()
        defer { invite.cancel() }
        try await waitUntil { invite.state == .inviting }
        let ticket = invite.invitation
        func hello(_ sender: PairingIdentity, _ proof: HandshakeInvite.Proof) async throws -> HandshakeInvite.Message {
            let reply = try await invite.answer(ticket.seal(.hello, proof: proof, by: sender))
            return try ticket.open(reply, by: sender, fromHost: true)
        }
        let original = try ticket.request(by: phone)
        let first = try await hello(phone, original)
        XCTAssertEqual(first.step, .challenge)
        let repeated = try await hello(phone, original)
        XCTAssertTrue(first == repeated)
        let differentAttempt = try await hello(phone, ticket.request(by: phone))
        XCTAssertEqual(differentAttempt.step, .busy)
        XCTAssertTrue(host.registeredPeerFingerprints.isEmpty)

        invite.confirm()
        let confirmation = try ticket.seal(.confirm, proof: first.proof, by: phone)
        let receipt = try await invite.answer(confirmation)
        XCTAssertEqual(try ticket.open(receipt, by: phone, fromHost: true).step, .stored)
        XCTAssertEqual(invite.state, .saving)
        let second = try await hello(other, ticket.request(by: other))
        XCTAssertEqual(second.step, .busy)
        invite.didSend(confirmation)
        XCTAssertEqual(invite.state, .saving)
        let recovered = try await invite.answer(confirmation)
        XCTAssertTrue(receipt == recovered)
        invite.didSend(recovered)
        XCTAssertEqual(invite.state, .complete)
        XCTAssertNil(host.handshakeRegistration)
        do {
            _ = try await invite.answer(confirmation)
            XCTFail("Completed invitation accepted an old confirmation")
        } catch { XCTAssertEqual(error as? HandshakeIssue, .cancelled) }
        XCTAssertEqual(host.registeredPeerFingerprints, [phone.fingerprint])
    }

    func testThreeMacsShareOneWorkerWithIndependentSingleUseInvitations() async throws {
        let mailbox = TestCloudMailbox()
        func setup(_ role: SessionModel.Role) throws -> SessionModel {
            let (device, prefs) = try device()
            for route in ConnectionRoute.allCases { route.setEnabled(route == .signaling, in: prefs) }
            let model = SessionModel(role: role, identityProvider: { device }, cloudStore: mailbox,
                cloudPreferences: prefs, pushRouteStore: TestPushRoutes(),
                sendPush: { _, _, _, _ in XCTFail("Unexpected APNs") },
                sendAnswer: { _, _, _, _, _ in XCTFail("Unexpected APNs") })
            try model.selectExchangeServer(.custom)
            return model
        }
        let hosts = try (0..<3).map { _ in try setup(.mac) }
        let clients = try (0..<4).map { _ in try setup(.phone) }
        let (url, stop) = try startPairingFixture(host: hosts[0], backend: "cloudflare", others: Array(hosts.dropFirst()))
        defer { stop() }
        for host in hosts { host.enableConcurrentRegisteredReception() }
        for model in hosts + clients { try model.saveCustomExchangeServer(url) }
        let invitations = try hosts.map { try $0.issueHandshake() }
        defer { invitations.forEach { $0.cancel() } }
        try await waitUntil { invitations.allSatisfy { $0.state == .inviting } }
        XCTAssertEqual(Set(invitations.map { $0.invitation.card.room }).count, 3)
        XCTAssertThrowsError(try hosts[0].issueHandshake())
        let joins = try invitations.enumerated().map { try clients[$0.offset].joinHandshake($0.element.invitation.code) }
        defer { joins.forEach { $0.cancel() } }
        try await waitUntil { joins.allSatisfy { if case .comparing = $0.state { return true }; return false } }
        for i in 0..<3 { XCTAssertTrue(invitations[i].state == joins[i].state) }
        let code = invitations[0].invitation.code
        let extra = try clients[3].joinHandshake(code)
        defer { extra.cancel() }
        try await waitUntil { if case .failed = extra.state { return true }; return false }
        XCTAssertEqual(extra.state, .failed(HandshakeIssue.inUse.localizedDescription))
        XCTAssertTrue(invitations[0].state == joins[0].state)
        XCTAssertTrue(hosts.allSatisfy { $0.registeredPeerFingerprints.isEmpty })
        joins.forEach { $0.confirm() }
        invitations[0].confirm()
        try await waitUntil { joins[0].state == .complete && invitations[0].state == .complete }
        XCTAssertNil(hosts[0].handshakeRegistration)
        for i in 1...2 {
            XCTAssertTrue(hosts[i].handshakeRegistration === invitations[i])
            XCTAssertTrue(hosts[i].registeredPeerFingerprints.isEmpty)
            invitations[i].confirm()
        }
        try await waitUntil { joins.allSatisfy { $0.state == .complete } && invitations.allSatisfy { $0.state == .complete } }
        for i in 0..<3 {
            XCTAssertNil(hosts[i].handshakeRegistration)
            XCTAssertEqual(hosts[i].registeredPeerFingerprints, [clients[i].ownFingerprint])
            XCTAssertEqual(clients[i].registeredPeerFingerprints, [hosts[i].ownFingerprint])
        }
        let next = try hosts[0].issueHandshake()
        defer { next.cancel() }
        try await waitUntil { next.state == .inviting }
        XCTAssertTrue(next.invitation.code != code)
        XCTAssertTrue(next.invitation.callerKey != invitations[0].invitation.callerKey)
        let reused = try clients[3].joinHandshake(code)
        defer { reused.cancel() }
        try await waitUntil { if case .failed = reused.state { return true }; return false }
        XCTAssertEqual(next.state, .inviting)
        XCTAssertTrue(clients[3].registeredPeerFingerprints.isEmpty)
        let fresh = try clients[3].joinHandshake(next.invitation.code)
        defer { fresh.cancel() }
        try await waitUntil { if case .comparing = fresh.state { return true }; return false }
        XCTAssertTrue(next.state == fresh.state)
        fresh.confirm()
        next.confirm()
        try await waitUntil { fresh.state == .complete && next.state == .complete }
        XCTAssertEqual(Set(hosts[0].registeredPeerFingerprints), Set([clients[0].ownFingerprint, clients[3].ownFingerprint]))
        XCTAssertTrue(mailbox.offers.isEmpty && mailbox.answers.isEmpty && mailbox.fetchedPairs.isEmpty)
    }

    private func exerciseHandshake(backend: String, role: SessionModel.Role) async throws {
        let mailbox = TestCloudMailbox()
        let (hostKey, hostPrefs) = try device(), (clientKey, clientPrefs) = try device()
        func setup(_ key: PairingIdentity, _ preferences: UserDefaults, role: SessionModel.Role) -> SessionModel {
            for route in ConnectionRoute.allCases { route.setEnabled(route == .signaling, in: preferences) }
            return SessionModel(role: role, identityProvider: { key }, cloudStore: mailbox,
                cloudPreferences: preferences, pushRouteStore: TestPushRoutes(),
                sendPush: { _, _, _, _ in XCTFail("Unexpected APNs") },
                sendAnswer: { _, _, _, _, _ in XCTFail("Unexpected APNs") })
        }
        let host = setup(hostKey, hostPrefs, role: .mac)
        let client = setup(clientKey, clientPrefs, role: role)
        try host.selectExchangeServer(.custom)
        try client.selectExchangeServer(.custom)
        let home = OutgoingConnections(setup: client, localDiscovery: nil)
        let reception = OutgoingConnections(setup: host, localDiscovery: nil)
        defer { withExtendedLifetime(reception) {} }
        let (endpoint, stop) = try startPairingFixture(host: host, backend: backend)
        defer { stop() }
        host.enableConcurrentRegisteredReception()
        try host.saveCustomExchangeServer(endpoint)
        try client.saveCustomExchangeServer(endpoint)
        XCTAssertEqual(try SignalingBook.load(clientKey).registrationServer, endpoint)
        XCTAssertTrue(host.registeredPeerFingerprints.isEmpty && client.registeredPeerFingerprints.isEmpty)
        XCTAssertEqual(host.signalStatus, .noPeers)

        let first = try host.issueHandshake()
        try await waitUntil { first.state == .inviting }
        let firstClient = try client.joinHandshake(first.invitation.code)
        try await waitUntil { if case .comparing = firstClient.state { return true }; return false }
        XCTAssertTrue(firstClient.state == first.state)
        firstClient.confirm()
        try await Task.sleep(for: .milliseconds(180))
        XCTAssertTrue(host.registeredPeerFingerprints.isEmpty && client.registeredPeerFingerprints.isEmpty)
        first.cancel()
        firstClient.cancel()
        XCTAssertNil(host.handshakeRegistration)
        XCTAssertNil(client.handshakeRegistration)
        XCTAssertEqual(host.signalStatus, .noPeers)
        var sheet: NSWindow?
        defer { sheet?.close() }
        let invitation: HandshakeRegistration
        if backend == "cloudflare" {
            let view = MacDeviceRegistrationSheet(model: host, initialMethod: .qr).defaultAppStorage(hostPrefs)
            let window = NSWindow(contentViewController: NSHostingController(rootView: view))
            window.isReleasedWhenClosed = false
            sheet = window
            window.makeKeyAndOrderFront(nil)
            try await waitUntil { host.handshakeRegistration?.state == .inviting }
            invitation = try XCTUnwrap(host.handshakeRegistration)
        } else {
            invitation = try host.issueHandshake()
            try await waitUntil { invitation.state == .inviting }
        }
        XCTAssertNotEqual(first.invitation.callerKey, invitation.invitation.callerKey)
        let reused = try client.joinHandshake(first.invitation.code)
        try await waitUntil { if case .failed = reused.state { return true }; return false }
        XCTAssertEqual(invitation.state, .inviting)
        let token: String
        if let sheet { token = try await scanHandshakeInvitation(in: sheet) }
        else { token = invitation.invitation.code }
        let joining = try client.joinHandshake(token)
        try await waitUntil { if case .comparing = joining.state { return true }; return false }
        XCTAssertTrue(joining.state == invitation.state)
        let callerPanel = try XCTUnwrap(joining.fingerprintCheck)
        let hostPanel = try XCTUnwrap(invitation.fingerprintCheck)
        XCTAssertEqual(callerPanel.local, client.ownFingerprint)
        XCTAssertEqual(callerPanel.peer, host.ownFingerprint)
        XCTAssertEqual(hostPanel.local, host.ownFingerprint)
        XCTAssertEqual(hostPanel.peer, client.ownFingerprint)
        XCTAssertEqual(callerPanel.code, hostPanel.code)
        XCTAssertEqual(callerPanel.code.split(separator: " ").map(\.count), [4, 4, 4, 4, 4, 4])
        XCTAssertThrowsError(try client.joinHandshake(invitation.invitation.code))
        let secondClaim = try invitation.invitation.request(by: clientKey)
        let duplicate = try invitation.invitation.seal(.hello, proof: secondClaim, by: clientKey)
        let refusal = try await invitation.answer(duplicate)
        XCTAssertEqual(try invitation.invitation.open(refusal, by: clientKey, fromHost: true).step, .busy)
        XCTAssertTrue(joining.state == invitation.state)
        if role == .mac {
            joining.confirm()
            try await Task.sleep(for: .milliseconds(200))
            // Replace the listener while the caller awaits local approval.
            host.refreshSignalReception(force: true)
            try await waitUntil { host.signalStatus == .listening }
            XCTAssertEqual(joining.state, .approved)
            XCTAssertEqual(joining.fingerprintCheck?.code, callerPanel.code)
            XCTAssertTrue(host.registeredPeerFingerprints.isEmpty && client.registeredPeerFingerprints.isEmpty)
            invitation.confirm()
        } else {
            invitation.confirm()
            XCTAssertEqual(invitation.fingerprintCheck?.code, hostPanel.code)
            XCTAssertTrue(host.registeredPeerFingerprints.isEmpty && client.registeredPeerFingerprints.isEmpty)
            joining.confirm()
        }
        try await waitUntil { host.handshakeRegistration == nil && client.handshakeRegistration == nil }
        XCTAssertNil(host.handshakeRegistration)
        XCTAssertEqual(invitation.state, .complete)
        XCTAssertEqual(joining.state, .complete)
        XCTAssertNil(joining.fingerprintCheck)
        XCTAssertNil(invitation.fingerprintCheck)
        guard joining.state == .complete else { return }
        try await waitUntil { host.signalStatus == .listening }
        XCTAssertEqual(host.registeredPeerFingerprints, [client.ownFingerprint])
        XCTAssertEqual(client.registeredPeerFingerprints, [host.ownFingerprint])
        XCTAssertTrue(host.hasIncomingOnlyRegistration(for: client.ownFingerprint))
        XCTAssertFalse(reception.canConnect(to: client.ownFingerprint))
        XCTAssertFalse(reception.targets.contains { $0.id == client.ownFingerprint })
        if role == .mac {
            host.personalDevices = [.init(id: client.ownFingerprint, name: "Other Mac", kind: .mac)]
            XCTAssertFalse(host.canInitiateConnection(to: client.ownFingerprint))
            XCTAssertFalse(host.canConnectUsingServer(to: client.ownFingerprint))
            XCTAssertTrue(reception.pairedMacs.isEmpty)
        }
        XCTAssertFalse(host.canConnectUsingServer(to: client.ownFingerprint))
        XCTAssertTrue(host.deviceListPeople.flatMap(\.devices).contains { $0.id == client.ownFingerprint })
        XCTAssertFalse(host.deviceListPeople.flatMap(\.devices).contains { $0.groupTerminalAllowed == true })
        XCTAssertEqual(client.signalEndpoint(for: host.ownFingerprint), endpoint)
        XCTAssertEqual(try SignalingBook.load(clientKey).destination(for: host.ownFingerprint, identity: clientKey).card.room,
                       try host.signalHostCard(for: endpoint).card.room)
        XCTAssertThrowsError(try client.previewHandshake(invitation.invitation.code))
        if role == .mac {
            client.enableConcurrentRegisteredReception()
            try client.saveCustomExchangeServer(endpoint)
            XCTAssertEqual(client.signalStatus, .noPeers)
        }
        try await withLoopbackDevices([host, client]) {
            let container = try XCTUnwrap(host.transport.webView.superview)
            let mount = host.$incomingRegisteredSessions.sink { sessions in
                for session in sessions where session.transport.webView.superview == nil {
                    session.transport.webView.frame = CGRect(x: 0, y: 0, width: 100, height: 80)
                    container.addSubview(session.transport.webView)
                }
            }
            defer { mount.cancel() }
            let viewer = try XCTUnwrap(home.connect(to: host.ownFingerprint)?.model)
            container.addSubview(viewer.transport.webView)
            try await waitUntil({ viewer.phase == .connected }, timeout: .seconds(15))
            let incoming = try XCTUnwrap(host.incomingRegisteredSession(for: client.ownFingerprint))
            try await waitUntil { incoming.phase == .connected }
            XCTAssertTrue(viewer.usesServerSignaling && incoming.usesServerSignaling)
            XCTAssertEqual(viewer.usingIncrementalICE, backend != "node-v1")
            viewer.draft = "handshake-ok"
            await viewer.send()
            try await waitUntil { incoming.messages.last?.text == "handshake-ok" }
            await home.disconnect(host.ownFingerprint)
        }
        XCTAssertTrue(mailbox.offers.isEmpty && mailbox.answers.isEmpty && mailbox.fetchedPairs.isEmpty)
        let error = await client.unregisterDevice(host.ownFingerprint)
        XCTAssertNil(error)
        XCTAssertNil(try SignalingBook.load(clientKey).destinations[host.ownFingerprint])
    }

    func testLegacyServerUsesFullExchangeOnOriginalSocket() async throws {
        try await exerciseSignalingServer(role: .phone, fixture: .oldServer)
    }

    func testInterruptedTrickleRetriesWithFreshIDOnSameService() async throws {
        try await exerciseSignalingServer(role: .phone, fixture: .interrupt)
    }

    func testLegacyListenerGetsOnlyFullOfferOnSameSocket() async throws {
        try await exerciseSignalingServer(role: .phone, fixture: .oldListener)
    }

    func testAckWithoutAnswerRetriesOnceWithFullOffer() async throws {
        try await exerciseSignalingServer(role: .phone, fixture: .lostAnswer)
    }

    func testLoopbackSignalingTriesFullDirectBeforeCoturn() async throws {
        guard let port = ProcessInfo.processInfo.environment["JIKA_TEST_COTURN_PORT"].flatMap(UInt16.init) else {
            throw XCTSkip("Requires a local coturn fixture with TURN REST authentication")
        }
        try await exerciseSignalingServer(role: .phone, fixture: .lostAnswer, turnPort: port)
    }

    func testMacLoopbackSignalingTriesFullDirectBeforeCoturn() async throws {
        guard let port = ProcessInfo.processInfo.environment["JIKA_TEST_COTURN_PORT"].flatMap(UInt16.init) else {
            throw XCTSkip("Requires a local coturn fixture with TURN REST authentication")
        }
        try await exerciseSignalingServer(role: .mac, fixture: .lostAnswer, turnPort: port)
    }

    func testAppSwitchWhileWaitingForLastICEBatchStillReconnects() async throws {
        try await exerciseSignalingServer(role: .phone, fixture: .lostICE)
    }

    private enum SignalFixture {
        case normal, oldServer, oldListener, interrupt, lostAnswer, lostICE

        var backend: String {
            switch self {
            case .normal, .interrupt: "node"
            case .oldServer: "node-v1"
            case .oldListener: "node-v1-host"
            case .lostAnswer: "node-lose-answer"
            case .lostICE: "node-lose-ice"
            }
        }
    }

    private func exerciseSignalingServer(role: SessionModel.Role, fixture: SignalFixture = .normal,
                                         turnPort: UInt16? = nil) async throws {
        let mailbox = TestCloudMailbox()
        let (client, host) = try devices(using: mailbox, initiatorRole: role)
        if let turnPort {
            try MacTURNStore(defaults: host.cloudPreferences).save(
                .sharedSecret(urls: ["turn:127.0.0.1:\(turnPort)?transport=tcp"], secret: "jika-loopback-fixture"), enabled: true)
        }
        let home = OutgoingConnections(setup: client, localDiscovery: nil)
        let reception = OutgoingConnections(setup: host, localDiscovery: nil)
        defer { withExtendedLifetime(reception) {} }
        for model in [client, host] {
            ConnectionRoute.icloud.setEnabled(false, in: model.cloudPreferences)
            ConnectionRoute.apns.setEnabled(false, in: model.cloudPreferences)
            ConnectionRoute.signaling.setEnabled(true, in: model.cloudPreferences)
        }
        if fixture == .lostAnswer {
            ConnectionRoute.icloud.setEnabled(true, in: client.cloudPreferences)
            client.personalDevices = [PersonalDevice(id: host.ownFingerprint, name: "Host", kind: .mac)]
            XCTAssertEqual(client.preferredAppleRoute(for: host.ownFingerprint), .cloud)
        }
        let endpoint: URL
        let process = Process(), input = Pipe()
        let live = fixture == .normal && turnPort == nil &&
            ProcessInfo.processInfo.environment["JIKA_TEST_SIGNALING_SERVICE"] == "development"
        if live {
            endpoint = SignalingServer.official
            XCTAssertEqual(endpoint.host, "jika-signal-dev.hideden.dev")
        } else {
            let service = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("jika-signaling")
            let file = FileManager.default
            let executables = ["/opt/homebrew/opt/node@24/bin/node", "/opt/homebrew/bin/node", "/usr/local/bin/node"]
            guard file.fileExists(atPath: service.appendingPathComponent("node_modules/miniflare").path),
                  let node = executables.first(where: file.isExecutableFile(atPath:)) else {
                throw XCTSkip("Run npm ci in jika-signaling and install Node.js 24 for the local server test.")
            }
            let port = Int.random(in: 49152...65000)
            endpoint = try SignalingServer.endpoint("ws://127.0.0.1:\(port)/v1/signal")
            let allowed = try host.signalHostCard(for: endpoint)
            process.executableURL = URL(fileURLWithPath: node)
            process.currentDirectoryURL = service
            process.arguments = ["test/loopback.js", fixture.backend, allowed.card.room, String(port)]
            process.environment = ["PATH": "/usr/bin:/bin", "TMPDIR": NSTemporaryDirectory(), "HOME": NSHomeDirectory()]
            let output = Pipe()
            process.standardInput = input
            process.standardOutput = output
            try process.run()
            let url = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard url == endpoint.absoluteString else {
                if process.isRunning { process.terminate() }
                return XCTFail("The loopback signaling fixture did not start")
            }
        }
        defer {
            if process.isRunning { process.terminate() }
            ConnectionRoute.signaling.setEnabled(false, in: host.cloudPreferences)
        }
        if !live {
            let card = try host.signalHostCard(for: endpoint)
            let alternate = try host.signalHostCard(for: SignalingServer.endpoint("elsewhere.example.org"))
            XCTAssertNotEqual(alternate.card.room, card.card.room)
            XCTAssertEqual(try host.signalHostCard(for: endpoint).card.room, card.card.room)
            // A self-hosted allowlist mismatch must produce a configuration
            // error. Once admitted, a missing listener has a different remedy.
            let wrong = Curve25519.Signing.PrivateKey()
            let socket = try SignalSocket(endpoint: endpoint, room: SignalSocket.encode(wrong.publicKey.rawRepresentation))
            defer { socket.close() }
            do {
                try await socket.listen(key: wrong, peers: [])
                XCTFail("Unexpected admission of another room")
            } catch {
                XCTAssertEqual(SignalingProblem.transport(error), .access)
            }
            let token = "PLS1." + Data(repeating: 0, count: 180).base64EncodedString()
            do {
                _ = try await SignalSocket.exchange(endpoint: endpoint, room: card.card.room,
                    invite: card.card.invite, signal: token, key: .init(), onAck: { XCTFail("Unexpected ack") })
                XCTFail("Unexpected answer without a listener")
            } catch {
                XCTAssertEqual(SignalingProblem.transport(error), .offline)
            }
            try client.saveCustomExchangeServer(endpoint)
            try client.saveSignalDestination(code: card.code)
            try host.saveCustomExchangeServer(endpoint)
        }
        XCTAssertEqual(client.preferredOutgoingSignaling(for: host.ownFingerprint), .signaling)
        host.enableConcurrentRegisteredReception()
        try await waitUntil({ host.signalStatus == .listening }, timeout: .seconds(15))
        var reconnects = 0
        let changes = host.$signalStatus.sink { status in if status == .connecting { reconnects += 1 } }
        defer { changes.cancel() }
        host.refreshSignalReception()
        host.connectionRoutesDidChange()
        var stages = Set<Int>()
        try await withLoopbackDevices([client, host]) {
            let container = try XCTUnwrap(host.transport.webView.superview)
            let mount = host.$incomingRegisteredSessions.sink { sessions in
                for session in sessions where session.transport.webView.superview == nil {
                    session.transport.webView.frame = CGRect(x: 0, y: 0, width: 100, height: 80)
                    container.addSubview(session.transport.webView)
                }
            }
            defer { mount.cancel() }
            let link = try XCTUnwrap(home.connect(to: host.ownFingerprint))
            let viewer = link.model
            var progressFinished = false
            var relaySteps: [ConnectionProgress.RelayStep] = []
            var lastStep = 0
            // Observe every main-actor invalidation, including the old transport's
            // .ended -> .resetting -> .idle sequence between signed exchanges.
            let presentation = home.objectWillChange.sink { _ in
                guard turnPort != nil, !progressFinished else { return }
                if viewer.phase == .connected {
                    progressFinished = true
                    return
                }
                XCTAssertTrue(home.showsConnectionDetail(for: link))
                guard let progress = home.displayedProgress(for: link) else {
                    return XCTFail("Transient disconnect or spinner during TURN handoff")
                }
                // A lost incremental answer restarts full ICE before the relay handoff.
                guard progress.tryingTURN || !relaySteps.isEmpty else { return }
                if let step = progress.relayStep, relaySteps.last != step { relaySteps.append(step) }
                XCTAssertGreaterThanOrEqual(progress.displayStep, lastStep)
                lastStep = progress.displayStep
            }
            defer { presentation.cancel() }
            viewer.transport.webView.frame = CGRect(x: 0, y: 0, width: 100, height: 80)
            container.addSubview(viewer.transport.webView)
            var retryStages = [Bool]()
            let observe = viewer.$connectionProgress.sink { if let value = $0 { stages.insert(value.stage.rawValue) } }
            var interrupted: UUID?
            var ids = Set<UUID>()
            var attempts = [Bool]()
            var offers = Set<UUID>()
            let changes = viewer.$phase.sink { next in
                if next == .awaitingAnswer, let id = viewer.offerID {
                    attempts.append(viewer.usingIncrementalICE)
                    offers.insert(id)
                    retryStages.append(viewer.connectionProgress?.tryingTURN == true)
                }
                guard next == .connecting, let current = viewer.offerID else { return }
                ids.insert(current)
                if fixture == .interrupt && viewer.usingIncrementalICE && interrupted == nil {
                    interrupted = current
                    Task { @MainActor in
                        guard viewer.phase == .connecting, viewer.offerID == current else { return }
                        viewer.transport.webViewWebContentProcessDidTerminate(viewer.transport.webView)
                    }
                }
            }
            defer { observe.cancel(); changes.cancel() }
            let retry = fixture == .interrupt || fixture == .lostAnswer
            if turnPort != nil {
                try await waitUntil { viewer.phase == .awaitingAnswer && viewer.usingIncrementalICE }
                try await interruptDirectICE(viewer, withRelay: true)
            }
            let expected = turnPort != nil ? [true, false, false, false] :
                fixture == .oldListener || retry ? [true, false] : [fixture != .oldServer]
            try await waitUntil({ viewer.phase == .connected || (viewer.phase == .ended && (!retry || viewer.error != nil)) },
                                timeout: .seconds(30))
            guard viewer.phase == .connected else { return XCTFail(viewer.error ?? "Connection ended") }
            progressFinished = true
            if turnPort != nil {
                XCTAssertEqual(relaySteps, [.request, .connect])
                XCTAssertEqual(retryStages, [false, false, true, true])
            }
            XCTAssertEqual(attempts, expected)
            XCTAssertEqual(offers.count, expected.count)
            XCTAssertEqual(ids.count, turnPort != nil ? 3 : fixture == .interrupt ? 2 : 1)
            XCTAssertEqual(interrupted != nil, fixture == .interrupt)
            XCTAssertEqual(viewer.forceFullExchange, retry)
            XCTAssertEqual(viewer.phase, .connected, viewer.error ?? "")
            if fixture == .lostICE {
                // A direct pair succeeded, but the caller never got the end of
                // the peer's candidate stream. Interrupt it before the timeout.
                let first = try XCTUnwrap(viewer.offerID)
                XCTAssertTrue(home.isStartingConnection(to: host.ownFingerprint))
                home.clientWillResignActive()
                home.clientDidEnterBackground()
                viewer.transport.webViewWebContentProcessDidTerminate(viewer.transport.webView)
                XCTAssertEqual(viewer.phase, .ended)
                home.clientDidBecomeActive()
                try await waitUntil { viewer.phase == .connected && viewer.offerID != first }
                XCTAssertEqual(attempts, [true, true])
                XCTAssertEqual(offers.count, 2)
            }
            let incoming = try XCTUnwrap(host.incomingRegisteredSession(for: client.ownFingerprint))
            try await waitUntil({ incoming.phase == .connected })
            XCTAssertEqual(incoming.registeredConnectionRoute, .signaling)
            XCTAssertEqual(viewer.registeredConnectionRoute, .signaling)
            XCTAssertEqual(incoming.usingIncrementalICE, expected.last == true)
            XCTAssertEqual(viewer.usingIncrementalICE, expected.last == true)
            XCTAssertEqual(incoming.peerPublicKeys?.fingerprint, client.ownFingerprint)
            XCTAssertEqual(viewer.peerPublicKeys?.fingerprint, host.ownFingerprint)
            XCTAssertTrue(stages.contains(ConnectionProgress.Stage.acknowledged.rawValue))
            XCTAssertTrue(stages.contains(ConnectionProgress.Stage.receivedAnswer.rawValue))
            let path = try await viewer.transport.connectionStatistics()
            if turnPort != nil {
                XCTAssertEqual(path.localCandidate?.candidateType, "relay")
                XCTAssertFalse(path.hasDirectUDPCandidatePair)
                XCTAssertTrue(path.usesTURN)
                XCTAssertTrue(viewer.usingTURN && incoming.usingTURN)
            } else {
                XCTAssertTrue(path.hasDirectUDPCandidatePair)
            }
            XCTAssertEqual(reconnects, 0)
            // Losing the listener socket alone must not end the established WebRTC channel.
            host.stopSignalReception()
            XCTAssertEqual(host.signalStatus, .off)
            if process.isRunning {
                try input.fileHandleForWriting.close()
                process.waitUntilExit()
                XCTAssertEqual(process.terminationStatus, 0)
            }
            viewer.draft = "after-listener-stop"
            await viewer.send()
            try await waitUntil({ incoming.messages.contains { $0.text == "after-listener-stop" && !$0.outgoing } })
            incoming.draft = "direct-reply"
            await incoming.send()
            try await waitUntil({ viewer.messages.contains { $0.text == "direct-reply" && !$0.outgoing } })
            XCTAssertTrue(mailbox.offers.isEmpty)
            XCTAssertTrue(mailbox.answers.isEmpty)
            XCTAssertTrue(mailbox.fetchedPairs.isEmpty)
            ConnectionRoute.signaling.setEnabled(false, in: client.cloudPreferences)
            try await waitUntil({ viewer.phase == .idle })
            await home.disconnect(host.ownFingerprint)
            await incoming.reset()
        }
    }
    #endif


    #if DEBUG
    /// Opt-in integration run. The iPhone simulator and Mac test processes
    /// exchange only standard pairing codes and test synchronization flags.
    func testCrossPlatformSignaling() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let id = env["JIKA_SIGNAL_TEST_ID"], UUID(uuidString: id) != nil,
              let path = env["JIKA_SIGNAL_SIMULATOR_TEMP"], path.contains("/CoreSimulator/Devices/"),
              path.hasSuffix("/tmp"), env["JIKA_TEST_SIGNALING_SERVICE"] == (env["JIKA_HANDSHAKE_TEST"] == "local-worker" ? "local" : "development") else {
            throw XCTSkip("Requires a coordinated Mac and simulator development-server run")
        }
        let shared = URL(fileURLWithPath: path).appendingPathComponent("jika-test-" + id)
        let reconnects = min(20, max(0, Int(env["JIKA_SIGNAL_RECONNECTS"] ?? "") ?? 0))
        let stunDelay = min(1000, max(0, Int(env["JIKA_STUN_DELAY_MS"] ?? "") ?? 0))
        let firstGap = min(3600000, max(0, Int(env["JIKA_SIGNAL_FIRST_GAP_MS"] ?? "") ?? 150))
        func waitForProbe(_ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(40)
            while !condition() {
                guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
                try await Task.sleep(for: .milliseconds(2))
            }
        }
        let idle = min(3600, max(0, Int(env["JIKA_SIGNAL_IDLE_SECONDS"] ?? "") ?? 0))
        let file = FileManager.default
        func write(_ key: String, _ text: String) throws {
            try file.createDirectory(at: shared, withIntermediateDirectories: true)
            try Data(text.utf8).write(to: shared.appendingPathComponent(key), options: .atomic)
        }
        func read(_ key: String) async throws -> String {
            let url = shared.appendingPathComponent(key)
            let limit = key == "ready" ? idle + 45 : 40
            try await waitUntil({ file.fileExists(atPath: url.path) }, timeout: .seconds(limit))
            return try String(contentsOf: url, encoding: .utf8)
        }
        let (identity, prefs) = try device(defaultRoutes: true)
        for route in ConnectionRoute.allCases where route != .signaling { route.setEnabled(false, in: prefs) }
        XCTAssertNil(prefs.object(forKey: ConnectionRoute.signaling.preferenceKey))
        XCTAssertTrue(ConnectionRoute.signaling.isEnabled(in: prefs))
        let mailbox = TestCloudMailbox()
        let testGrants = env["JIKA_TEST_PUSH_GRANTS"] == "1" && env["JIKA_HANDSHAKE_TEST"] == "local-worker"
        let liveGrants = env["JIKA_TEST_LIVE_GRANTS"] == "1" && env["JIKA_HANDSHAKE_TEST"] == "local-worker"
        let routes = TestPushRoutes()
        let model = SessionModel(role: .current, identityProvider: { identity }, cloudStore: mailbox,
                                 cloudPreferences: prefs, pushRouteStore: routes,
                                 sendPush: { _, _, _, _ in XCTFail("Unexpected APNs") },
                                 sendAnswer: { _, _, _, _, _ in XCTFail("Unexpected APNs") },
                                 sendRegistrationPush: { _ in XCTFail("Unexpected enrollment APNs") })
        if testGrants || (liveGrants && model.role == .mac) {
            ConnectionRoute.apns.setEnabled(true, in: prefs)
            model.updatePushDeviceToken(Data(repeating: model.role == .mac ? 1 : 2, count: 32))
        }
        let home = OutgoingConnections(setup: model, localDiscovery: nil)
        defer { ConnectionRoute.signaling.setEnabled(false, in: prefs); withExtendedLifetime(home) {} }
        XCTAssertEqual(SignalingServer.official.host, "jika-signal-dev.hideden.dev")
        let pairing = env["JIKA_HANDSHAKE_TEST"] ?? "prepaired"
        let useWorker = pairing == "local-worker"
        let turnPort = useWorker ? env["JIKA_TEST_COTURN_PORT"].flatMap(UInt16.init) : nil
        var expectedEndpoint = SignalingServer.official
        #if os(macOS)
        if let turnPort {
            try MacTURNStore(defaults: prefs).save(
                .sharedSecret(urls: ["turn:127.0.0.1:\(turnPort)?transport=udp"],
                              secret: XCTUnwrap(env["JIKA_TEST_COTURN_SECRET"])), enabled: true)
        }
        var stopWorker: (() -> Void)?
        defer { stopWorker?() }
        #endif
        if pairing == "official" || useWorker {
            // Only the temporary invitation and the displayed comparison go
            // through the fixture. All pairing messages pass through the server.
            XCTAssertTrue(model.registeredPeerFingerprints.isEmpty)
            let registration: HandshakeRegistration
            #if os(macOS)
            if useWorker { try model.selectExchangeServer(.custom) }
            _ = try await read("phone")
            if useWorker {
                let (endpoint, stop) = try startPairingFixture(host: model, backend: "cloudflare")
                stopWorker = stop
                expectedEndpoint = endpoint
                try model.saveCustomExchangeServer(endpoint)
            }
            model.enableConcurrentRegisteredReception()
            registration = try model.issueHandshake()
            try await waitUntil({ registration.state == .inviting }, timeout: .seconds(20))
            try write("mac", registration.invitation.code)
            #else
            try write("phone", "ready")
            let invitation = try await read("mac")
            if useWorker {
                let url = try HandshakeInvite(code: invitation).card.endpoint
                guard url.host == "127.0.0.1", url.scheme == "ws" else { throw SignalingProblem.address }
                expectedEndpoint = url
            }
            let reviewed = try model.previewHandshake(invitation, reviewDifferentServer: true)
            XCTAssertEqual(reviewed.card.endpoint, expectedEndpoint)
            registration = try model.joinHandshake(invitation, reviewedEndpoint: expectedEndpoint)
            #endif
            defer { registration.cancel() }
            try await waitUntil({
                if case .comparing = registration.state { return true }
                return model.handshakeRegistration == nil
            }, timeout: .seconds(20))
            guard case .comparing(let check) = registration.state else { return XCTFail("Missing comparison") }
            #if os(macOS)
            try write("mac-check", check)
            let other = try await read("phone-check")
            #else
            try write("phone-check", check)
            let other = try await read("mac-check")
            #endif
            guard check == other else { return XCTFail("Mismatched proof") }
            XCTAssertTrue(model.registeredPeerFingerprints.isEmpty)
            let approvalDelay = min(45, max(0, Int(env["JIKA_HANDSHAKE_APPROVAL_DELAY"] ?? "") ?? 0))
            #if os(macOS)
            var refusedCaller: SessionModel?
            if env["JIKA_EXCHANGE_TWO_CALLERS"] == "1" {
                let (extraKey, extraPrefs) = try device()
                for route in ConnectionRoute.allCases { route.setEnabled(route == .signaling, in: extraPrefs) }
                let extra = SessionModel(role: .phone, identityProvider: { extraKey }, cloudStore: mailbox,
                    cloudPreferences: extraPrefs, pushRouteStore: TestPushRoutes(),
                    sendPush: { _, _, _, _ in XCTFail("Unexpected APNs") },
                    sendAnswer: { _, _, _, _, _ in XCTFail("Unexpected APNs") })
                if useWorker { try extra.saveCustomExchangeServer(expectedEndpoint) }
                let second = try extra.joinHandshake(registration.invitation.code)
                defer { second.cancel() }
                try await waitUntil({ if case .failed = second.state { return true }; return false },
                                    timeout: .seconds(10))
                XCTAssertEqual(second.state, .failed(HandshakeIssue.inUse.localizedDescription))
                XCTAssertTrue(extra.registeredPeerFingerprints.isEmpty)
                refusedCaller = extra
            }
            if approvalDelay > 0 {
                try await Task.sleep(for: .seconds(approvalDelay))
            }
            XCTAssertTrue(model.registeredPeerFingerprints.isEmpty)
            XCTAssertTrue(registration.state == .comparing(check))
            #endif
            registration.confirm()
            try await waitUntil({ model.handshakeRegistration == nil }, timeout: .seconds(20 + approvalDelay))
            guard registration.state == .complete else {
                if case .failed(let error) = registration.state { return XCTFail("Pairing failed: \(error)") }
                return XCTFail("Pairing did not finish")
            }
            XCTAssertEqual(model.registeredPeerFingerprints.count, 1)
            XCTAssertEqual(model.signalBook.usesOfficial, model.role != .mac || !useWorker)
            let peer = try XCTUnwrap(model.registeredPeerFingerprints.first)
            let route = try routes.route(for: peer, direction: model.role == .mac ? .incoming : .outgoing)
            XCTAssertEqual(route?.usesBilateralPush ?? false, testGrants)
            #if os(macOS)
            if let refusedCaller {
                let reused = try refusedCaller.joinHandshake(registration.invitation.code)
                defer { reused.cancel() }
                try await waitUntil({ if case .failed = reused.state { return true }; return false },
                                    timeout: .seconds(12))
                XCTAssertTrue(refusedCaller.registeredPeerFingerprints.isEmpty)
                XCTAssertEqual(model.registeredPeerFingerprints.count, 1)
                print("JIKA_EXCHANGE_REUSE_REJECTED", pairing)
            }
            #endif
            print("JIKA_HANDSHAKE_COMPLETE", pairing)
        } else {
            #if os(macOS)
            try model.savePairingCode(await read("phone"))
            try write("mac", model.ownCode)
            #else
            try write("phone", model.ownCode)
            try model.savePairingCode(await read("mac"))
            #endif
        }
        try await withLoopbackDevices([model], stunDelayMS: stunDelay) {
            let container = try XCTUnwrap(model.transport.webView.superview)
            #if os(macOS)
            model.enableConcurrentRegisteredReception()
            let mount = model.$incomingRegisteredSessions.sink { sessions in
                for session in sessions where session.transport.webView.superview == nil {
                    session.transport.webView.frame = CGRect(x: 0, y: 0, width: 100, height: 80)
                    container.addSubview(session.transport.webView)
                }
            }
            defer { mount.cancel() }
            XCTAssertEqual(model.signalBook.receiver?.endpoint, expectedEndpoint)
            let phone = try XCTUnwrap(model.registeredPeerFingerprints.first)
            try await waitUntil({ model.signalStatus == .listening }, timeout: .seconds(15))
            // Only the official server allocates independent per-pair rooms.
            var otherID: String?
            if !useWorker {
                let (other, _) = try device(defaultRoutes: true)
                try other.pair(with: model.ownCode)
                try model.savePairingCode(other.pairingCode)
                otherID = other.fingerprint
                XCTAssertEqual(model.signalStatus, .connecting)
                try await waitUntil({ model.signalStatus == .listening }, timeout: .seconds(15))
            }
            var resets = 0
            let changes = model.$signalStatus.sink { if $0 != .listening { resets += 1 } }
            defer { changes.cancel() }
            if let otherID {
                let removalError = await model.unregisterDevice(otherID)
                XCTAssertNil(removalError)
                XCTAssertEqual(model.registeredPeerFingerprints, [phone])
                XCTAssertEqual(resets, 0)
            }
            if idle > 0 {
                try await Task.sleep(for: .seconds(idle))
                XCTAssertEqual(resets, 0)
            }
            try write("ready", "ok")
            for trial in 0...reconnects {
                let probe = "probe-\(trial)"
                // Avoid running the 2 ms probe loop during a long background interval.
                if trial == 1 && firstGap > 1000 {
                    try await Task.sleep(for: .milliseconds(firstGap - 500))
                }
                try await waitForProbe { model.incomingRegisteredSession(for: phone)?.messages.contains { !$0.outgoing && $0.text == probe } == true }
                let incoming = try XCTUnwrap(model.incomingRegisteredSession(for: phone))
                XCTAssertEqual(incoming.phase, .connected)
                XCTAssertTrue(incoming.usesServerSignaling)
                incoming.draft = "reply-\(trial)"
                await incoming.send()
                let report = try await incoming.transport.connectionStatistics(includeLANAddresses: false)
                XCTAssertTrue(turnPort == nil ? report.hasDirectUDPCandidatePair : report.usesTURN && incoming.usingTURN)
                print("JIKA_SIGNAL_PEER", trial, incoming.usingIncrementalICE, incoming.recentRouteHint != nil)
            }
            let peer = try XCTUnwrap(model.incomingRegisteredSession(for: phone))
            XCTAssertTrue(peer.usesServerSignaling)
            let path = try await peer.transport.connectionStatistics()
            XCTAssertTrue(turnPort == nil ? path.hasDirectUDPCandidatePair : path.usesTURN)
            model.stopSignalReception()
            XCTAssertEqual(model.signalStatus, .off)
            try write("stopped", "ok")
            try await waitUntil({ peer.messages.contains { $0.text == "from-ios" && !$0.outgoing } })
            if liveGrants {
                try await waitUntil { model.routeState(.apns, for: phone, incoming: true) == .configured }
                XCTAssertNil(try routes.route(for: phone, direction: .outgoing))
                XCTAssertEqual(routes.saves, 1)
                print("JIKA_PUSH_SETUP_COMPLETE host")
            }
            peer.draft = "from-mac"
            await peer.send()
            _ = try await read("done")
            await peer.reset()
            #else
            let mac = try XCTUnwrap(model.registeredPeerFingerprints.first)
            _ = try await read("ready")
            XCTAssertEqual(model.signalBook.destinations.isEmpty, !useWorker)
            XCTAssertEqual(model.signalEndpoint(for: mac), expectedEndpoint)
            let firstStart = ProcessInfo.processInfo.systemUptime
            let viewer = try XCTUnwrap(home.connect(to: mac)?.model)
            viewer.transport.webView.frame = CGRect(x: 0, y: 0, width: 100, height: 80)
            container.addSubview(viewer.transport.webView)
            if turnPort != nil {
                try await waitForProbe { viewer.phase == .awaitingAnswer }
                try await interruptDirectICE(viewer, withRelay: true, realTimeout: true)
            }
            for trial in 0...reconnects {
                var started = firstStart
                if trial > 0 {
                    let previous = try XCTUnwrap(viewer.offerID)
                    try await Task.sleep(for: .milliseconds(250))
                    home.clientWillResignActive()
                    home.clientDidEnterBackground()
                    // Inject the same WebKit loss as the app-return regression test.
                    // This does not claim to suspend a real device or to change its NAT.
                    viewer.transport.webViewWebContentProcessDidTerminate(viewer.transport.webView)
                    XCTAssertTrue(viewer.transport.connectionWasInterrupted)
                    XCTAssertEqual(viewer.phase, .ended)
                    try await Task.sleep(for: .milliseconds(trial == 1 ? firstGap : 150))
                    started = ProcessInfo.processInfo.systemUptime
                    home.clientDidBecomeActive()
                    try await waitForProbe { viewer.phase == .connected && viewer.offerID != previous }
                } else {
                    try await waitForProbe { viewer.phase == .connected }
                }
                let connected = ProcessInfo.processInfo.systemUptime
                viewer.draft = "probe-\(trial)"
                await viewer.send()
                try await waitForProbe { viewer.messages.contains { !$0.outgoing && $0.text == "reply-\(trial)" } }
                let end = ProcessInfo.processInfo.systemUptime
                XCTAssertTrue(viewer.usesServerSignaling)
                let report = try await viewer.transport.connectionStatistics(includeLANAddresses: false)
                XCTAssertTrue(turnPort == nil ? report.hasDirectUDPCandidatePair : report.usesTURN && viewer.usingTURN)
                print("JIKA_SIGNAL_MS", trial, viewer.usingIncrementalICE, viewer.recentRouteHint != nil,
                      (connected - started) * 1000, (end - started) * 1000)
            }
            _ = try await read("stopped")
            if liveGrants {
                let original = model.mcpRegistration(for: mac)
                XCTAssertEqual(model.routeState(.apns, for: mac), .off)
                ConnectionRoute.apns.setEnabled(true, in: prefs)
                XCTAssertEqual(model.routeState(.apns, for: mac), .notSetUp)
                model.updatePushDeviceToken(Data(repeating: 2, count: 32))
                try await waitUntil { model.preferredAppleRoute(for: mac) == .push }
                XCTAssertEqual(model.routeState(.apns, for: mac), .configured)
                XCTAssertEqual(model.mcpRegistration(for: mac), original)
                XCTAssertNil(try routes.route(for: mac, direction: .incoming))
                XCTAssertEqual(routes.saves, 1)
                print("JIKA_PUSH_SETUP_COMPLETE viewer")
            }
            viewer.draft = "from-ios"
            await viewer.send()
            try await waitUntil({ viewer.messages.contains { $0.text == "from-mac" && !$0.outgoing } })
            try write("done", "ok")
            await home.disconnect(mac)
            #endif
        }
        XCTAssertTrue(mailbox.offers.isEmpty && mailbox.answers.isEmpty && mailbox.fetchedPairs.isEmpty)
    }
    #endif

    func testHotspotGeneratesBothWebKitDescriptionsWithOnlyTheSignalingIP() async throws {
        let (phone, mac) = try devices(using: TestCloudMailbox())
        let addresses = try localHotspotFixture()
        try await withLoopbackDevices([phone, mac]) {
            let offer = try await phone.transport.createOffer(stunURL: "invalid", hotspotAddresses: addresses)
            let answer = try await mac.transport.createAnswer(sdp: offer, stunURL: "invalid", hotspotAddresses: addresses)
            for sdp in [offer, answer] {
                let candidates = sdp.split(whereSeparator: { $0.isNewline }).filter { $0.hasPrefix("a=candidate:") }
                XCTAssertFalse(candidates.isEmpty)
                for line in candidates {
                    let fields = line.split(separator: " ")
                    XCTAssertEqual(fields.count, 8)
                    XCTAssertEqual(fields[2], "udp")
                    XCTAssertEqual(String(fields[4]), addresses.local)
                    XCTAssertEqual(fields[7], "host")
                }
            }
            try await phone.transport.acceptAnswer(sdp: answer)
            await phone.reset()
            await mac.reset()
        }
    }

    #if os(macOS)
    func testHotspotExchangeOpensRegisteredDataChannelWithoutCloudOrSTUN() async throws {
        try await assertDirectDataChannel(route: .hotspot, initiatorRole: .phone)
    }

    func testAllowedLANExchangeOpensRegisteredMacToMacDataChannelWithoutCloudOrSTUN() async throws {
        try await assertDirectDataChannel(route: .sameNetwork, initiatorRole: .mac)
    }

    func testLANCheckConnectsDuoAndAddsPushWithoutOtherRoutes() async throws {
        let mailbox = TestCloudMailbox()
        mailbox.check = { XCTFail("A LAN-only connection must not contact iCloud") }
        let (phone, host) = try devices(using: mailbox)
        for device in [phone, host] {
            ConnectionRoute.icloud.setEnabled(false, in: device.cloudPreferences)
            ConnectionRoute.lan.setEnabled(true, in: device.cloudPreferences)
        }
        ConnectionRoute.apns.setEnabled(false, in: phone.cloudPreferences)
        host.enableConcurrentRegisteredReception()
        host.updatePushDeviceToken(Data(repeating: 7, count: 32))
        let addresses = try localHotspotFixture()
        var allowed = false
        let home = OutgoingConnections(setup: phone, localDiscovery: .init(
            availableRoutes: { allowed ? [.sameNetwork] : [] },
            connect: { link, route in
                XCTAssertTrue(allowed)
                XCTAssertEqual(route, .sameNetwork)
                return await link.model.connectUsingLocal(to: link.id, addresses: addresses, route: route) { offer in
                    link.model.localOfferDidSend(offer)
                    return try await host.answerLocalOffer(offer, addresses: addresses, route: route)
                }
            }, refreshLAN: { await Task.yield(); allowed = true }))
        let id = host.ownFingerprint
        XCTAssertTrue(home.availableLocalRoutes.isEmpty)
        XCTAssertTrue(home.canConnect(to: id))
        XCTAssertNil(phone.preferredOutgoingSignaling(for: id))
        try await withLoopbackDevices([phone, host]) {
            let container = try XCTUnwrap(host.transport.webView.superview)
            let observer = host.$incomingRegisteredSessions.sink { arrivals in
                for arrival in arrivals where arrival.transport.webView.superview == nil {
                    container.addSubview(arrival.transport.webView)
                }
            }
            defer { observer.cancel() }
            let link = try XCTUnwrap(home.connect(to: id))
            container.addSubview(link.model.transport.webView)
            try await waitUntil { link.model.phase == .connected && link.model.terminalChannelReady }
            XCTAssertEqual(link.model.registeredConnectionRoute, .lan)
            XCTAssertEqual(phone.routeState(.apns, for: id), .off)
            XCTAssertEqual(host.routeState(.apns, for: phone.ownFingerprint, incoming: true), .notSetUp)
            ConnectionRoute.apns.setEnabled(true, in: phone.cloudPreferences)
            phone.updatePushDeviceToken(Data(repeating: 8, count: 32))
            try await waitUntil { phone.preferredAppleRoute(for: id) == .push }
            XCTAssertEqual(phone.routeState(.apns, for: id), .configured)
            XCTAssertEqual(host.routeState(.apns, for: phone.ownFingerprint, incoming: true), .configured)
            XCTAssertEqual(link.model.registeredConnectionRoute, .lan)
            XCTAssertTrue(mailbox.offers.isEmpty && mailbox.answers.isEmpty && mailbox.fetchedPairs.isEmpty)
            await home.disconnect(id)
            await host.reset()
        }
    }

    func testLANReceptionKeepsFirstClientConnectedWhenSecondClientJoins() async throws {
        let store = TestCloudMailbox()
        let (first, host) = try devices(using: store)
        let (secondIdentity, secondPreferences) = try device()
        try secondIdentity.pair(with: host.ownCode)
        let second = SessionModel(role: .mac, identityProvider: { secondIdentity }, cloudStore: store,
                                  cloudPreferences: secondPreferences, pushRouteStore: TestPushRoutes())
        try host.savePairingCode(second.ownCode)
        host.enableConcurrentRegisteredReception()
        for setup in [host, first, second] {
            ConnectionRoute.lan.setEnabled(true, in: setup.cloudPreferences)
            ConnectionRoute.icloud.setEnabled(false, in: setup.cloudPreferences)
        }
        let viewers = try [first, second].map { try XCTUnwrap($0.makeOutgoingSession(for: host.ownFingerprint)) }
        let addresses = try localHotspotFixture()

        try await withLoopbackDevices([host] + viewers) {
            let container = try XCTUnwrap(host.transport.webView.superview)
            let mount = host.$incomingRegisteredSessions.sink { sessions in
                for session in sessions where session.transport.webView.superview == nil {
                    container.addSubview(session.transport.webView)
                }
            }
            defer { mount.cancel() }
            for viewer in viewers {
                let connected = await viewer.connectUsingLocal(to: host.ownFingerprint, addresses: addresses, route: .sameNetwork) { offer in
                    try await host.answerLocalOffer(offer, addresses: addresses, route: .sameNetwork)
                }
                XCTAssertTrue(connected, viewer.error ?? "")
                try await waitUntil { host.incomingRegisteredSession(for: viewer.ownFingerprint)?.phase == .connected }
            }
            XCTAssertEqual(host.incomingRegisteredSessions.count, 2)
            for viewer in viewers {
                XCTAssertEqual(viewer.phase, .connected)
                XCTAssertEqual(viewer.localDirectRoute, .sameNetwork)
                let receiver = try XCTUnwrap(host.incomingRegisteredSession(for: viewer.ownFingerprint))
                XCTAssertEqual(receiver.localDirectRoute, .sameNetwork)
                viewer.draft = viewer.ownFingerprint
                await viewer.send()
                try await waitUntil { receiver.messages.last?.text == viewer.ownFingerprint }
            }
            XCTAssertTrue(store.offers.isEmpty && store.answers.isEmpty && store.fetchedPairs.isEmpty)
            for viewer in viewers { await viewer.reset() }
            await host.reset()
        }
    }

    func testRelaunchedViewerCanHandOffOnlyItsExactSessionAndReattachTheMacTab() async throws {
        let (setup, host) = try devices(using: TestCloudMailbox())
        let old = try XCTUnwrap(setup.makeOutgoingSession(for: host.ownFingerprint))
        let restored = try XCTUnwrap(setup.makeOutgoingSession(for: host.ownFingerprint))
        let delayed = try XCTUnwrap(setup.makeOutgoingSession(for: host.ownFingerprint))
        let addresses = try localHotspotFixture()
        host.enableConcurrentRegisteredReception()
        host.setReceiverTerminalEnabled(true, for: setup.ownFingerprint)
        let workspace = TerminalWorkspace(model: host)
        defer { workspace.closeAll() }
        let shell = ["SHELL": "/bin/sh", "PATH": "/bin:/usr/bin"]
        _ = try XCTUnwrap(workspace.createLocalTerminalForPeer(environment: shell))
        let selectedTab = try XCTUnwrap(workspace.createLocalTerminalForPeer(environment: shell))
        let tab = try XCTUnwrap(workspace.localTerminals.first { $0.id == selectedTab })
        try await withLoopbackDevices([host, old, restored, delayed]) {
            let container = try XCTUnwrap(host.transport.webView.superview)
            let mount = host.$incomingRegisteredSessions.sink { sessions in
                for session in sessions where session.transport.webView.superview == nil {
                    container.addSubview(session.transport.webView)
                }
            }
            defer { mount.cancel() }
            @MainActor func connect(_ viewer: SessionModel, replacing previous: UUID? = nil) async {
                viewer.replacingConnectionID = previous
                _ = await viewer.connectUsingLocal(to: host.ownFingerprint, addresses: addresses) { offer in
                    try await host.answerLocalOffer(offer, addresses: addresses)
                }
            }
            await connect(old)
            try await waitUntil { old.remoteTerminalAllowed && old.terminalChannelReady }
            old.openTerminal(columns: 80, rows: 24)
            try await waitUntil { old.terminalState == .active }
            old.selectRemoteTerminalTab(tab.id)
            try await waitUntil { old.terminalState == .active && old.selectedRemoteTerminalTabID == tab.id }
            let original = try XCTUnwrap(old.offerID)
            await connect(delayed, replacing: UUID())
            XCTAssertEqual(delayed.connectionRejectionReason, .alreadyConnected)
            XCTAssertEqual(host.incomingRegisteredSession(for: setup.ownFingerprint)?.offerID, original)
            await delayed.reset()

            host.setReceiverTerminalInputAllowed(false, for: setup.ownFingerprint)
            restored.preferredTerminalTabOnReconnect = tab.id
            await connect(restored, replacing: original)
            try await waitUntil { restored.remoteTerminalAllowed && restored.terminalChannelReady }
            restored.openTerminal(columns: 80, rows: 24)
            try await waitUntil { restored.terminalState == .active }
            XCTAssertEqual(restored.selectedRemoteTerminalTabID, tab.id)
            XCTAssertFalse(restored.remoteTerminalInputAllowed)
            XCTAssertEqual(workspace.localTerminals.count, 2)
            XCTAssertTrue(workspace.localTerminals.last === tab)
            XCTAssertEqual(host.incomingRegisteredSessions.count, 1)

            await connect(delayed, replacing: original)
            XCTAssertEqual(delayed.connectionRejectionReason, .alreadyConnected)
            XCTAssertEqual(host.incomingRegisteredSession(for: setup.ownFingerprint)?.offerID, restored.offerID)
            await old.reset()
            await restored.reset()
            await delayed.reset()
        }
    }

    private func assertDirectDataChannel(route: LocalDirectRoute, initiatorRole: SessionModel.Role) async throws {
        let store = TestCloudMailbox()
        let (setup, host) = try devices(using: store, initiatorRole: initiatorRole)
        route.connectionRoute.setEnabled(true, in: setup.cloudPreferences)
        route.connectionRoute.setEnabled(true, in: host.cloudPreferences)
        let client = try XCTUnwrap(setup.makeOutgoingSession(for: host.ownFingerprint))
        let addresses = try localHotspotFixture()
        host.enableConcurrentRegisteredReception()
        host.setReceiverTerminalEnabled(true, for: setup.ownFingerprint)
        host.setReceiverTerminalInputAllowed(false, for: setup.ownFingerprint)

        try await withLoopbackDevices([client, host]) {
            let container = try XCTUnwrap(host.transport.webView.superview)
            let mount = host.$incomingRegisteredSessions.sink { sessions in
                for session in sessions where session.transport.webView.superview == nil {
                    container.addSubview(session.transport.webView)
                }
            }
            defer { mount.cancel() }
            // If either side reads the external STUN setting, the offer will fail.
            client.stunAddress = "invalid"
            host.stunAddress = "invalid"
            let sent = await client.connectUsingLocal(to: host.ownFingerprint, addresses: addresses, route: route) { offer in
                XCTAssertTrue(offer.hasPrefix("PLS1."))
                XCTAssertEqual(client.connectionProgress?.stage, .sendingOffer)
                client.localOfferDidSend("previous offer")
                XCTAssertEqual(client.connectionProgress?.stage, .sendingOffer)
                client.localOfferDidSend(offer)
                XCTAssertEqual(client.connectionProgress?.stage, .waitingForAnswer)
                let answer = try await host.answerLocalOffer(offer, addresses: addresses, route: route)
                XCTAssertTrue(answer.hasPrefix("PLS1."))
                do {
                    _ = try await host.answerLocalOffer(offer, addresses: addresses, route: route)
                    XCTFail("Accepted the same local offer twice")
                } catch PairingError.replay {}
                return answer
            }
            XCTAssertTrue(sent)
            let receiver = try XCTUnwrap(host.incomingRegisteredSession(for: setup.ownFingerprint))
            try await waitUntil({ client.phase == .connected && receiver.phase == .connected }, timeout: .seconds(25))
            XCTAssertEqual(client.localDirectRoute, route)
            XCTAssertEqual(receiver.localDirectRoute, route)
            XCTAssertEqual(client.peerPublicKeys?.fingerprint, host.ownFingerprint)
            XCTAssertEqual(receiver.peerPublicKeys?.fingerprint, setup.ownFingerprint)
            try await waitUntil { client.remoteTerminalAllowed }
            XCTAssertFalse(client.remoteTerminalInputAllowed)
            client.draft = "over the hotspot"
            await client.send()
            try await waitUntil { receiver.messages.last?.text == "over the hotspot" }
            XCTAssertTrue(store.offers.isEmpty && store.answers.isEmpty && store.fetchedPairs.isEmpty)
            ConnectionRoute.icloud.setEnabled(false, in: host.cloudPreferences)
            host.connectionRoutesDidChange()
            XCTAssertEqual(receiver.phase, .connected)
            route.connectionRoute.setEnabled(false, in: host.cloudPreferences)
            host.connectionRoutesDidChange()
            XCTAssertNil(host.incomingRegisteredSession(for: setup.ownFingerprint))
            try await waitUntil { receiver.phase == .idle }
            await client.reset()
        }
    }

    func testHotspotReceptionRequiresARegisteredSigner() async throws {
        let (_, host) = try devices(using: TestCloudMailbox())
        host.enableConcurrentRegisteredReception()
        let (stranger, _) = try device()
        try stranger.pair(with: host.ownCode)
        let offer = try stranger.makeOffer(sdp: "v=0")
        do {
            let addresses = try XCTUnwrap(HotspotICEAddresses(local: "172.20.10.2", peer: "172.20.10.1"))
            _ = try await host.answerLocalOffer(offer.token, addresses: addresses)
            XCTFail("Accepted an unregistered sender")
        } catch {
            XCTAssertTrue(host.incomingRegisteredSessions.isEmpty)
        }
    }
    #endif

    func testOutgoingHomeConnectsToTwoMacsAndDisconnectsOnlyTheSelectedMac() async throws {
        let store = TestCloudMailbox()
        let (setup, firstMac) = try devices(using: store, initiatorRole: .current)
        let (secondKey, preferences) = try device()
        let secondMac = SessionModel(role: .mac, identityProvider: { secondKey }, cloudStore: store,
                                     cloudPollInterval: .milliseconds(25), cloudPreferences: preferences)
        try setup.savePairingCode(secondMac.ownCode)
        try secondMac.savePairingCode(setup.ownCode)
        setup.personalDevices = [
            PersonalDevice(id: firstMac.ownFingerprint, name: "Mac A", kind: .mac),
            PersonalDevice(id: secondMac.ownFingerprint, name: "Mac B", kind: .mac)
        ]
        let home = OutgoingConnections(setup: setup, localDiscovery: nil)
        #if os(macOS)
        XCTAssertTrue(setup.deviceListPeople.isEmpty)
        #endif
        try await withLoopbackDevices([setup, firstMac, secondMac]) {
            let container = try XCTUnwrap(setup.transport.webView.superview)
            firstMac.enableAutomaticCloudListening()
            secondMac.enableAutomaticCloudListening()
            defer {
                firstMac.stopCloudListening()
                secondMac.stopCloudListening()
            }
            let first = try XCTUnwrap(home.connect(to: firstMac.ownFingerprint))
            let second = try XCTUnwrap(home.connect(to: secondMac.ownFingerprint))
            for link in [first, second] {
                link.model.transport.webView.frame = CGRect(x: 0, y: 0, width: 80, height: 60)
                container.addSubview(link.model.transport.webView)
            }
            do {
                try await waitUntil({
                    first.model.phase == .connected && second.model.phase == .connected &&
                        firstMac.phase == .connected && secondMac.phase == .connected
                }, timeout: .seconds(25))
            } catch {
                let endpoints = [first.model, second.model, firstMac, secondMac]
                let states = endpoints.map { "\($0.phase) \($0.error ?? $0.cloudStatus ?? "")" }
                XCTFail("Two-Mac exchange timed out. Endpoints \(states), offers \(store.offers.count), answers \(store.answers.count).")
                throw error
            }
            XCTAssertEqual(home.links.count, 2)
            #if os(macOS)
            XCTAssertEqual(Set(setup.deviceListPeople.flatMap(\.devices).map(\.id)), [first.id, second.id])
            #endif
            XCTAssertEqual(OutgoingDeviceState(model: first.model, registered: true), .connected)
            XCTAssertEqual(OutgoingDeviceState(model: second.model, registered: true), .connected)
            try await waitUntil { first.model.peerDisplayName != nil && second.model.peerDisplayName != nil }
            try await firstMac.transport.sendDisplayName("Studio Mac")
            try await secondMac.transport.sendDisplayName("Home Mac")
            try await waitUntil {
                home.link(for: first.id)?.name == "Studio Mac" &&
                    home.link(for: second.id)?.name == "Home Mac"
            }
            XCTAssertEqual(home.targets.first { $0.id == first.id }?.name, "Studio Mac")
            XCTAssertEqual(home.targets.first { $0.id == second.id }?.name, "Home Mac")
            try await waitUntil {
                firstMac.terminalChannelReady && secondMac.terminalChannelReady &&
                    first.model.terminalChannelReady && second.model.terminalChannelReady
            }
            // Simulated Mac endpoints advertise through independent, authenticated WebRTC connections.
            #if os(macOS)
            firstMac.setReceiverTerminalEnabled(true, for: setup.ownFingerprint)
            #else
            try await firstMac.transport.sendTerminal(.permission(true))
            #endif
            try await secondMac.transport.setRegisteredScreenGrant(UUID())
            try await waitUntil { first.model.remoteTerminalAllowed && second.model.remoteScreenAvailable }
            XCTAssertFalse(first.model.remoteScreenAvailable)
            XCTAssertFalse(second.model.remoteTerminalAllowed)
            #if os(macOS)
            let workspace = TerminalWorkspace(model: setup)
            XCTAssertFalse(workspace.openRemote(second.model, name: second.name))
            XCTAssertTrue(workspace.openRemote(first.model, name: first.name))
            let firstTab = try XCTUnwrap(workspace.selectedTabID)
            secondMac.setReceiverTerminalEnabled(true, for: setup.ownFingerprint)
            try await waitUntil { second.model.remoteTerminalAllowed }
            XCTAssertTrue(workspace.openRemote(second.model, name: second.name))
            let secondTab = try XCTUnwrap(workspace.selectedTabID)
            XCTAssertNotEqual(firstTab, secondTab)
            XCTAssertTrue(workspace.openRemote(first.model, name: first.name))
            XCTAssertEqual(workspace.selectedTabID, firstTab)
            XCTAssertEqual(workspace.tabs.map(\.id), [firstTab, secondTab])
            firstMac.setReceiverTerminalEnabled(false, for: setup.ownFingerprint)
            try await waitUntil { workspace.tabs.map(\.id) == [secondTab] }
            XCTAssertEqual(workspace.selectedTabID, secondTab)
            XCTAssertTrue(second.model.remoteTerminalAllowed)
            #else
            try await firstMac.transport.sendTerminal(.permission(false))
            #endif
            try await waitUntil { !first.model.remoteTerminalAllowed }
            XCTAssertTrue(second.model.remoteScreenAvailable)
            first.model.draft = "A"
            await first.model.send()
            try await waitUntil { firstMac.messages.last?.text == "A" }
            XCTAssertTrue(secondMac.messages.isEmpty)
            await home.disconnect(first.id)
            try await waitUntil { firstMac.phase == .ended }
            XCTAssertNil(home.link(for: first.id))
            XCTAssertNil(first.model.peerDisplayName)
            XCTAssertEqual(setup.rememberedDisplayName(for: first.id), "Studio Mac")
            XCTAssertEqual(second.model.phase, .connected)
            XCTAssertTrue(second.model.remoteScreenAvailable)
            try await secondMac.transport.setRegisteredScreenGrant(nil)
            try await waitUntil { !second.model.remoteScreenAvailable }
            second.model.draft = "B"
            await second.model.send()
            try await waitUntil { secondMac.messages.last?.text == "B" }
            await home.disconnect(second.id)
            #if os(macOS)
            try await waitUntil { workspace.tabs.isEmpty }
            #endif
        }
    }

    #if os(iOS)
    func testRelaunchedViewerReturnsToPreviouslySelectedTerminalTab() async throws {
        try await checkRelaunchedViewer(tool: .terminal)
    }

    func testRelaunchedViewerRequiresFreshScreenGrant() async throws {
        try await checkRelaunchedViewer(tool: .screen)
    }

    private func checkRelaunchedViewer(tool: ViewerResumeTarget.Tool) async throws {
        let mailbox = TestCloudMailbox(sharesAppleAccount: true)
        let (phone, preferences) = try device()
        let (mac, hostPreferences) = try device()
        try phone.pair(with: mac.pairingCode)
        try mac.pair(with: phone.pairingCode)
        let directory = InMemoryPersonalDirectory()
        let targetMac = PersonalDevice(id: mac.fingerprint, name: "Mac", kind: .mac)
        _ = try await directory.register(targetMac)
        func newViewer() -> OutgoingConnections {
            let setup = SessionModel(role: .phone, identityProvider: { phone }, cloudStore: mailbox,
                                     cloudPollInterval: .milliseconds(25), cloudPreferences: preferences,
                                     personalDirectoryFactory: { directory },
                                     pushRouteStore: TestPushRoutes())
            setup.personalDevices = [targetMac]
            return OutgoingConnections(setup: setup, localDiscovery: nil, resumePreferences: preferences)
        }
        let host = SessionModel(role: .mac, identityProvider: { mac }, cloudStore: mailbox,
                                cloudPollInterval: .milliseconds(25), cloudPreferences: hostPreferences)
        var first: OutgoingConnections? = newViewer()
        let originalSetup = try XCTUnwrap(first?.setup)
        let tabs = [TerminalTabInfo(id: UUID(), number: 1, title: "First"),
                    TerminalTabInfo(id: UUID(), number: 2, title: "Second")]

        try await withLoopbackDevices([originalSetup, host]) {
            let container = try XCTUnwrap(originalSetup.transport.webView.superview)
            host.enableAutomaticCloudListening()
            defer { host.stopCloudListening() }
            let before = try XCTUnwrap(first?.connect(to: mac.fingerprint))
            before.model.transport.webView.frame = CGRect(x: 0, y: 0, width: 80, height: 60)
            container.addSubview(before.model.transport.webView)
            try await waitUntil({ before.model.terminalChannelReady && host.terminalChannelReady }, timeout: .seconds(25))
            let originalConnection = try XCTUnwrap(before.model.connectedAt)
            if tool == .terminal {
                try await host.transport.sendTerminal(.permission(true))
                try await host.transport.sendTerminal(.tabs(tabs))
                try await waitUntil { before.model.remoteTerminalAllowed && before.model.remoteTerminalTabs == tabs }
                before.model.openTerminal(columns: 80, rows: 24)
                XCTAssertEqual(before.model.selectedRemoteTerminalTabID, tabs[0].id)
            } else {
                try await host.transport.setRegisteredScreenGrant(UUID())
                try await waitUntil { before.model.remoteScreenAvailable }
            }
            first?.rememberVisibleTool(tool, for: mac.fingerprint)
            if tool == .terminal { before.model.selectRemoteTerminalTab(tabs[1].id) }
            first?.clientWillResignActive()
            first?.clientDidEnterBackground()
            // Lose the old controller before tearing down its transport, as happens on process exit.
            first = nil
            await before.model.reset()
            try await waitUntil { host.phase == .ended }

            let relaunched = newViewer()
            relaunched.setup.stunAddress = originalSetup.stunAddress
            relaunched.setup.personalDevices = [] // A new process has not yet received the directory snapshot.
            relaunched.clientDidEnterBackground()
            XCTAssertNil(relaunched.restoreVisibleTool())
            XCTAssertTrue(relaunched.links.isEmpty, "A push or background launch must not reconnect")
            relaunched.clientDidBecomeActive()
            let root = ContentView(connections: relaunched, lifecycle: PhoneConnectionLifecycle(connections: relaunched),
                                   appLock: PhoneAppLock(defaults: preferences))
                .environment(\.scenePhase, .active)
            let controller = UIHostingController(rootView: root)
            let window = UIWindow(windowScene: try XCTUnwrap(container.window?.windowScene))
            window.rootViewController = controller
            window.makeKeyAndVisible()
            defer {
                window.isHidden = true
                relaunched.setup.stopPersonalDiscovery()
            }
            try await waitUntil { relaunched.link(for: mac.fingerprint) != nil }
            let after = try XCTUnwrap(relaunched.link(for: mac.fingerprint))
            XCTAssertNil(relaunched.restoreVisibleTool(), "Duplicate foreground notifications must not start another offer")
            try await waitUntil({ after.model.terminalChannelReady && host.terminalChannelReady }, timeout: .seconds(25))
            XCTAssertEqual(mailbox.offers.count, 2)
            XCTAssertNotEqual(mailbox.offers.first?.id, mailbox.offers.last?.id)
            XCTAssertNil(after.model.authorizedTerminalReturn)
            XCTAssertNil(after.model.authorizedScreenReturn)
            XCTAssertNil(controller.presentedViewController, "The root must wait for a fresh grant")

            if tool == .terminal {
                try await host.transport.sendTerminal(.permission(true, allowsInput: false))
                try await waitUntil { after.model.authorizedTerminalReturn?.mayReturn(to: originalConnection) == true }
                XCTAssertFalse(after.model.remoteTerminalInputAllowed)
                try await host.transport.sendTerminal(.tabs(tabs))
                try await waitUntil { controller.presentedViewController != nil && after.model.selectedRemoteTerminalTabID == tabs[1].id }
                XCTAssertNil(after.model.registeredScreen)
                await relaunched.disconnect(mac.fingerprint)
                XCTAssertNil(newViewer().restoreVisibleTool(), "An explicit disconnect must survive a later launch")
            } else {
                try await host.transport.setRegisteredScreenGrant(UUID())
                try await waitUntil { after.model.authorizedScreenReturn?.mayReturn(to: originalConnection) == true }
                try await waitUntil { controller.presentedViewController != nil && after.model.registeredScreen != nil }
                XCTAssertNil(after.model.authorizedTerminalReturn)
                try await host.transport.setRegisteredScreenGrant(nil)
                try await waitUntil { !after.model.remoteScreenAvailable }
                XCTAssertNil(newViewer().restoreVisibleTool(), "A Mac's revocation must clear even the saved intent")
                try await host.transport.setRegisteredScreenGrant(UUID())
                try await waitUntil { after.model.remoteScreenAvailable }
                relaunched.rememberVisibleTool(tool, for: mac.fingerprint)
                relaunched.forgetVisibleTool(for: mac.fingerprint)
                XCTAssertNil(newViewer().restoreVisibleTool(), "Returning home must cancel restoration")
                relaunched.rememberVisibleTool(tool, for: mac.fingerprint)
                try phone.forgetPeer(mac.fingerprint, announceToAccount: false)
                let unpaired = newViewer()
                XCTAssertNil(unpaired.restoreVisibleTool())
                XCTAssertTrue(unpaired.links.isEmpty)
                await relaunched.disconnect(mac.fingerprint)
            }
        }
    }
    #endif

    #if os(macOS)
    func testMacWorkspaceRestoresWindowTabsAfterTransportAndChannelLoss() async throws {
        let store = TestCloudMailbox(sharesAppleAccount: true)
        let (setup, host) = try devices(using: store, initiatorRole: .mac)
        setup.personalDevices = [PersonalDevice(id: host.ownFingerprint, name: "Host", kind: .mac)]
        let connections = MacConnections(setup: setup)
        let first = connections.terminalWorkspace
        let second = first.makeSibling()
        let hosted = TerminalWorkspace(model: host)
        defer { first.closeAll(); hosted.closeAll() }
        for _ in 0..<2 {
            _ = try XCTUnwrap(hosted.createLocalTerminalForPeer(environment: ["SHELL": "/bin/sh", "PATH": "/bin:/usr/bin"]))
        }
        host.setReceiverTerminalEnabled(true, for: setup.ownFingerprint)
        try await withLoopbackDevices([setup, host]) {
            host.enableAutomaticCloudListening()
            defer { host.stopCloudListening() }
            let link = try XCTUnwrap(connections.registered.connect(to: host.ownFingerprint))
            let peer = TerminalWorkspace.RemotePeer(session: link.model, name: "Host")
            let container = try XCTUnwrap(setup.transport.webView.superview)
            container.addSubview(link.model.transport.webView)
            try await waitUntil({ link.model.remoteTerminalAllowed }, timeout: .seconds(25))
            XCTAssertTrue(first.openRemote(link.model, name: peer.name))
            try await waitUntil { first.tabs.compactMap(\.remote?.shell?.id).count == 2 }
            let tabIDs = first.tabs.map(\.id)
            let shells = hosted.localTerminals.map(\.id)
            XCTAssertTrue(first.transferTab(tabIDs[1], to: second, at: 0))
            @MainActor func restored() -> Bool {
                first.selectedTabID == tabIDs[0] && second.selectedTabID == tabIDs[1] &&
                    first.attachment(for: peer)?.tabID == shells[0] && second.attachment(for: peer)?.tabID == shells[1] &&
                    first.attachment(for: peer)?.state == .active && second.attachment(for: peer)?.state == .active
            }
            try await waitUntil(restored)
            link.model.transport.webViewWebContentProcessDidTerminate(link.model.transport.webView)
            XCTAssertEqual(first.selectedTabID, tabIDs[0])
            XCTAssertNil(second.attachment(for: peer))
            try await waitUntil({ store.answers.count == 2 && restored() }, timeout: .seconds(35))

            await host.transport.closeTerminalChannel(allowRecovery: true)
            try await waitUntil { !link.model.terminalChannelReady || second.attachment(for: peer)?.state != .active }
            try await waitUntil(restored)
            XCTAssertEqual(store.answers.count, 2)
            host.setReceiverTerminalEnabled(false, for: setup.ownFingerprint)
            try await waitUntil { first.tabs.isEmpty && second.tabs.isEmpty }
            await connections.registered.disconnect(link.id)
            XCTAssertNil(connections.registered.link(for: link.id))
        }
    }
    #endif

    func testBackgroundedRegisteredLinkReauthenticatesOnlyAfterTransportLoss() async throws {
        let store = TestCloudMailbox(sharesAppleAccount: true)
        let (setup, mac) = try devices(using: store)
        let fingerprint = mac.ownFingerprint
        setup.updatePushDeviceToken(Data(repeating: 1, count: 32))
        mac.updatePushDeviceToken(Data(repeating: 2, count: 32))
        setup.makePhonePushPairingQR()
        mac.acceptPushPairingQR(try XCTUnwrap(setup.pushPairingQR))
        setup.acceptPushPairingQR(try XCTUnwrap(mac.pushPairingQR))
        XCTAssertTrue(setup.canConnectUsingPush(to: fingerprint))
        setup.personalDevices = [PersonalDevice(id: fingerprint, name: "Mac", kind: .mac)]
        let home = OutgoingConnections(setup: setup, localDiscovery: nil)
        try await withLoopbackDevices([setup, mac], hideMacWindow: true) {
            mac.enableAutomaticCloudListening()
            defer { mac.stopCloudListening() }
            let link = try XCTUnwrap(home.connect(to: fingerprint))
            let container = try XCTUnwrap(setup.transport.webView.superview)
            link.model.transport.webView.frame = CGRect(x: 0, y: 0, width: 80, height: 60)
            container.addSubview(link.model.transport.webView)
            try await waitUntil({ link.model.phase == .connected && mac.phase == .connected }, timeout: .seconds(25))
            XCTAssertFalse(link.model.usesPushSignaling)
            try await waitUntil { store.slots.isEmpty }
            let original = try XCTUnwrap(store.offers.first?.id)
            #if os(macOS)
            mac.setReceiverTerminalEnabled(true, for: setup.ownFingerprint)
            let workspace = TerminalWorkspace(model: mac)
            defer { workspace.closeAll() }
            for _ in 0..<2 {
                _ = try XCTUnwrap(workspace.createLocalTerminalForPeer(environment: ["SHELL": "/bin/sh", "PATH": "/bin:/usr/bin"]))
            }
            let secondTab = workspace.localTerminals[1].id
            try await waitUntil { link.model.terminalChannelReady && link.model.remoteTerminalAllowed }
            link.model.openTerminal(columns: 80, rows: 24)
            try await waitUntil { link.model.terminalState == .active && link.model.remoteTerminalTabs.count == 2 }
            link.model.selectRemoteTerminalTab(secondTab)
            try await waitUntil { link.model.terminalState == .active && link.model.selectedRemoteTerminalTabID == secondTab }
            let originalConnection = try XCTUnwrap(link.model.connectedAt)
            #endif

            home.clientWillResignActive()
            home.clientDidBecomeActive()
            link.model.draft = "same session"
            await link.model.send()
            try await waitUntil { mac.messages.last?.text == "same session" }
            XCTAssertEqual(store.offers.map(\.id), [original])

            home.clientWillResignActive()
            link.model.transport.webViewWebContentProcessDidTerminate(link.model.transport.webView)
            XCTAssertEqual(link.model.phase, .ended)
            XCTAssertTrue(link.model.transport.connectionWasInterrupted)
            home.clientDidEnterBackground()
            XCTAssertEqual(store.offers.count, 1)
            home.clientDidBecomeActive()
            home.clientDidBecomeActive()
            try await waitUntil({
                store.answers.count == 2 && link.model.phase == .connected && mac.phase == .connected
            }, timeout: .seconds(30))
            XCTAssertTrue(home.link(for: fingerprint)?.model === link.model)
            XCTAssertFalse(link.model.transport.connectionWasInterrupted)
            XCTAssertFalse(link.model.usesPushSignaling)
            XCTAssertNotEqual(store.offers.last?.id, original)
            XCTAssertEqual(store.offerPairs, Array(repeating: "\(setup.ownFingerprint)-\(fingerprint)", count: 2))
            XCTAssertEqual(store.answerPairs, store.offerPairs)
            XCTAssertTrue(store.offers.allSatisfy { $0.offer.hasPrefix("PLS1.") })
            XCTAssertTrue(store.answers.allSatisfy { $0.hasPrefix("PLS1.") })
            #if os(macOS)
            try await waitUntil { link.model.authorizedTerminalReturn?.mayReturn(to: originalConnection) == true }
            link.model.openTerminal(columns: 80, rows: 24)
            try await waitUntil { link.model.terminalState == .active && link.model.selectedRemoteTerminalTabID == secondTab }
            XCTAssertEqual(workspace.localTerminals.map(\.id), link.model.remoteTerminalTabs.map(\.id))

            // Only the terminal stream times out when a backgrounded viewer stops draining output.
            let reauthenticatedConnection = try XCTUnwrap(link.model.connectedAt)
            home.clientWillResignActive()
            await mac.transport.closeTerminalChannel(allowRecovery: true)
            try await waitUntil { !link.model.terminalChannelReady && !mac.terminalChannelReady }
            home.clientDidEnterBackground()
            XCTAssertEqual(link.model.phase, .connected)
            XCTAssertFalse(link.model.remoteTerminalAllowed)
            home.clientDidBecomeActive()
            home.clientWillResignActive()
            home.clientDidBecomeActive()
            try await waitUntil {
                link.model.remoteTerminalAllowed &&
                    link.model.authorizedTerminalReturn?.mayReturn(to: reauthenticatedConnection) == true
            }
            link.model.openTerminal(columns: 80, rows: 24)
            try await waitUntil { link.model.terminalState == .active && link.model.selectedRemoteTerminalTabID == secondTab }
            XCTAssertEqual(link.model.connectedAt, reauthenticatedConnection)
            XCTAssertEqual(store.offers.count, 2, "Repair the terminal on the existing authenticated peer connection")
            #endif
            link.model.draft = "reauthenticated"
            await link.model.send()
            try await waitUntil { mac.messages.last?.text == "reauthenticated" }

            home.clientDidEnterBackground()
            await home.disconnect(fingerprint)
            home.clientDidBecomeActive()
            try await waitUntil { mac.phase == .ended }
            XCTAssertNil(home.link(for: fingerprint))
            XCTAssertEqual(store.offers.count, 2)
        }
    }

    func testPairedDevicesExchangeSealedTokensAndConnectDirectly() async throws {
        let store = TestCloudMailbox(sharesAppleAccount: true)
        let (phone, mac) = try devices(using: store)
        try await withLoopbackDevices([phone, mac]) {
            #if os(macOS)
            let (ownMac, _) = try device()
            try mac.savePairingCode(ownMac.pairingCode)
            mac.markTerminalDeviceAsSameAccount(ownMac.fingerprint)
            let ownPersonID = try XCTUnwrap(mac.terminalPeople.first { $0.isDefaultSelf }?.id)
            let (otherDevice, _) = try device()
            try mac.savePairingCode(otherDevice.pairingCode)
            XCTAssertEqual(mac.peerFingerprint, otherDevice.fingerprint)
            #endif
            phone.enableAutomaticCloudListening()
            XCTAssertFalse(phone.cloudListening)
            mac.enableAutomaticCloudListening()
            defer { mac.stopCloudListening() }
            #if os(macOS)
            XCTAssertFalse(mac.remoteTerminalPreference)
            XCTAssertFalse(mac.allowRemoteTerminal)
            #endif
            var stages: [ConnectionProgress.Stage] = []
            let observation = phone.$connectionProgress.compactMap { $0 }.sink { progress in
                XCTAssertEqual(progress.method, .cloud)
                XCTAssertTrue(progress.usesSTUN)
                if progress.stage == .waitingForAnswer { XCTAssertFalse(store.offers.isEmpty) }
                stages.append(progress.stage)
            }
            defer { observation.cancel() }
            phone.connectUsingCloud()
            try await waitUntil({ phone.phase == .connected && mac.phase == .connected }, timeout: .seconds(25))
            // The transport can already be open when acceptAnswer returns.
            XCTAssertEqual(stages.filter { $0 != .connecting },
                           [.preparing, .gathering, .sendingOffer, .waitingForAnswer, .receivedAnswer, .connected])
            XCTAssertEqual(stages, stages.sorted { $0.rawValue < $1.rawValue })
            XCTAssertNil(mac.connectionProgress)
            #if os(macOS)
            XCTAssertEqual(mac.peerFingerprint, phone.ownFingerprint)
            let person = try XCTUnwrap(mac.terminalPeople.first { $0.id == ownPersonID })
            XCTAssertEqual(person.name, L("person.me"))
            XCTAssertEqual(Set(person.devices.map(\.id)), Set([ownMac.fingerprint, phone.ownFingerprint]))
            XCTAssertEqual(mac.terminalPeople.first { $0.devices.contains { $0.id == otherDevice.fingerprint } }?.terminalAllowed,
                           false)
            XCTAssertEqual(mac.receiverServices(for: phone.ownFingerprint), ReceiverServices())
            XCTAssertFalse(mac.allowRemoteTerminal)
            XCTAssertFalse(mac.browserAllowed(for: phone.ownFingerprint))
            XCTAssertNil(mac.sharedFolder(for: phone.ownFingerprint))
            mac.setTerminalAllowed(true, for: person.id)
            XCTAssertTrue(mac.remoteTerminalPreference)
            XCTAssertTrue(mac.allowRemoteTerminal)
            try await waitUntil { phone.remoteTerminalAllowed }
            XCTAssertFalse(phone.remoteScreenAvailable)
            mac.setTerminalAllowed(false, for: person.id)
            try await waitUntil { !phone.remoteTerminalAllowed }
            XCTAssertFalse(mac.allowRemoteTerminal)
            XCTAssertFalse(mac.remoteTerminalPreference)
            #endif
            XCTAssertTrue(phone.route.contains("UDP"))
            XCTAssertEqual(store.offers.count, 1)
            XCTAssertEqual(store.answers.count, 1)
            XCTAssertEqual(store.offerPairs, ["\(phone.ownFingerprint)-\(mac.ownFingerprint)"])
            XCTAssertEqual(store.answerPairs, store.offerPairs)
            XCTAssertTrue(try XCTUnwrap(store.offers.first).offer.hasPrefix("PLS1."))
            XCTAssertTrue(try XCTUnwrap(store.answers.first).hasPrefix("PLS1."))
            phone.draft = "Direct connection after iCloud exchange"
            await phone.send()
            try await waitUntil { mac.messages.last?.text == "Direct connection after iCloud exchange" }
            try await waitUntil { store.slots.isEmpty }
            await phone.reset()
            XCTAssertNil(phone.connectionProgress)
            try await waitUntil { mac.phase == .ended }
            XCTAssertTrue(mac.cloudListening)
            phone.connectUsingCloud()
            try await waitUntil({ phone.phase == .connected && mac.phase == .connected }, timeout: .seconds(25))
            XCTAssertEqual(store.offers.count, 2)
            XCTAssertNotEqual(store.offers.first?.id, store.offers.last?.id)
            #if os(macOS)
            XCTAssertFalse(mac.remoteTerminalPreference)
            XCTAssertFalse(mac.allowRemoteTerminal)
            try await waitUntil { phone.terminalChannelReady && mac.terminalChannelReady }
            XCTAssertFalse(phone.remoteTerminalAllowed)
            phone.openTerminal(columns: 80, rows: 24)
            try await waitUntil { phone.remoteTerminalTabsAvailable }
            XCTAssertTrue(phone.remoteTerminalTabs.isEmpty)
            XCTAssertFalse(phone.canCreateRemoteTerminalTab)
            XCTAssertFalse(mac.remoteTerminalAttached)
            mac.setTerminalAllowed(true, for: person.id)
            try await waitUntil { phone.canCreateRemoteTerminalTab }
            NotificationCenter.default.post(name: .CKAccountChanged, object: nil)
            try await waitUntil { !mac.allowRemoteTerminal && !phone.canCreateRemoteTerminalTab }
            XCTAssertTrue(mac.remoteTerminalPreference)
            #endif
            await phone.reset()
            await mac.reset()
        }
    }

    #if os(macOS)
    func testRetiredShareHistoryDoesNotExposeDevicesOrInterruptPersonalCloudReception() async throws {
        let store = TestCloudMailbox(sharesAppleAccount: true)
        let (phoneKey, phonePrefs) = try device()
        let (hostKey, hostPrefs) = try device()
        let (oldPeer, _) = try device()
        try phoneKey.pair(with: hostKey.pairingCode)
        try hostKey.pair(with: phoneKey.pairingCode)
        try hostKey.pair(with: oldPeer.pairingCode)

        let share: [String: Any] = ["ownerFingerprint": oldPeer.fingerprint, "isOwner": false,
                                    "zoneOwnerName": "former-owner", "accountName": "fixture-account"]
        let prefix = SessionModel.Role.mac.legacyCloudShareKey
        hostPrefs.set(try JSONSerialization.data(withJSONObject: share), forKey: prefix)
        hostPrefs.set(try JSONSerialization.data(withJSONObject: [share]), forKey: prefix + ".knownShares")
        hostPrefs.set(try JSONSerialization.data(withJSONObject: [oldPeer.fingerprint: share]), forKey: prefix + ".outgoingMacShares")

        let host = SessionModel(role: .mac, identityProvider: { hostKey }, cloudStore: store,
                                cloudPollInterval: .milliseconds(25), cloudPreferences: hostPrefs, pushRouteStore: TestPushRoutes())
        let phone = SessionModel(role: .phone, identityProvider: { phoneKey }, cloudStore: store,
                                 cloudPollInterval: .milliseconds(25), cloudPreferences: phonePrefs, pushRouteStore: TestPushRoutes())
        host.personalDevices = [PersonalDevice(id: phone.ownFingerprint, name: "iPhone", kind: .phone)]
        phone.personalDevices = [PersonalDevice(id: host.ownFingerprint, name: "Mac", kind: .mac)]
        XCTAssertTrue(host.registeredPeerFingerprints.contains(oldPeer.fingerprint))
        XCTAssertFalse(host.canConnectUsingPersonalCloud(to: oldPeer.fingerprint))
        XCTAssertFalse(host.deviceListPeople.flatMap(\.devices).contains { $0.id == oldPeer.fingerprint })
        try await withLoopbackDevices([phone, host], hideMacWindow: true) {
            host.enableAutomaticCloudListening()
            defer { host.stopCloudListening() }
            phone.connectUsingCloud()
            try await waitUntil({ phone.phase == .connected && host.phase == .connected }, timeout: .seconds(25))
            XCTAssertEqual(host.peerFingerprint, phone.ownFingerprint)
            XCTAssertEqual(host.deviceListPeople.flatMap(\.devices).map(\.id), [phone.ownFingerprint])
            XCTAssertFalse(host.allowRemoteTerminal)
            await host.disconnectRegisteredDevice(phone.ownFingerprint)
            try await waitUntil { phone.phase == .ended }
            XCTAssertEqual(store.answers.count, 1)
        }
    }

    func testReceiverCanDisconnectAndForgetExactlyOneDevice() async throws {
        let (phone, host) = try devices(using: TestCloudMailbox())
        let (unrelated, _) = try device()
        try host.savePairingCode(unrelated.pairingCode)
        try await withLoopbackDevices([phone, host]) {
            host.enableAutomaticCloudListening()
            defer { host.stopCloudListening() }
            phone.connectUsingCloud()
            try await waitUntil({ phone.phase == .connected && host.phase == .connected }, timeout: .seconds(25))
            await host.disconnectRegisteredDevice(unrelated.fingerprint)
            XCTAssertEqual(host.phase, .connected)
            await host.unregisterDevice(unrelated.fingerprint)
            XCTAssertEqual(host.registeredPeerFingerprints, [phone.ownFingerprint])
            XCTAssertEqual(host.phase, .connected)
            phone.draft = "Still connected after removing another device"
            await phone.send()
            try await waitUntil { host.messages.last?.text == phone.messages.last?.text && !host.messages.isEmpty }

            await host.disconnectRegisteredDevice(phone.ownFingerprint)
            try await waitUntil { phone.phase == .ended }
            XCTAssertEqual(host.registeredPeerFingerprints, [phone.ownFingerprint])
            await phone.reset()
            phone.connectUsingCloud()
            try await waitUntil({ phone.phase == .connected && host.phase == .connected }, timeout: .seconds(25))
            await host.unregisterDevice(phone.ownFingerprint)
            try await waitUntil { phone.phase == .ended }
            XCTAssertTrue(host.registeredPeerFingerprints.isEmpty)
            XCTAssertTrue(host.deviceListPeople.isEmpty)
            try host.savePairingCode(phone.ownCode)
            XCTAssertTrue(host.deviceListPeople.isEmpty)
            host.forgetPeer()
            XCTAssertNil(host.rememberedDisplayName(for: phone.ownFingerprint))
            XCTAssertFalse(host.cloudListening)
        }
    }

    #endif

    // Withhold direct Answers at the browser's ICE boundary. Keep the full
    // deadline for cross-platform tests and advance it in the local tests.
    private func interruptDirectICE(_ viewer: SessionModel, withRelay: Bool, realTimeout: Bool = false) async throws {
        _ = try await viewer.transport.webView.callAsyncJavaScript("""
            const accept = window.jika.acceptAnswer;
            window.jika.acceptAnswer = async (token, options) => {
                if (!options.turnFallback && options.sdp.includes("a=x-jika-trickle:")) return;
                window.jika.acceptAnswer = accept;
                if (!options.turnFallback) throw Error("Missing negotiated TURN fallback");
                const remote = Peer.prototype.setRemoteDescription, timer = window.setTimeout;
                Peer.prototype.setRemoteDescription = async () => {};
                if (!realTimeout) window.setTimeout = (fn, ms, ...args) => timer(fn, ms === 12000 ? 100 : ms, ...args);
                try { await accept(token, options); }
                finally {
                    Peer.prototype.setRemoteDescription = remote;
                    window.setTimeout = timer;
                }
            };
            const offer = window.jika.createOffer;
            window.jika.createOffer = async (token, options) => {
                if (options.signalOffer) return await offer(token, options);
                if (!options.turn) throw Error("Unexpected additional direct attempt");
                if (!withRelay) {
                    window.hostOnly = !options.turnServer;
                    throw Error("Stop before contacting the fixture");
                }
                return await offer(token, options);
            };
            const Peer = window.RTCPeerConnection;
            window.RTCPeerConnection = class extends Peer {
                constructor(options) {
                    super(options?.iceServers?.some(server => server.credential) ?
                          {...options, iceTransportPolicy: "relay"} : options);
                }
            };
            """, arguments: ["withRelay": withRelay, "realTimeout": realTimeout], in: nil, contentWorld: .page)
    }

    #if os(macOS)
    func testFixedTURNHandshakeNeverSendsLongTermCredentialsOrBlocksNextCall() async throws {
        try await exerciseCloudTURN(port: nil)
    }

    func testAvailableTURNDoesNotReplaceWorkingDirectICE() async throws {
        try await exerciseCloudTURN(port: nil, interrupt: false)
    }

    func testRegisteredLoopbackCoturnFallback() async throws {
        guard let port = ProcessInfo.processInfo.environment["JIKA_TEST_COTURN_PORT"].flatMap(UInt16.init) else {
            throw XCTSkip("Requires a local coturn fixture with TURN REST authentication")
        }
        try await exerciseCloudTURN(port: port)
    }

    func testLoopbackBilateralPushCoturnFallback() async throws {
        guard let port = ProcessInfo.processInfo.environment["JIKA_TEST_COTURN_PORT"].flatMap(UInt16.init) else {
            throw XCTSkip("Requires a local coturn fixture with TURN REST authentication")
        }
        let (client, clientPrefs) = try device(), (server, hostPrefs) = try device()
        let clientRoutes = TestPushRoutes(), hostRoutes = TestPushRoutes()
        try registerBilateral(client, with: server, clientRoutes: clientRoutes, hostRoutes: hostRoutes)
        for prefs in [clientPrefs, hostPrefs] {
            ConnectionRoute.signaling.setEnabled(false, in: prefs)
            ConnectionRoute.icloud.setEnabled(false, in: prefs)
        }
        try MacTURNStore(defaults: hostPrefs).save(
            .sharedSecret(urls: ["turn:127.0.0.1:\(port)"], secret: "jika-loopback-fixture"), enabled: true)
        weak var viewer: SessionModel?
        var pendingPush: String?
        var offers = 0, answers = 0
        let host = SessionModel(role: .mac, identityProvider: { server }, cloudPreferences: hostPrefs,
                                pushRouteStore: hostRoutes, sendAnswer: { token, id, _, _, _ in
            answers += 1
            XCTAssertLessThan(token.utf8.count, 4096)
            let accepted = await viewer?.receivePushAnswer(token, session: id)
            XCTAssertTrue(accepted == true)
        })
        let phone = SessionModel(role: .phone, identityProvider: { client }, cloudPreferences: clientPrefs,
                                 pushRouteStore: clientRoutes, sendPush: { [weak self] signal, _, _, _ in
            offers += 1
            if offers == 1 {
                try await self?.interruptDirectICE(XCTUnwrap(viewer), withRelay: true)
                // The gateway has accepted this request but the Mac has not received it.
                pendingPush = signal
                return
            }
            _ = await host.receivePushSignal(signal)
        })
        phone.updatePushDeviceToken(Data(repeating: 1, count: 32))
        host.updatePushDeviceToken(Data(repeating: 2, count: 32))
        host.enableConcurrentRegisteredReception()
        let manager = OutgoingConnections(setup: phone, localDiscovery: nil)
        try await withLoopbackDevices([phone, host]) {
            let container = try XCTUnwrap(host.transport.webView.superview)
            let mount = host.$incomingRegisteredSessions.sink { sessions in
                for session in sessions where session.transport.webView.superview == nil {
                    container.addSubview(session.transport.webView)
                }
            }
            defer { mount.cancel() }
            viewer = try XCTUnwrap(manager.connectUsingPush(to: host.ownFingerprint)?.model)
            let link = try XCTUnwrap(viewer)
            container.addSubview(link.transport.webView)
            try await waitUntil { link.connectionProgress?.stage == .waitingForAnswer }
            XCTAssertEqual(link.connectionProgress?.caption, L("connection.progress.push.accepted.hint"))
            XCTAssertEqual(link.connectionProgress?.tryingTURN, false)
            XCTAssertFalse(link.usingTURN)
            XCTAssertEqual(offers, 1)
            XCTAssertEqual(answers, 0)
            XCTAssertTrue(host.incomingRegisteredSessions.isEmpty)
            _ = await host.receivePushSignal(try XCTUnwrap(pendingPush))
            try await waitUntil({
                link.usingTURN && host.incomingRegisteredSession(for: client.fingerprint)?.usingTURN == true
            }, timeout: .seconds(20))
            XCTAssertEqual(offers, 3)
            XCTAssertEqual(answers, offers)
            XCTAssertTrue(link.usesPushSignaling)
            await manager.disconnect(host.ownFingerprint)
        }
    }

    private func exerciseCloudTURN(port: UInt16?, interrupt: Bool = true) async throws {
        let cloud = TestCloudMailbox()
        let (phone, host) = try devices(using: cloud)
        let turn = MacTURNStore(defaults: host.cloudPreferences)
        let secret = "jika-loopback-fixture"
        let urls = ["turn:127.0.0.1:\(port ?? 9)?transport=udp"]
        try turn.save(port == nil ? .fixed(TURNServer(urls: urls, username: "fixed", credential: secret)) :
                        .sharedSecret(urls: urls, secret: secret), enabled: true)
        host.enableConcurrentRegisteredReception()
        phone.useSTUN = false
        host.useSTUN = false
        phone.personalDevices = [PersonalDevice(id: host.ownFingerprint, name: "Mac", kind: .mac)]
        let manager = OutgoingConnections(setup: phone)
        try await withLoopbackDevices([phone, host]) {
            let container = try XCTUnwrap(host.transport.webView.superview)
            let mount = host.$incomingRegisteredSessions.sink { sessions in
                for session in sessions where session.transport.webView.superview == nil {
                    container.addSubview(session.transport.webView)
                }
            }
            defer { mount.cancel(); host.stopCloudListening() }
            let viewer = try XCTUnwrap(manager.connectUsingCloud(to: host.ownFingerprint)?.model)
            container.addSubview(viewer.transport.webView)
            try await waitUntil { cloud.offers.count == 1 }
            if interrupt { try await interruptDirectICE(viewer, withRelay: port != nil) }
            host.enableAutomaticCloudListening()
            if !interrupt {
                try await waitUntil { viewer.phase == .connected && host.incomingRegisteredSessions.first?.phase == .connected }
                XCTAssertEqual(cloud.offers.count, 1)
                XCTAssertEqual(cloud.answers.count, 1)
                XCTAssertFalse(viewer.usingTURN)
                let stats = try await viewer.transport.connectionStatistics()
                XCTAssertTrue(stats.hasDirectUDPCandidatePair)
                await manager.disconnect(host.ownFingerprint)
                return
            }
            try await waitUntil({
                if port == nil { return viewer.phase == .ended && viewer.error != nil && host.incomingRegisteredSessions.isEmpty }
                return viewer.phase == .connected && host.incomingRegisteredSessions.first?.phase == .connected
            }, timeout: .seconds(19))
            XCTAssertEqual(cloud.offers.count, port == nil ? 2 : 3)
            XCTAssertEqual(cloud.answers.count, cloud.offers.count)
            XCTAssertEqual(Set(cloud.offers.map(\.id)).count, cloud.offers.count)
            XCTAssertTrue(cloud.answers.allSatisfy { !$0.contains(secret) && !$0.contains("JIKA-TURN") })
            XCTAssertNil(viewer.turnFallback)
            if port == nil {
                let hostOnly = try await viewer.transport.webView.evaluateJavaScript("window.hostOnly")
                XCTAssertEqual(hostOnly as? Bool, true)
                XCTAssertEqual(viewer.error, TURNError.allocation.localizedDescription)
            } else {
                XCTAssertTrue(viewer.usingTURN, viewer.route)
                let receiver = try XCTUnwrap(host.incomingRegisteredSessions.first)
                XCTAssertTrue(receiver.usingTURN, receiver.route)
                try await viewer.transport.send("turn relay")
                try await waitUntil { receiver.messages.last?.text == "turn relay" }
            }
            await manager.disconnect(host.ownFingerprint)
            if port == nil {
                let next = try XCTUnwrap(manager.connectUsingCloud(to: host.ownFingerprint)?.model)
                container.addSubview(next.transport.webView)
                try await waitUntil { next.phase == .connected && host.incomingRegisteredSessions.first?.phase == .connected }
                XCTAssertFalse(next.usingTURN)
                await manager.disconnect(host.ownFingerprint)
            }
        }
    }

    func testRecentCloudRouteOmitsSTUNAndRetriesOnceWithAllCandidates() async throws {
        try await exerciseRecentNonSignalRoute(push: false)
    }

    func testRecentAPNsRouteOmitsSTUNAndRetriesOnceWithAllCandidates() async throws {
        try await exerciseRecentNonSignalRoute(push: true)
    }

    private func exerciseRecentNonSignalRoute(push: Bool) async throws {
        let cloud = TestCloudMailbox()
        let (phoneKey, phonePrefs) = try device(), (hostKey, hostPrefs) = try device()
        let phoneRoutes = TestPushRoutes(), hostRoutes = TestPushRoutes()
        if push {
            try registerBilateral(phoneKey, with: hostKey, clientRoutes: phoneRoutes, hostRoutes: hostRoutes)
            ConnectionRoute.icloud.setEnabled(false, in: phonePrefs)
            ConnectionRoute.icloud.setEnabled(false, in: hostPrefs)
        } else {
            try phoneKey.pair(with: hostKey.pairingCode)
            try hostKey.pair(with: phoneKey.pairingCode)
            ConnectionRoute.apns.setEnabled(false, in: phonePrefs)
            ConnectionRoute.apns.setEnabled(false, in: hostPrefs)
        }
        var offers = 0
        weak var home: OutgoingConnections?
        let host = SessionModel(role: .mac, identityProvider: { hostKey }, cloudStore: cloud,
                                cloudPollInterval: .milliseconds(25), cloudPreferences: hostPrefs,
                                pushRouteStore: hostRoutes, sendAnswer: { token, session, _, _, _ in
            XCTAssertTrue(push)
            let viewer = try XCTUnwrap(home?.link(for: hostKey.fingerprint)?.model)
            let accepted = await viewer.receivePushAnswer(token, session: session)
            // The third delivery intentionally interrupts WebKit while it
            // applies this Answer. Only that in-flight call may fail.
            if offers != 3 { XCTAssertTrue(accepted) }
        })
        let phone = SessionModel(role: .phone, identityProvider: { phoneKey }, cloudStore: cloud,
                                 cloudPollInterval: .milliseconds(25), cloudPreferences: phonePrefs,
                                 pushRouteStore: phoneRoutes, sendPush: { signal, _, _, _ in
            XCTAssertTrue(push)
            offers += 1
            _ = await host.receivePushSignal(signal)
        })
        if push {
            phone.updatePushDeviceToken(Data(repeating: 1, count: 32))
            host.updatePushDeviceToken(Data(repeating: 2, count: 32))
        } else {
            phone.personalDevices = [PersonalDevice(id: hostKey.fingerprint, name: "Mac", kind: .mac)]
        }
        host.enableConcurrentRegisteredReception()
        // Force the first authenticated connection to use a host pair. Re-enable
        // STUN afterwards so that omitting it on the next Offer is observable.
        phone.useSTUN = false
        host.useSTUN = false
        var localAttempts = 0
        let manager = OutgoingConnections(setup: phone, localDiscovery: .init(availableRoutes: { [.hotspot] },
            connect: { _, _ in localAttempts += 1; throw URLError(.cannotFindHost) }))
        home = manager
        try await withLoopbackDevices([phone, host]) {
            let container = try XCTUnwrap(host.transport.webView.superview)
            let mount = host.$incomingRegisteredSessions.sink { sessions in
                for session in sessions where session.transport.webView.superview == nil {
                    session.transport.webView.frame = CGRect(x: 0, y: 0, width: 100, height: 80)
                    container.addSubview(session.transport.webView)
                }
            }
            defer { mount.cancel(); host.stopCloudListening() }
            if !push { host.enableAutomaticCloudListening() }
            let viewer = try XCTUnwrap(manager.connect(to: host.ownFingerprint)?.model)
            container.addSubview(viewer.transport.webView)
            @MainActor func connected() -> Bool {
                viewer.phase == .connected && host.incomingRegisteredSession(for: phone.ownFingerprint)?.phase == .connected
            }
            try await waitUntil({ connected() }, timeout: .seconds(25))
            // The very first pair can be peer-reflexive until mDNS settles.
            // Only a verified host/host selection should activate this shortcut.
            try await waitUntil { viewer.route == "UDP · host ↔ host" }
            let first = try XCTUnwrap(viewer.offerID)
            let stats = try await viewer.transport.connectionStatistics()
            XCTAssertTrue(stats.hasDirectUDPCandidatePair)
            XCTAssertNil(viewer.reducedPath)
            XCTAssertEqual(localAttempts, 1)
            XCTAssertEqual(stats.localCandidate?.candidateType, "host")
            XCTAssertEqual(stats.remoteCandidate?.candidateType, "host")
            phone.useSTUN = true
            host.useSTUN = true
            @MainActor func resume() {
                manager.clientWillResignActive()
                manager.clientDidEnterBackground()
                viewer.transport.webViewWebContentProcessDidTerminate(viewer.transport.webView)
                manager.clientDidBecomeActive()
            }
            resume()
            try await waitUntil({ viewer.offerID != first && connected() }, timeout: .seconds(25))
            XCTAssertTrue(viewer.reducedPath == .host, "hint=\(String(describing: viewer.recentRouteHint)) " +
                           "stun=\(viewer.useSTUN) retry=\(viewer.forceFullExchange) route=\(viewer.route) calls=\(offers + cloud.offers.count)")
            XCTAssertEqual(localAttempts, 1)
            guard viewer.reducedPath == .host else { await manager.disconnect(host.ownFingerprint); return }
            XCTAssertEqual(viewer.registeredConnectionRoute, push ? .apns : .icloud)
            try await waitUntil { viewer.route == "UDP · host ↔ host" }
            let second = try XCTUnwrap(viewer.offerID)

            // Drop just the next accelerated Answer at the WebKit boundary. No
            // packet is forged and the receiver still owns its pending attempt.
            var applied = false
            let observation = viewer.$phase.sink { phase in
                if phase == .connecting && viewer.reducedPath == .host && !applied {
                    applied = true
                    Task { @MainActor in
                        guard viewer.phase == .connecting else { return }
                        viewer.transport.webViewWebContentProcessDidTerminate(viewer.transport.webView)
                    }
                }
            }
            defer { observation.cancel() }
            resume()
            try await waitUntil({ applied && viewer.offerID != second && viewer.forceFullExchange && connected() },
                                timeout: .seconds(25))
            XCTAssertNil(viewer.reducedPath)
            XCTAssertEqual(localAttempts, 1)
            XCTAssertEqual(offers, push ? 4 : 0)
            XCTAssertEqual(cloud.offers.count, push ? 0 : 4)
            XCTAssertEqual(viewer.registeredConnectionRoute, push ? .apns : .icloud)
            viewer.draft = "after-full-retry"
            await viewer.send()
            try await waitUntil { host.incomingRegisteredSession(for: phone.ownFingerprint)?.messages.last?.text == "after-full-retry" }
            await manager.disconnect(host.ownFingerprint)
        }
    }

    func testCloudReceptionKeepsFourClientsConnectedIndependently() async throws {
        let cloud = TestCloudMailbox()
        let (first, host) = try devices(using: cloud)
        func pairedClient() throws -> SessionModel {
            let (identity, preferences) = try device()
            try identity.pair(with: host.ownCode)
            let client = SessionModel(role: .phone, identityProvider: { identity }, cloudStore: cloud,
                                      cloudPollInterval: .milliseconds(25), cloudPreferences: preferences,
                                      pushRouteStore: TestPushRoutes())
            try host.savePairingCode(client.ownCode)
            return client
        }
        let second = try pairedClient()
        let third = try pairedClient()
        let fourth = try pairedClient()
        host.setReceiverTerminalEnabled(true, for: first.ownFingerprint)
        host.setReceiverTerminalInputAllowed(false, for: first.ownFingerprint)
        host.setReceiverScreenDisplay(CGMainDisplayID(), for: second.ownFingerprint)
        host.enableConcurrentRegisteredReception()

        try await withLoopbackDevices([host, first, second, third, fourth]) {
            let container = try XCTUnwrap(host.transport.webView.superview)
            @MainActor func connected(_ client: SessionModel) -> Bool {
                // Production mounts incoming TransportViews as soon as reservation is published.
                for incoming in host.incomingRegisteredSessions where incoming.transport.webView.superview == nil {
                    incoming.transport.webView.frame = CGRect(x: 0, y: 0, width: 100, height: 80)
                    container.addSubview(incoming.transport.webView)
                }
                return client.phase == .connected && host.incomingRegisteredSessions.contains {
                    $0.peerFingerprint == client.ownFingerprint && $0.phase == .connected
                }
            }
            host.enableAutomaticCloudListening()
            defer { host.stopCloudListening() }

            first.connectUsingCloud()
            try await waitUntil({ connected(first) }, timeout: .seconds(25))
            second.connectUsingCloud()
            try await waitUntil({ connected(second) }, timeout: .seconds(25))
            third.connectUsingCloud()
            try await waitUntil({ connected(third) }, timeout: .seconds(25))
            fourth.connectUsingCloud()
            try await waitUntil({ connected(fourth) }, timeout: .seconds(25))
            XCTAssertTrue(connected(first))
            XCTAssertTrue(connected(second))
            XCTAssertTrue(connected(third))
            XCTAssertNil(fourth.error)
            try await waitUntil { first.remoteTerminalAllowed && second.remoteScreenAvailable }
            XCTAssertFalse(first.remoteScreenAvailable)
            XCTAssertFalse(first.remoteTerminalInputAllowed)
            XCTAssertFalse(second.remoteTerminalAllowed)
            host.setReceiverTerminalInputAllowed(true, for: first.ownFingerprint)
            try await waitUntil { first.remoteTerminalInputAllowed }
            XCTAssertFalse(second.remoteTerminalAllowed)
            XCTAssertEqual(host.incomingRegisteredSessions.count, 4)
            XCTAssertEqual(host.phase, .idle)
            XCTAssertTrue(host.cloudListening)

            await host.disconnectRegisteredDevice(first.ownFingerprint)
            try await waitUntil { first.phase == .ended && host.incomingRegisteredSessions.count == 3 }
            XCTAssertTrue(connected(second))
            XCTAssertTrue(connected(third))
            XCTAssertTrue(connected(fourth))
            XCTAssertTrue(second.remoteScreenAvailable)

            await first.reset()
            first.connectUsingCloud()
            try await waitUntil({ connected(first) }, timeout: .seconds(25))
            XCTAssertTrue(connected(second))
            XCTAssertTrue(connected(third))
            XCTAssertTrue(connected(fourth))
            await first.reset()
            await second.reset()
            await third.reset()
            await fourth.reset()
            await host.reset()
        }
    }

    func testConfiguredReceiverServicesAreAdvertisedAfterAuthenticationAndAcrossReconnects() async throws {
        let (phone, mac) = try devices(using: TestCloudMailbox())
        try await withLoopbackDevices([phone, mac], hideMacWindow: true) {
            let peer = phone.ownFingerprint
            mac.setReceiverTerminalEnabled(true, for: peer)
            mac.setReceiverTerminalInputAllowed(false, for: peer)
            mac.setReceiverScreenDisplay(CGMainDisplayID(), for: peer)
            mac.enableAutomaticCloudListening()
            defer { mac.stopCloudListening() }
            phone.connectUsingCloud()
            try await waitUntil({ phone.remoteTerminalAllowed && phone.remoteScreenAvailable }, timeout: .seconds(25))
            XCTAssertFalse(phone.remoteTerminalInputAllowed)
            XCTAssertNil(mac.registeredScreen)
            mac.setReceiverTerminalInputAllowed(true, for: peer)
            try await waitUntil { phone.remoteTerminalInputAllowed }
            XCTAssertTrue(phone.remoteScreenAvailable)
            mac.setReceiverScreenDisplay(nil, for: peer)
            try await waitUntil { !phone.remoteScreenAvailable }
            XCTAssertEqual(phone.phase, .connected)
            await phone.reset()
            try await waitUntil { mac.phase == .ended }
            phone.connectUsingCloud()
            try await waitUntil({ phone.remoteTerminalInputAllowed }, timeout: .seconds(25))
            XCTAssertFalse(phone.remoteScreenAvailable)
            await phone.reset()
            await mac.reset()
        }
    }

    func testConfiguredDisplayRecoversOnWakeUnlessSharingWasDisabled() async throws {
        let (phone, mac) = try devices(using: TestCloudMailbox())
        try await withLoopbackDevices([phone, mac], hideMacWindow: true) {
            let peer = phone.ownFingerprint
            let display = CGMainDisplayID()
            mac.setReceiverScreenDisplay(display, for: peer)
            let displayUUID = try XCTUnwrap(mac.terminalPeople.flatMap(\.devices).first { $0.id == peer }?.screenDisplayUUID)
            var availableDisplay: CGDirectDisplayID?
            mac.resolveReceiverScreenDisplay = { uuid in
                XCTAssertEqual(uuid, displayUUID)
                return availableDisplay
            }
            mac.enableAutomaticCloudListening()
            defer { mac.stopCloudListening() }

            for disableWhileWaiting in [false, true] {
                availableDisplay = nil
                phone.connectUsingCloud()
                try await waitUntil({ mac.registeredScreenPeer == peer && phone.terminalChannelReady }, timeout: .seconds(25))
                let connectedAt = try XCTUnwrap(mac.connectedAt)
                XCTAssertTrue(mac.receiverServices(for: peer).screenEnabled)
                XCTAssertNil(mac.registeredScreenDisplayID)
                XCTAssertFalse(phone.remoteScreenAvailable)

                if disableWhileWaiting { mac.setReceiverScreenDisplay(nil, for: peer) }
                availableDisplay = display
                NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
                if disableWhileWaiting {
                    phone.draft = "after wake"
                    await phone.send()
                    try await waitUntil { mac.messages.last?.text == "after wake" }
                    XCTAssertFalse(mac.receiverServices(for: peer).screenEnabled)
                    XCTAssertNil(mac.registeredScreenDisplayID)
                    XCTAssertFalse(phone.remoteScreenAvailable)
                } else {
                    try await waitUntil { phone.remoteScreenAvailable }
                    XCTAssertEqual(mac.registeredScreenDisplayID, display)
                    XCTAssertNil(mac.registeredScreenError)
                }
                XCTAssertEqual(mac.connectedAt, connectedAt)
                await phone.reset()
                try await waitUntil { mac.phase == .ended }
            }
            await mac.reset()
        }
    }

    func testRegisteredViewerCanWakeAnAlreadySleepingDisplayOnlyWhileAuthorized() async throws {
        let (phone, mac) = try devices(using: TestCloudMailbox())
        try await withLoopbackDevices([phone, mac], hideMacWindow: true) {
            var wakes = 0
            var postedInputs = 0
            var postedKeys: [GuestInputFrame.Key] = []
            let bounds = CGRect(x: 0, y: 0, width: 64, height: 32)
            let displayID = CGMainDisplayID()
            let screenInput = GuestScreenInput(environment: .init(
                isTrusted: { true }, sessionIsActive: { true },
                bounds: { $0 == displayID ? bounds : nil },
                keyboardDestination: { _ in .sessionKeyboard(focusedPID: nil) },
                post: { event, _ in
                    postedInputs += 1
                    if case .key(let key, _, _) = event { postedKeys.append(key) }
                    return nil
                }))
            var displayState = GuestScreenCapture.DisplayState.asleep
            var recording: GuestDisplaySleepTests.Recording?
            var captureEnvironment = GuestScreenCapture.Environment()
            captureEnvironment.sessionActive = { true }
            captureEnvironment.hasAccess = { true }
            captureEnvironment.hasAccessibilityAccess = { true }
            captureEnvironment.center = NotificationCenter()
            captureEnvironment.displayState = { _ in displayState }
            captureEnvironment.inputBounds = { _ in bounds }
            captureEnvironment.makeRecorder = { _, _, _, onStop in
                let next = GuestDisplaySleepTests.Recording(onStop: onStop)
                recording = next
                return next
            }
            captureEnvironment.requestDisplayWake = { wakes += 1; return true }
            mac.enableAutomaticCloudListening()
            defer { mac.stopCloudListening() }
            phone.connectUsingCloud()
            try await waitUntil({ phone.phase == .connected && mac.phase == .connected }, timeout: .seconds(25))
            mac.setRegisteredScreenDisplay(displayID, startCapture: { host, display in
                await host.startSharing(displayID: display, environment: captureEnvironment, input: screenInput)
            })
            let peer = phone.ownFingerprint
            mac.setReceiverScreenDisplay(displayID, for: peer)
            try await waitUntil { phone.remoteScreenAvailable }
            let viewer = try await phone.openRegisteredScreen()
            try await waitUntil { viewer.isRemoteDisplayAsleep }
            let host = try XCTUnwrap(mac.registeredScreen)
            XCTAssertNil(viewer.receivedImage)
            XCTAssertNil(host.sharedDisplay, "No frame or desktop geometry has been acquired")
            XCTAssertFalse(viewer.canSendRemoteControl)
            host.setRegisteredControlPolicy(true)
            try await waitUntil { viewer.canSendRemoteControl }
            let deliver = try XCTUnwrap(mac.transport.onGuestInput)
            var usedGrant: UUID?
            mac.transport.onGuestInput = { grant, frame in
                usedGrant = grant
                deliver(grant, frame)
            }
            viewer.requestRemoteDisplayWake()
            try await waitUntil { wakes == 1 }
            let grant = try XCTUnwrap(usedGrant)
            deliver(grant, .wakeDisplay)
            XCTAssertEqual(wakes, 1, "Rapid requests coalesce during wake")
            host.setRegisteredControlPolicy(false)
            try await waitUntil { !viewer.canSendRemoteControl }
            try await Task.sleep(for: .milliseconds(1_050))
            deliver(grant, .wakeDisplay)
            XCTAssertEqual(wakes, 1, "Withdrawn wake tokens cannot wake the host")
            XCTAssertTrue(viewer.isRemoteDisplayAsleep)
            XCTAssertNil(viewer.receivedImage)

            host.setRegisteredControlPolicy(true)
            try await waitUntil { viewer.canSendRemoteControl }
            viewer.requestRemoteDisplayWake()
            try await waitUntil { wakes == 2 }
            let wakeOnly = try XCTUnwrap(usedGrant)
            var renewedGrant: UUID?
            let notifyViewer = try XCTUnwrap(phone.transport.onGuestControlGrant)
            phone.transport.onGuestControlGrant = { grant in
                renewedGrant = grant
                notifyViewer(grant)
            }
            displayState = .awake(bounds)
            captureEnvironment.center.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
            try await waitUntil { recording != nil }
            try recording?.emitFrame(1)
            try await waitUntil { !viewer.isRemoteDisplayAsleep }
            let click = GuestInputFrame.click(x: 0.5, y: 0.5)
            try await waitUntil { renewedGrant != nil }
            let desktopGrant = try XCTUnwrap(renewedGrant)
            XCTAssertNotEqual(desktopGrant, wakeOnly)
            deliver(wakeOnly, click)
            XCTAssertEqual(postedInputs, 0, "A wake token never turns into a desktop input token")
            viewer.enqueueRemoteControl(click)
            try await waitUntil { postedInputs > 0 }

            viewer.enqueueRemoteControl(.key(.tab, modifiers: []))
            try await waitUntil { postedKeys == [.tab] }
            XCTAssertTrue(viewer.canSendRemoteControl)
            XCTAssertNil(host.remoteControlStatus)

            host.setRegisteredControlPolicy(false)
            try await waitUntil { !viewer.canSendRemoteControl }
            let revokedInputCount = postedInputs
            deliver(desktopGrant, click)
            XCTAssertEqual(postedInputs, revokedInputCount)

            host.setRegisteredControlPolicy(true)
            try await waitUntil { viewer.canSendRemoteControl }
            XCTAssertNotEqual(renewedGrant, desktopGrant)
            deliver(desktopGrant, click)
            XCTAssertEqual(postedInputs, revokedInputCount)
            viewer.enqueueRemoteControl(click)
            try await waitUntil { postedInputs == revokedInputCount + 1 }

            mac.setReceiverScreenControlAllowed(true, for: peer)
            let configured = mac.receiverServices(for: peer)
            XCTAssertTrue(configured.screenEnabled && configured.screenControlAllowed)
            let preSleepGrant = try XCTUnwrap(usedGrant)
            captureEnvironment.center.post(name: NSWorkspace.willSleepNotification, object: nil)
            try await waitUntil { !phone.remoteScreenAvailable && mac.registeredScreen == nil && phone.registeredScreen == nil }
            XCTAssertEqual(mac.registeredScreenError, L("screen.sharing.ended.sleep"))
            XCTAssertEqual(mac.receiverServices(for: peer), configured)
            NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
            try await waitUntil { phone.remoteScreenAvailable }
            deliver(preSleepGrant, click)
            XCTAssertEqual(postedInputs, revokedInputCount + 1)
            XCTAssertEqual(mac.receiverServices(for: peer), configured)
        }
    }

    func testMacSidebarKeepsScreenBrowserAndFilesOnTheSameConnection() async throws {
        let (viewer, host) = try devices(using: TestCloudMailbox(sharesAppleAccount: true), initiatorRole: .mac)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let shared = folder.appendingPathComponent("Studio")
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await withLoopbackDevices([viewer, host]) {
            host.enableAutomaticCloudListening()
            defer { host.stopCloudListening() }
            viewer.connectUsingCloud()
            try await waitUntil({ viewer.terminalChannelReady && host.terminalChannelReady }, timeout: .seconds(25))
            var captures = 0
            host.setRegisteredScreenDisplay(CGMainDisplayID()) { _, _ in captures += 1 }
            host.setBrowserAllowed(true, for: viewer.ownFingerprint)
            try host.setSharedFolder(shared, access: .readWrite, for: viewer.ownFingerprint)
            try await waitUntil { viewer.remoteScreenAvailable && viewer.browser.allowed && viewer.files.access == .readWrite }

            let defaults = viewer.cloudPreferences
            defaults.set("dark", forKey: JIKAStyle.appearancePreferenceKey)
            let setup = SessionModel(role: .mac, identityProvider: { throw PairingError.missingPeer }, cloudPreferences: defaults)
            let connections = MacConnections(setup: setup)
            let workspace = connections.terminalWorkspace
            let peer = TerminalWorkspace.RemotePeer(session: viewer, name: "Studio Mac")
            let shellID = try XCTUnwrap(workspace.createLocalTerminalForPeer(in: shared, environment: [
                "SHELL": "/bin/zsh", "HOME": folder.path, "ZDOTDIR": folder.path, "PATH": "/bin:/usr/bin"
            ]))
            let shell = try XCTUnwrap(workspace.localTerminals.first)
            _ = try await shell.display.snapshot()
            shell.display.append(Data("\u{1b}]2;JIKA · macOS\u{7}\u{1b}]7501;state=working\u{7}".utf8))
            let browser = try XCTUnwrap(workspace.openTool(.browser, for: peer))
            let page = try XCTUnwrap(browser.browserTabs?.selectedTab)
            let files = try XCTUnwrap(workspace.openTool(.files, for: peer))
            let screen = try XCTUnwrap(workspace.openTool(.screen, for: peer))
            let navigation = MacWorkspaceNavigation()
            navigation.page = .terminal
            let name = "JIKA.Sidebar." + UUID().uuidString
            let window = UnifiedWorkspaceWindow(workspace: workspace, navigation: navigation,
                                                autosaveName: name, appearancePreferences: defaults) {
                MacUnifiedView(model: setup, connections: connections, guestReception: MacGuestReception(preferences: defaults),
                               navigation: navigation, openTerminal: { _, _ in })
            }
            defer {
                workspace.closeAll()
                window.close()
                NSWindow.removeFrame(usingName: name + ".v2")
            }
            window.makeKeyAndOrderFront(nil)
            try await waitUntil { captures == 1 && workspace.stripAnchor?.bounds.height == 32 }
            let stream = try XCTUnwrap(viewer.registeredScreen)
            let connection = try XCTUnwrap(viewer.connectedAt)
            defaults.set("sidebar", forKey: MacWorkspaceTabLayout.key)
            try await waitUntil { (workspace.stripAnchor?.bounds.height ?? 0) > 32 && shell.programStatus == .working }
            XCTAssertEqual(workspace.selectedTabID, screen.id)
            XCTAssertTrue(viewer.registeredScreen === stream)
            try await attachWorkspacePreview(window, "shared-screen")
            navigation.showPreferences(.general)
            try await attachWorkspacePreview(window, "mixed-settings")
            window.closePage()
            XCTAssertEqual(workspace.selectedTabID, screen.id)
            window.setContentSize(NSSize(width: 540, height: 380))
            try await waitUntil { workspace.stripAnchor?.bounds.width == 180 }
            try await attachWorkspacePreview(window, "shared-screen-compact")
            workspace.selectTab(files.id)
            try await attachWorkspacePreview(window, "files-compact")
            workspace.selectTab(browser.id)
            try await attachWorkspacePreview(window, "browser-compact")
            defaults.set("top", forKey: MacWorkspaceTabLayout.key)
            try await waitUntil { workspace.stripAnchor?.bounds.height == 32 }
            XCTAssertTrue(browser.browserTabs?.selectedTab === page)
            workspace.selectTab(screen.id)
            XCTAssertTrue(viewer.registeredScreen === stream)
            XCTAssertEqual(captures, 1)
            XCTAssertEqual(viewer.connectedAt, connection)
            XCTAssertEqual(workspace.tabs.map(\.id), [shellID, browser.id, files.id, screen.id])
            XCTAssertEqual(shell.state, .active)
            XCTAssertEqual(shell.programStatus, .working)

            // The add button follows the last tab in the scrolling sidebar.
            // It should present the same remote choices as the title bar.
            workspace.setRemotePeers([peer])
            workspace.closeTab(files.id)
            defaults.set("sidebar", forKey: MacWorkspaceTabLayout.key)
            try await waitUntil { workspace.stripAnchor?.bounds.width == 180 && workspace.hasRemoteTabChoices }
            let existing = Set(NSApp.windows.filter(\.isVisible).map(\.windowNumber))
            let strip = try XCTUnwrap(workspace.stripAnchor)
            let buttonHeight = MacNewTabButton.sidebarHeight
            let rowHeight = MacSidebarTab.rowHeight(count: workspace.tabs.count, available: strip.visibleRect.height - buttonHeight)
            let add = NSPoint(x: strip.bounds.midX, y: CGFloat(workspace.tabs.count) * rowHeight + buttonHeight / 2)
            XCTAssertTrue(strip.visibleRect.contains(add))
            try clickWorkspace(strip.convert(add, to: nil), window: window)
            @MainActor func picker() -> NSWindow? {
                NSApp.windows.first { $0.isVisible && !existing.contains($0.windowNumber) && $0.frame.width >= 268 }
            }
            try await waitUntil { workspace.showingNewTabDestinations && picker() != nil }
            let menu = try XCTUnwrap(picker())
            try await attachWorkspacePreview(menu, "sidebar-destinations")
            XCTAssertEqual(workspace.localTerminals.map(\.id), [shellID])
            try clickWorkspace(NSPoint(x: menu.frame.width / 2, y: 34), window: menu)
            try await waitUntil { !workspace.showingNewTabDestinations && workspace.selectedTab?.tool?.kind == .files }
            XCTAssertEqual(workspace.tabs.count, 4)
            XCTAssertEqual(viewer.connectedAt, connection)
        }
    }

    func testHiddenMacScreenTabClosesOnlyVideoAndReopensOnSelection() async throws {
        let (viewer, host) = try devices(using: TestCloudMailbox(sharesAppleAccount: true), initiatorRole: .mac)
        try await withLoopbackDevices([viewer, host]) {
            host.enableAutomaticCloudListening()
            defer { host.stopCloudListening() }
            viewer.connectUsingCloud()
            try await waitUntil({ viewer.terminalChannelReady && host.terminalChannelReady }, timeout: .seconds(25))
            host.setRemoteTerminalAllowed(true)
            var captures = 0
            host.setRegisteredScreenDisplay(CGMainDisplayID()) { _, _ in captures += 1 }
            try await waitUntil { viewer.remoteScreenAvailable && viewer.remoteTerminalAllowed }

            let workspace = TerminalWorkspace(model: viewer)
            defer { workspace.closeAll() }
            let pane = NSHostingView(rootView: TerminalWorkspaceView(workspace: workspace))
            pane.frame = CGRect(x: 0, y: 0, width: 600, height: 400)
            try XCTUnwrap(viewer.transport.webView.superview).addSubview(pane)
            let other = try XCTUnwrap(workspace.createLocalTerminalForPeer(environment: ["SHELL":"/bin/sh", "PATH":"/bin:/usr/bin"]))
            let peer = TerminalWorkspace.RemotePeer(session: viewer, name: "Office Mac")
            let tab = try XCTUnwrap(workspace.openTool(.screen, for: peer))
            try await waitUntil { captures == 1 }
            let first = try XCTUnwrap(viewer.registeredScreen)
            let connection = try XCTUnwrap(viewer.connectedAt)

            workspace.selectTab(other)
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertTrue(viewer.registeredScreen === first)
            workspace.selectTab(tab.id)
            try await Task.sleep(for: .seconds(10.5))
            XCTAssertTrue(viewer.registeredScreen === first)
            XCTAssertEqual(captures, 1)

            let hiddenAt = ContinuousClock.now
            workspace.selectTab(other)
            try await waitUntil({ viewer.registeredScreen == nil && host.registeredScreen == nil }, timeout: .seconds(15))
            XCTAssertGreaterThanOrEqual(hiddenAt.duration(to: .now), .seconds(9.8))
            XCTAssertEqual(first.phase, .ended)
            XCTAssertEqual(viewer.connectedAt, connection)
            XCTAssertTrue(viewer.remoteScreenAvailable && viewer.remoteTerminalAllowed && viewer.terminalChannelReady)
            XCTAssertEqual(workspace.toolTabs.map(\.id), [tab.id])

            workspace.selectTab(tab.id)
            try await waitUntil { captures == 2 && host.registeredScreen != nil }
            XCTAssertNotEqual(viewer.registeredScreen?.registeredScreenID, first.registeredScreenID)
            workspace.closeTab(tab.id)
            try await waitUntil { host.registeredScreen == nil }
            XCTAssertEqual(viewer.phase, .connected)
        }
    }

    func testHiddenMacScreenTabKeepsClipboardSyncWithoutVideoUntilTheSyncStops() async throws {
        let (viewer, host) = try devices(using: TestCloudMailbox(sharesAppleAccount: true), initiatorRole: .mac)
        try await withLoopbackDevices([viewer, host]) {
            let local = NSPasteboard.withUniqueName()
            let remote = NSPasteboard.withUniqueName()
            defer { local.releaseGlobally(); remote.releaseGlobally() }
            let bounds = CGRect(x: 0, y: 0, width: 320, height: 192)
            var recording: GuestDisplaySleepTests.Recording?
            var captureEnvironment = GuestScreenCapture.Environment()
            captureEnvironment.sessionActive = { true }
            captureEnvironment.hasAccess = { true }
            captureEnvironment.hasAccessibilityAccess = { true }
            captureEnvironment.center = NotificationCenter()
            captureEnvironment.displayState = { _ in .awake(bounds) }
            captureEnvironment.inputBounds = { _ in bounds }
            captureEnvironment.makeRecorder = { _, _, _, onStop in
                let next = GuestDisplaySleepTests.Recording(onStop: onStop)
                recording = next
                return next
            }
            let screenInput = GuestScreenInput(environment: .init(isTrusted: { true }, permitsInteraction: { true },
                bounds: { _ in bounds }, focusedApplication: { _ in nil }, post: { _ in true }))
            host.enableAutomaticCloudListening()
            defer { host.stopCloudListening() }
            viewer.connectUsingCloud()
            try await waitUntil({ viewer.terminalChannelReady && host.terminalChannelReady }, timeout: .seconds(25))
            host.setRemoteTerminalAllowed(true)
            var captures = 0
            host.setRegisteredScreenDisplay(CGMainDisplayID()) { screen, display in
                captures += 1
                screen.screenPasteboard = remote
                await screen.startSharing(displayID: display, environment: captureEnvironment, input: screenInput)
            }
            try await waitUntil { viewer.remoteScreenAvailable && viewer.remoteTerminalAllowed }

            let workspace = TerminalWorkspace(model: viewer)
            defer { workspace.closeAll() }
            let pane = NSHostingView(rootView: TerminalWorkspaceView(workspace: workspace))
            pane.frame = CGRect(x: 0, y: 0, width: 600, height: 400)
            try XCTUnwrap(viewer.transport.webView.superview).addSubview(pane)
            let other = try XCTUnwrap(workspace.createLocalTerminalForPeer(environment: ["SHELL":"/bin/sh", "PATH":"/bin:/usr/bin"]))
            let peer = TerminalWorkspace.RemotePeer(session: viewer, name: "Office Mac")
            let tab = try XCTUnwrap(workspace.openTool(.screen, for: peer))
            try await waitUntil { captures == 1 && recording != nil }
            let screen = try XCTUnwrap(viewer.registeredScreen)
            let hostScreen = try XCTUnwrap(host.registeredScreen)
            screen.screenPasteboard = local
            try recording?.emitFrame(1, width: 320, height: 192)
            try await waitUntil { screen.receivedImage != nil }
            hostScreen.setRegisteredControlPolicy(true)
            try await waitUntil { screen.canSyncClipboard }
            screen.setClipboardEnabled(true)
            try await waitUntil { hostScreen.clipboardEnabled }

            let hiddenAt = ContinuousClock.now
            workspace.selectTab(other)
            try await waitUntil({ host.transport.guestVideoViewerPaused }, timeout: .seconds(15))
            XCTAssertGreaterThanOrEqual(hiddenAt.duration(to: .now), .seconds(9.8))
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertTrue(viewer.registeredScreen === screen && host.registeredScreen === hostScreen,
                          "A screen that syncs the clipboard stays open out of view")
            XCTAssertEqual(captures, 1)
            XCTAssertNil(screen.receivedImage)
            XCTAssertTrue(screen.clipboardEnabled && hostScreen.clipboardEnabled)
            local.clearContents()
            local.setString("hidden viewer copy", forType: .string)
            try await waitUntil { remote.string(forType: .string) == "hidden viewer copy" }
            remote.clearContents()
            remote.setString("hidden host copy", forType: .string)
            try await waitUntil { local.string(forType: .string) == "hidden host copy" }

            workspace.selectTab(tab.id)
            try await waitUntil { !host.transport.guestVideoViewerPaused && screen.receivedImage != nil }
            XCTAssertTrue(viewer.registeredScreen === screen)
            XCTAssertEqual(captures, 1)

            workspace.selectTab(other)
            try await waitUntil({ host.transport.guestVideoViewerPaused }, timeout: .seconds(15))
            XCTAssertTrue(viewer.registeredScreen === screen)
            hostScreen.setRegisteredControlPolicy(false)
            try await waitUntil({ viewer.registeredScreen == nil && host.registeredScreen == nil }, timeout: .seconds(15))
            XCTAssertFalse(screen.clipboardEnabled)
            XCTAssertTrue(viewer.remoteScreenAvailable && viewer.remoteTerminalAllowed && viewer.terminalChannelReady)
            XCTAssertEqual(workspace.toolTabs.map(\.id), [tab.id])
        }
    }

    func testRegisteredPeerReceivesIndependentToolGrantsAndLiveRevocations() async throws {
        let (phone, mac) = try devices(using: TestCloudMailbox(), receiveQuality: .low, minimumFPS: 2.5)
        try await withLoopbackDevices([phone, mac], hideMacWindow: true) {
            var requests = 0
            mac.enableAutomaticCloudListening()
            defer { mac.stopCloudListening() }
            phone.connectUsingCloud()
            try await waitUntil({ phone.phase == .connected && mac.phase == .connected }, timeout: .seconds(25))
            try await waitUntil { phone.terminalChannelReady && mac.terminalChannelReady }

            XCTAssertFalse(phone.remoteTerminalAllowed)
            XCTAssertFalse(phone.remoteScreenAvailable)
            do {
                _ = try await phone.openRegisteredScreen()
                XCTFail("A registered peer opened a screen without the Mac's grant")
            } catch {}
            XCTAssertNil(mac.registeredScreen)
            mac.setRemoteTerminalAllowed(true)
            try await waitUntil { phone.remoteTerminalAllowed }
            XCTAssertFalse(phone.remoteScreenAvailable)
            let displayID = CGMainDisplayID()
            mac.setRegisteredScreenDisplay(displayID, startCapture: { screen, selectedDisplay in
                XCTAssertEqual(selectedDisplay, displayID)
                XCTAssertEqual(screen.videoPreference, ScreenVideoPreference(quality: .low, minimumFPS: 2.5),
                               "The saved preference arrives before capture starts")
                requests += 1
            })
            try await waitUntil { phone.remoteScreenAvailable }
            XCTAssertNil(mac.registeredScreen)
            XCTAssertEqual(requests, 0)
            // A selected ICE route may change after connection. It is still the same peer and active grant.
            let connectedAt = try XCTUnwrap(mac.connectedAt)
            mac.transport.onEvent?(.connected(route: "UDP · host ↔ srflx"))
            XCTAssertEqual(mac.connectedAt, connectedAt)
            XCTAssertEqual(mac.peerPublicKeys?.fingerprint, phone.ownFingerprint)
            XCTAssertEqual(phone.peerPublicKeys?.fingerprint, mac.ownFingerprint)
            XCTAssertEqual(mac.registeredScreenDisplayID, displayID)
            let first = try await phone.openRegisteredScreen()
            try await waitUntil { requests == 1 }
            let firstHost = try XCTUnwrap(mac.registeredScreen)
            let oldID = try XCTUnwrap(firstHost.registeredScreenID)
            XCTAssertFalse(firstHost.isSharing)
            XCTAssertFalse(firstHost.permitsRemoteControl)
            XCTAssertNil(first.receivedImage)
            phone.closeRegisteredScreen(first)
            try await waitUntil { firstHost.phase == .ended && mac.registeredScreen == nil }
            XCTAssertTrue(phone.remoteScreenAvailable)
            XCTAssertTrue(phone.remoteTerminalAllowed)
            XCTAssertEqual(phone.phase, .connected)
            XCTAssertTrue(phone.terminalChannelReady)

            let viewer = try await phone.openRegisteredScreen()
            try await waitUntil { requests == 2 }
            let host = try XCTUnwrap(mac.registeredScreen)
            let id = try XCTUnwrap(host.registeredScreenID)
            XCTAssertNotEqual(id, oldID)
            XCTAssertEqual(viewer.registeredScreenID, id)
            do {
                try await phone.transport.requestVideoQuality(.init(quality: .high, minimumFPS: 0.5), screenID: oldID)
                XCTFail("A closed screen's quality request affected its replacement")
            } catch {}
            XCTAssertEqual(host.videoPreference, ScreenVideoPreference(quality: .low, minimumFPS: 2.5))
            for fps: Double in [0.5, 11] {
                let updated = ScreenVideoPreference(quality: .medium, minimumFPS: fps)
                try await phone.transport.requestVideoQuality(updated, screenID: id)
                try await waitUntil { host.videoPreference == updated }
            }
            let packets = try await GuestVideoTestSource.packets(width: 320, height: 180)
            let packet = try XCTUnwrap(packets.first)
            do {
                _ = try await mac.transport.sendGuestVideoPacket(packet, screenID: oldID)
                XCTFail("Video from a closed request was sent to its replacement")
            } catch {}
            // Drive the same media sender with a synthetic frame instead of capturing the test machine.
            let delivery = try await mac.transport.sendGuestVideoPacket(packet, screenID: id)
            XCTAssertEqual(delivery, .delivered)
            try await waitUntil { viewer.receivedImage?.width == 320 }
            XCTAssertFalse(viewer.canSendRemoteControl)
            do {
                try await mac.transport.setGuestDisplayAsleep(true, screenID: oldID)
                XCTFail("A closed screen changed its replacement's power state")
            } catch {}
            try await mac.transport.resetGuestVideo(screenID: id)
            try await mac.transport.setGuestDisplayAsleep(true, screenID: id)
            try await waitUntil { viewer.isRemoteDisplayAsleep && viewer.receivedImage == nil }
            XCTAssertTrue(phone.registeredScreen === viewer)
            XCTAssertTrue(phone.remoteTerminalAllowed)
            XCTAssertTrue(phone.remoteScreenAvailable)
            let originalInput = mac.transport.onGuestInput
            var receivedInputs = [GuestInputFrame]()
            mac.transport.onGuestInput = { _, frame in receivedInputs.append(frame) }
            viewer.requestRemoteDisplayWake()
            // The view-only screen can resume when the host wakes its own display.
            try await mac.transport.setGuestDisplayAsleep(false, screenID: id)
            try await waitUntil { !viewer.isRemoteDisplayAsleep }
            XCTAssertFalse(viewer.canSendRemoteControl)
            _ = try await mac.transport.sendGuestVideoPacket(packet, screenID: id)
            try await waitUntil { viewer.receivedImage?.width == 320 }
            XCTAssertTrue(receivedInputs.isEmpty)
            mac.transport.onGuestInput = originalInput
            mac.setRemoteTerminalAllowed(false)
            try await waitUntil { !phone.remoteTerminalAllowed }
            XCTAssertTrue(phone.remoteScreenAvailable)
            XCTAssertEqual(viewer.receivedImage?.width, 320)
            phone.closeRegisteredScreen(first)
            XCTAssertTrue(phone.registeredScreen === viewer)
            mac.setRemoteTerminalAllowed(true)
            try await waitUntil { phone.remoteTerminalAllowed }
            mac.setRegisteredScreenDisplay(nil)
            try await waitUntil {
                !phone.remoteScreenAvailable && phone.registeredScreen == nil && viewer.phase == .ended
            }
            XCTAssertNil(viewer.receivedImage)
            XCTAssertNil(mac.registeredScreen)
            XCTAssertEqual(host.phase, .ended)
            XCTAssertTrue(phone.remoteTerminalAllowed)
            do {
                _ = try await phone.openRegisteredScreen()
                XCTFail("The peer reopened a screen after revocation")
            } catch {}
            XCTAssertEqual(requests, 2)
            XCTAssertEqual(mac.phase, .connected)
            XCTAssertTrue(mac.terminalChannelReady)
            // A capture source can disappear after consent, before the native stream starts.
            mac.setRegisteredScreenDisplay(displayID, startCapture: { screen, _ in
                await screen.startSharing(displayID: kCGNullDirectDisplay)
            })
            let peer = phone.ownFingerprint
            mac.setReceiverScreenDisplay(displayID, for: peer)
            mac.setReceiverScreenControlAllowed(true, for: peer)
            let configured = mac.receiverServices(for: peer)
            XCTAssertTrue(configured.screenEnabled && configured.screenControlAllowed)
            try await waitUntil { phone.remoteScreenAvailable }
            let missingDisplay = try? await phone.openRegisteredScreen()
            try await waitUntil {
                mac.registeredScreenError != nil && !phone.remoteScreenAvailable && phone.registeredScreen == nil
            }
            if let missingDisplay { XCTAssertEqual(missingDisplay.phase, .ended) }
            XCTAssertEqual(mac.receiverServices(for: peer), configured)
            XCTAssertNil(mac.registeredScreenDisplayID)
            NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
            try await waitUntil { phone.remoteScreenAvailable }
            XCTAssertEqual(mac.registeredScreenDisplayID, displayID)
            XCTAssertNil(mac.registeredScreenError)
            XCTAssertEqual(mac.receiverServices(for: peer), configured)
            XCTAssertTrue(phone.remoteTerminalAllowed)
            phone.draft = "Message after closing screen sharing"
            await phone.send()
            try await waitUntil { mac.messages.last?.text == phone.messages.last?.text && !mac.messages.isEmpty }
            await phone.reset()
            await mac.reset()
            XCTAssertNil(mac.connectedAt)
            XCTAssertNil(mac.peerPublicKeys)
        }
    }

    func testMacCanConnectToAnotherMacWhileWindowIsHidden() async throws {
        let store = TestCloudMailbox()
        let (sender, recipient) = try devices(using: store, initiatorRole: .mac)
        try await withLoopbackDevices([sender, recipient], hideMacWindow: true) {
            let recipientPerson = try XCTUnwrap(sender.terminalPeople.first { person in
                person.devices.contains { $0.id == recipient.ownFingerprint }
            }?.id)
            let senderPerson = try XCTUnwrap(recipient.terminalPeople.first { person in
                person.devices.contains { $0.id == sender.ownFingerprint }
            }?.id)
            sender.setTerminalAllowed(true, for: recipientPerson)
            recipient.enableAutomaticCloudListening()
            sender.enableAutomaticCloudListening()
            defer { recipient.stopCloudListening() }
            defer { sender.stopCloudListening() }
            XCTAssertTrue(sender.cloudListening)
            sender.connectUsingCloud()
            XCTAssertFalse(sender.cloudListening)
            try await waitUntil({ sender.phase == .connected && recipient.phase == .connected }, timeout: .seconds(25))
            try await waitUntil { sender.terminalChannelReady && recipient.terminalChannelReady }
            let pair = "\(sender.ownFingerprint)-\(recipient.ownFingerprint)"
            XCTAssertEqual(store.offerPairs, [pair])
            XCTAssertEqual(store.answerPairs, [pair])
            XCTAssertTrue(sender.route.contains("UDP"))
            XCTAssertTrue(sender.isConnectingToPeer)
            XCTAssertFalse(recipient.isConnectingToPeer)
            XCTAssertTrue(sender.canOpenRemoteTerminal)
            XCTAssertFalse(recipient.canOpenRemoteTerminal)
            XCTAssertFalse(sender.canShareLocalTerminal)
            XCTAssertTrue(sender.remoteTerminalPreference)
            XCTAssertFalse(sender.allowRemoteTerminal)
            XCTAssertTrue(recipient.canShareLocalTerminal)
            XCTAssertFalse(recipient.remoteTerminalPreference)
            XCTAssertFalse(recipient.allowRemoteTerminal)
            recipient.setTerminalAllowed(true, for: senderPerson)
            XCTAssertTrue(recipient.allowRemoteTerminal)
            sender.draft = "Direct Mac-to-Mac test"
            await sender.send()
            try await waitUntil { recipient.messages.last?.text == "Direct Mac-to-Mac test" }
            try await waitUntil { store.slots.isEmpty }
            recipient.setTerminalAllowed(false, for: senderPerson)
            await sender.reset()
            try await waitUntil { recipient.phase == .ended }
            sender.connectUsingCloud()
            try await waitUntil({ sender.phase == .connected && recipient.phase == .connected }, timeout: .seconds(25))
            XCTAssertEqual(recipient.peerFingerprint, sender.ownFingerprint)
            XCTAssertFalse(recipient.remoteTerminalPreference)
            XCTAssertFalse(recipient.allowRemoteTerminal)
            XCTAssertFalse(sender.allowRemoteTerminal)
            recipient.stopCloudListening()
            await sender.reset()
            XCTAssertTrue(sender.cloudListening)
            await recipient.reset()
        }
    }

    func testMacAcceptsCloudOfferBeforeItsWindowOpens() async throws {
        let (phone, mac) = try devices(using: TestCloudMailbox(sharesAppleAccount: true))
        try await withLoopbackDevices([phone, mac], unmountedDevice: mac) {
            mac.enableAutomaticCloudListening()
            defer { mac.stopCloudListening() }
            phone.connectUsingCloud()
            try await waitUntil({ phone.phase == .connected && mac.phase == .connected }, timeout: .seconds(25))
            try await waitUntil { phone.terminalChannelReady && mac.terminalChannelReady }
            XCTAssertNil(mac.transport.webView.window)
            XCTAssertFalse(mac.allowRemoteTerminal)
            mac.setReceiverTerminalEnabled(true, for: phone.ownFingerprint)
            mac.setReceiverTerminalInputAllowed(true, for: phone.ownFingerprint)
            try await waitUntil { phone.remoteTerminalInputAllowed }
            phone.openTerminal(columns: 80, rows: 24)
            try await waitUntil { phone.remoteTerminalTabsAvailable && phone.canCreateRemoteTerminalTab }
            NotificationCenter.default.post(name: .CKAccountChanged, object: nil)
            try await waitUntil { !mac.allowRemoteTerminal && !phone.canCreateRemoteTerminalTab }
            XCTAssertTrue(mac.remoteTerminalPreference)
            await phone.reset()
            await mac.reset()
        }
    }
    #endif

    func testAutomaticCloudListeningTracksPairingAndTemporaryPauses() async throws {
        let store = TestCloudMailbox()
        let (phone, mac) = try devices(using: store, initiallyPaired: false)
        XCTAssertFalse(mac.cloudListening)
        XCTAssertTrue(store.fetchedPairs.isEmpty)
        mac.enableAutomaticCloudListening()
        defer { mac.stopCloudListening() }
        XCTAssertFalse(mac.cloudListening)

        mac.pairingInput = phone.ownCode
        mac.pair()
        XCTAssertTrue(mac.cloudListening)
        let pair = "\(phone.ownFingerprint)-\(mac.ownFingerprint)"
        try await waitUntil { store.fetchedPairs.contains(pair) }

        mac.personalDiscoveryBusy = true
        XCTAssertFalse(mac.cloudListening)
        mac.personalDiscoveryBusy = false
        XCTAssertTrue(mac.cloudListening)
        mac.forgetPeer()
        XCTAssertFalse(mac.cloudListening)

        mac.pairingInput = phone.ownCode
        mac.pair()
        XCTAssertTrue(mac.cloudListening)
        mac.stopCloudListening()
        await mac.reset()
        XCTAssertFalse(mac.cloudListening)
    }

    func testIdleCloudPollingWaitsLongerOnlyForLargeDeviceLists() {
        XCTAssertEqual(SessionModel.cloudIdleCap(mailboxes: 1), 10)
        XCTAssertEqual(SessionModel.cloudIdleCap(mailboxes: 4), 10)
        XCTAssertEqual(SessionModel.cloudIdleCap(mailboxes: 8), 20)
        XCTAssertEqual(SessionModel.cloudIdleCap(mailboxes: 12), 30)
        // Never slower than the cap every list had before.
        XCTAssertEqual(SessionModel.cloudIdleCap(mailboxes: 40), 30)
    }

    func testResetIgnoresLateCloudAccountResult() async throws {
        let store = TestCloudMailbox()
        let (phone, _) = try devices(using: store)
        var gate: CheckedContinuation<Void, Never>?
        store.check = { await withCheckedContinuation { gate = $0 } }
        phone.connectUsingCloud()
        try await waitUntil { gate != nil }
        XCTAssertEqual(phone.connectionProgress?.stage, .preparing)
        await phone.reset()
        gate?.resume()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(phone.cloudBusy)
        XCTAssertEqual(phone.phase, .idle)
        XCTAssertNil(phone.connectionProgress)
        XCTAssertTrue(store.offers.isEmpty)
        XCTAssertTrue(phone.outbound.isEmpty)
    }

    func testDisablingCloudCancelsOutstandingOfferAndRestoresListeningWhenEnabled() async throws {
        let store = TestCloudMailbox()
        let (client, host) = try devices(using: store)
        var blocked: CheckedContinuation<Void, Never>?
        store.check = { await withCheckedContinuation { blocked = $0 } }
        client.connectUsingCloud()
        try await waitUntil { blocked != nil }
        ConnectionRoute.icloud.setEnabled(false, in: client.cloudPreferences)
        client.connectionRoutesDidChange()
        blocked?.resume()
        try await waitUntil { client.phase == .idle }
        client.connectUsingCloud()
        XCTAssertTrue(store.offers.isEmpty)
        XCTAssertFalse(client.cloudBusy)
        store.check = {}
        ConnectionRoute.icloud.setEnabled(false, in: host.cloudPreferences)
        host.enableAutomaticCloudListening()
        XCTAssertFalse(host.cloudListening)
        ConnectionRoute.icloud.setEnabled(true, in: host.cloudPreferences)
        host.connectionRoutesDidChange()
        XCTAssertTrue(host.cloudListening)
        defer { host.stopCloudListening() }
        ConnectionRoute.icloud.setEnabled(true, in: client.cloudPreferences)
        client.connectionRoutesDidChange()
        try await withLoopbackDevices([client, host]) {
            client.connectUsingCloud()
            try await waitUntil { client.phase == .connected && host.phase == .connected }
            XCTAssertEqual(host.registeredConnectionRoute, .icloud)
            ConnectionRoute.apns.setEnabled(false, in: host.cloudPreferences)
            host.connectionRoutesDidChange()
            XCTAssertEqual(host.phase, .connected)
            ConnectionRoute.icloud.setEnabled(false, in: host.cloudPreferences)
            host.connectionRoutesDidChange()
            try await waitUntil { host.phase == .idle }
            await client.reset()
        }
    }

    func testDisabledPushDoesNotEnrollOrConsumeIncomingRequests() async throws {
        let (_, host) = try devices(using: TestCloudMailbox())
        host.updatePushDeviceToken(Data(repeating: 1, count: 32))
        XCTAssertTrue(host.canSetUpPush)
        host.issueMacRegistrationQR()
        XCTAssertNotNil(host.pushPairingQR)
        ConnectionRoute.apns.setEnabled(false, in: host.cloudPreferences)
        host.connectionRoutesDidChange()
        XCTAssertNil(host.pushPairingQR)
        XCTAssertFalse(host.canSetUpPush)
        XCTAssertFalse(host.pushDeviceTokenAvailable)
        host.updatePushDeviceToken(Data(repeating: 2, count: 32))
        XCTAssertFalse(host.pushDeviceTokenAvailable)
        host.issueMacRegistrationQR()
        XCTAssertNil(host.pushPairingQR)
        let received = await host.receivePushSignal("PLS1.test")
        XCTAssertFalse(received)
        XCTAssertTrue(host.pushProgress.attempts.isEmpty)
        ConnectionRoute.apns.setEnabled(true, in: host.cloudPreferences)
        host.connectionRoutesDidChange()
        host.issueMacRegistrationQR()
        XCTAssertNil(host.pushPairingQR)
        host.updatePushDeviceToken(Data(repeating: 1, count: 32))
        XCTAssertTrue(host.pushDeviceTokenAvailable)
        host.issueMacRegistrationQR()
        XCTAssertNotNil(host.pushPairingQR)
        host.cancelKeyRegistration()
    }
}

@MainActor
final class TestPushRoutes: PushRouteStorage {
    private var routes: [String: [APNSRoute.Direction: APNSRoute]] = [:]
    var readError: APNSGatewayError?
    func route(for fingerprint: String, direction: APNSRoute.Direction) throws -> APNSRoute? {
        if let readError { throw readError }
        return routes[fingerprint]?[direction]
    }
    private(set) var saves = 0
    func save(_ route: APNSRoute) throws {
        routes[route.peerFingerprint, default: [:]][try route.direction] = route
        saves += 1
    }
    func remove(for fingerprint: String, direction: APNSRoute.Direction) throws { routes[fingerprint]?[direction] = nil }
    func remove(for fingerprint: String) throws { routes.removeValue(forKey: fingerprint) }
}

extension CloudExchangeTests {
    func testCloudPeersWithIncompatibleVersionsShowWhichDeviceToUpdate() async throws {
        let store = TestCloudMailbox(sharesAppleAccount: true)
        let (phoneKey, phonePrefs) = try device(protocolVersions: [2])
        let (macKey, macPrefs) = try device(protocolVersions: [1])
        try phoneKey.pair(with: macKey.pairingCode)
        try macKey.pair(with: phoneKey.pairingCode)
        let phone = SessionModel(role: .phone, identityProvider: { phoneKey }, cloudStore: store,
                                 cloudPollInterval: .milliseconds(25), cloudPreferences: phonePrefs)
        let mac = SessionModel(role: .mac, identityProvider: { macKey }, cloudStore: store,
                               cloudPollInterval: .milliseconds(25), cloudPreferences: macPrefs)
        try await withLoopbackDevices([phone, mac]) {
            mac.enableAutomaticCloudListening()
            defer { mac.stopCloudListening() }
            phone.connectUsingCloud()
            try await waitUntil { phone.phase == .ended && mac.phase == .ended }
            XCTAssertEqual(phone.error, JIKAProtocolVersion.Failure.updatePeer.localizedDescription)
            XCTAssertEqual(mac.incomingProtocolIssue?.message, JIKAProtocolVersion.Failure.updateLocal.localizedDescription)
            XCTAssertEqual(store.answers.count, 1)
            await phone.reset()
            await mac.reset()
        }
    }

    func testIncompatiblePushGetsSignedReplyAndStopsWaiting() async throws {
        let (phoneKey, phonePrefs) = try device(protocolVersions: [1])
        let (macKey, macPrefs) = try device(protocolVersions: [2])
        let phoneRoutes = TestPushRoutes(), macRoutes = TestPushRoutes()
        try registerBilateral(phoneKey, with: macKey, clientRoutes: phoneRoutes, hostRoutes: macRoutes)
        weak var initiator: SessionModel?
        var replies = 0
        let mac = SessionModel(role: .mac, identityProvider: { macKey }, cloudPreferences: macPrefs,
                               pushRouteStore: macRoutes, sendAnswer: { signal, session, _, _, _ in
            replies += 1
            _ = await initiator?.receivePushAnswer(signal, session: session)
        })
        let phone = SessionModel(role: .phone, identityProvider: { phoneKey }, cloudPreferences: phonePrefs,
                                 pushRouteStore: phoneRoutes, sendPush: { signal, _, _, _ in
            _ = await mac.receivePushSignal(signal)
        })
        initiator = phone
        mac.updatePushDeviceToken(Data(repeating: 2, count: 32))
        phone.updatePushDeviceToken(Data(repeating: 1, count: 32))
        try await withLoopbackDevices([phone, mac]) {
            await phone.connectUsingPush(to: macKey.fingerprint)
            XCTAssertEqual(replies, 1)
            XCTAssertEqual(phone.phase, .ended)
            XCTAssertFalse(phone.pushBusy)
            XCTAssertEqual(phone.error, JIKAProtocolVersion.Failure.updateLocal.localizedDescription)
            XCTAssertEqual(mac.incomingProtocolIssue?.message, JIKAProtocolVersion.Failure.updatePeer.localizedDescription)
            await phone.reset()
            await mac.reset()
        }
    }

    private func registerBilateral(_ client: PairingIdentity, with host: PairingIdentity,
                                   clientRoutes: TestPushRoutes, hostRoutes: TestPushRoutes,
                                   clientToken: Data = Data(repeating: 1, count: 32)) throws {
        let local = (token: APNSGateway.hexToken(clientToken), environment: "sandbox")
        let token = String(repeating: "02", count: 32)
        try allowTestGateways("https://jika.example")
        let invite = try KeyExchangeBridge.makeInvite(identity: host, token: token, environment: "sandbox",
                                                      gatewayURL: "https://jika.example", mode: .registration)
        let id = UUID()
        let hello = try APNSGateway.enrollmentHello(identity: client, invite: invite, attempt: id, local: local)
        let response = try APNSGateway.enrollmentReply(to: hello, identity: host, invite: invite, attempt: id,
                                                       macToken: token, environment: "sandbox", bilateral: true)
        try clientRoutes.save(APNSGateway.registeredRoute(from: response.message, identity: client,
                                                          invite: invite, attempt: id, local: local))
        try hostRoutes.save(response.route)
        try client.pair(with: host.pairingCode)
        try host.pair(with: client.pairingCode)
    }

    func testEmptyCacheAtTapWaitsForLANEligibilityBeforeStartingCloud() async throws {
        let cloud = TestCloudMailbox()
        let (phone, host) = try devices(using: cloud)
        ConnectionRoute.lan.setEnabled(true, in: phone.cloudPreferences)
        phone.personalDevices = [PersonalDevice(id: host.ownFingerprint, name: "Host", kind: .mac)]
        var eligible = false
        var tried = [LocalDirectRoute]()
        let home = OutgoingConnections(setup: phone, localDiscovery: .init(
            availableRoutes: { eligible ? [.sameNetwork] : [] },
            connect: { _, route in tried.append(route); return true },
            shouldRecheckLAN: { true }, refreshLAN: { await Task.yield(); eligible = true }))
        let link = try XCTUnwrap(home.connect(to: host.ownFingerprint))
        try await waitUntil { !tried.isEmpty }
        XCTAssertEqual(tried, [.sameNetwork])
        XCTAssertTrue(cloud.offers.isEmpty)
        XCTAssertFalse(link.model.cloudBusy)
        await home.disconnect(link.id)
    }

    func testHotspotFailureUsesICloudUnlessDisabled() async throws {
        for useCloud in [true, false] {
            let (phoneKey, preferences) = try device()
            ConnectionRoute.lan.setEnabled(true, in: preferences)
            ConnectionRoute.icloud.setEnabled(useCloud, in: preferences)
            let (host, _) = try device()
            let routes = TestPushRoutes()
            try registerBilateral(phoneKey, with: host, clientRoutes: routes, hostRoutes: TestPushRoutes())
            let cloud = TestCloudMailbox()
            var pushes = 0
            let phone = SessionModel(role: .phone, identityProvider: { phoneKey }, cloudStore: cloud,
                                     cloudPreferences: preferences, pushRouteStore: routes,
                                     sendPush: { _, _, _, _ in pushes += 1 })
            phone.updatePushDeviceToken(Data(repeating: 1, count: 32))
            phone.personalDevices = [PersonalDevice(id: host.fingerprint, name: "Host", kind: .mac)]
            var attempts = [LocalDirectRoute]()
            let home = OutgoingConnections(setup: phone, localDiscovery: .init(availableRoutes: { [.hotspot, .sameNetwork] }, connect: { link, route in
                attempts.append(route)
                if !useCloud {
                    link.model.reportLocalSignalingFailure(URLError(.networkConnectionLost))
                    return false
                }
                throw URLError(.cannotFindHost)
            }))
            try await withLoopbackDevices([phone]) {
                let link = try XCTUnwrap(home.connect(to: host.fingerprint))
                try XCTUnwrap(phone.transport.webView.superview).addSubview(link.model.transport.webView)
                XCTAssertTrue(home.connect(to: host.fingerprint)?.model === link.model)
                try await waitUntil { !cloud.offers.isEmpty || pushes > 0 }
                XCTAssertEqual(attempts, [.hotspot, .sameNetwork])
                XCTAssertEqual(link.model.connectionProgress?.fallbackFrom, .sameNetwork)
                XCTAssertEqual(cloud.offers.count, useCloud ? 1 : 0)
                XCTAssertEqual(pushes, useCloud ? 0 : 1)
                await home.disconnect(host.fingerprint)
            }
        }
    }

    func testCancelledHotspotProbeCannotStartCloudOnReplacementLink() async throws {
        let cloud = TestCloudMailbox()
        let (phone, host) = try devices(using: cloud)
        phone.personalDevices = [PersonalDevice(id: host.ownFingerprint, name: "Host", kind: .mac)]
        var probes: [CheckedContinuation<Bool, Never>] = []
        var returned = 0
        let home = OutgoingConnections(setup: phone, localDiscovery: .init(availableRoutes: { [.hotspot] }, connect: { _, _ in
            let result = await withCheckedContinuation { probes.append($0) }
            returned += 1
            return result
        }))
        let old = try XCTUnwrap(home.connect(to: host.ownFingerprint))
        try await waitUntil { probes.count == 1 }
        await home.disconnect(host.ownFingerprint)
        let new = try XCTUnwrap(home.connect(to: host.ownFingerprint))
        XCTAssertFalse(old.model === new.model)
        try await waitUntil { probes.count == 2 }
        probes[0].resume(returning: false)
        try await waitUntil { returned == 1 }
        XCTAssertEqual(home.startingLocalRoute(new.id), .hotspot)
        XCTAssertFalse(new.model.cloudBusy)
        XCTAssertFalse(old.model.cloudBusy)
        XCTAssertTrue(cloud.offers.isEmpty)
        await home.disconnect(host.ownFingerprint)
        probes[1].resume(returning: false)
        try await waitUntil { returned == 2 }
        XCTAssertFalse(new.model.cloudBusy)
        XCTAssertTrue(home.links.isEmpty)
    }

    func testMacCanScanRegisterAndConnectInBothDirectionsWithSeparatePushGrants() async throws {
        weak var destination: SessionModel?
        var listenerChannel: RegistrationTestSocket?
        var notification: Task<Void, Never>?
        var registrationTimeout: Task<Void, Never>?
        weak var viewer: SessionModel?
        let openRegistration: SessionModel.OpenRegistration = { invite, notice, _ in
            if notice != nil { return try XCTUnwrap(listenerChannel) }
            let host = try XCTUnwrap(destination)
            let attempt = UUID()
            let (toHost, fromClient) = AsyncStream<String>.makeStream()
            let (toClient, fromHost) = AsyncStream<String>.makeStream()
            let server = RegistrationTestSocket(attempt, inbound: toHost, outbound: fromHost)
            let client = RegistrationTestSocket(attempt, inbound: toClient, outbound: fromClient)
            listenerChannel = server
            let request = try KeyExchangeBridge.request(invite: invite, attempt: attempt, op: "channel-offer", identity: nil, frame: "YWJj")
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
            let notice = try XCTUnwrap(KeyExchangeNotice(userInfo: ["x": XCTUnwrap(body["proof"]), "frame": "YWJj"]))
            notification = Task { await host.receiveRegistrationNotice(notice) }
            registrationTimeout = Task {
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                client.close()
                server.close()
            }
            return client
        }

        func model(_ identity: PairingIdentity, _ preferences: UserDefaults, routes: APNSRouteStore,
                   role: SessionModel.Role = .mac) -> SessionModel {
            SessionModel(role: role, identityProvider: { identity }, cloudStore: TestCloudMailbox(),
                         cloudPreferences: preferences, pushRouteStore: routes, sendPush: { signal, expiry, route, identity in
                _ = try APNSGateway.pushRequest(signal, expires: expiry, route: route, identity: identity)
                let host = try XCTUnwrap(destination)
                let accepted = await host.receivePushSignal(signal)
                XCTAssertTrue(accepted, host.error ?? "")
            }, sendAnswer: { answer, id, expiry, route, identity in
                _ = try APNSGateway.bilateralReplyRequest(answer, session: id, expires: expiry, route: route, identity: identity)
                let accepted = await viewer?.receivePushAnswer(answer, session: id)
                XCTAssertEqual(accepted, true)
            }, openRegistration: openRegistration, sendRegistrationPush: { request in
                let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
                if let frame = wire["frame"] as? String {
                    let notice = try XCTUnwrap(KeyExchangeNotice(userInfo: ["x": XCTUnwrap(wire["proof"]), "frame": frame]))
                    await destination?.receiveRegistrationNotice(notice)
                } else {
                    let signed = try XCTUnwrap(wire["request"] as? [String: String])
                    let data = try APNSGateway.decodeBase64URL(XCTUnwrap(signed["body"]))
                    let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                    let handled = await viewer?.receiveBilateralRegistration(["kind": try XCTUnwrap(fields["kind"]),
                        "session": try XCTUnwrap(fields["session"]), "s": try XCTUnwrap(fields["signal"])])
                    XCTAssertEqual(handled, true)
                }
            })
        }

        let (firstID, firstDefaults) = try device()
        let (secondID, secondDefaults) = try device()
        let firstRoutes = APNSRouteStore(service: "JIKA.tests." + UUID().uuidString)
        let secondRoutes = APNSRouteStore(service: "JIKA.tests." + UUID().uuidString)
        defer {
            try? firstRoutes.remove(for: secondID.fingerprint)
            try? secondRoutes.remove(for: firstID.fingerprint)
            registrationTimeout?.cancel()
        }
        let first = model(firstID, firstDefaults, routes: firstRoutes)
        let second = model(secondID, secondDefaults, routes: secondRoutes)

        func register(_ client: SessionModel, with host: SessionModel) async throws {
            destination = host
            viewer = client
            host.issueMacRegistrationQR()
            let joined = await client.joinMacRegistrationQR(try XCTUnwrap(host.pushPairingQR))
            await notification?.value
            registrationTimeout?.cancel()
            XCTAssertTrue(joined, client.registrationError ?? "")
            XCTAssertTrue(host.registrationComplete, host.registrationError ?? "")
        }
        func connect(_ client: SessionModel, to host: SessionModel) async throws {
            destination = host
            viewer = client
            await client.connectUsingPush(to: host.ownFingerprint)
            try await waitUntil({ client.phase == .connected && host.phase == .connected }, timeout: .seconds(25))
            await client.reset()
            await host.reset()
        }

        first.updatePushDeviceToken(Data(repeating: 1, count: 32))
        second.updatePushDeviceToken(Data(repeating: 2, count: 32))
        destination = second
        // Either side can back out after one approval. The remaining screen must dismiss
        // even if its user hasn't pressed a button, with no keys or routes installed.
        #if os(macOS)
        var presentedPairings: [UUID] = []
        func pairingService(_ setup: SessionModel) -> MacMCPService {
            let prefs = setup.cloudPreferences
            let settings = MCPSettings(defaults: prefs)
            settings.update { $0.enabled = true; $0.common = [.pairingCode, .joinPairing] }
            let local = MCPCommonOperations(setup: setup, workspace: TerminalWorkspace(model: setup),
                                            reception: MacGuestReception(preferences: prefs), guests: OutgoingGuests(preferences: prefs)) {
                if case .pairing(let id) = $0 { presentedPairings.append(id) }
            }
            return MacMCPService(connections: OutgoingConnections(setup: setup, localDiscovery: nil),
                                 settings: settings, local: local) { _ in true }
        }
        let issuer = pairingService(second), joiner = pairingService(first)
        #endif
        enum Confirmation { case approvedClientCancels, unconfirmedClientCancels, bothApprove }
        for outcome in [Confirmation.approvedClientCancels, .unconfirmedClientCancels, .bothApprove] {
            #if os(macOS)
            _ = try await issuer.call(.pairingCode, [:], session: MCPAuthorization())
            XCTAssertEqual(presentedPairings.last, second.registrationGeneration)
            #else
            second.issueMacRegistrationCode()
            #endif
            let code = try XCTUnwrap(second.registrationCode)
            XCTAssertTrue(code.hasPrefix("JIKAC1."))
            let joinedAsQR = await first.joinMacRegistrationQR(code)
            XCTAssertFalse(joinedAsQR)
            #if os(macOS)
            let task = Task { (try? await joiner.call(.joinPairing, ["code":code], session: MCPAuthorization())) != nil }
            #else
            let task = Task { await first.joinMacRegistrationCode(code) }
            #endif
            try await waitUntil { first.registrationFingerprintCheck != nil && second.registrationFingerprintCheck != nil }
            let clientCheck = try XCTUnwrap(first.registrationFingerprintCheck)
            let hostCheck = try XCTUnwrap(second.registrationFingerprintCheck)
            XCTAssertEqual(clientCheck.comparisonCode, hostCheck.comparisonCode)
            XCTAssertEqual(clientCheck.comparisonCode.split(separator: " ").map(\.count), [4, 4, 4, 4, 4, 4])
            XCTAssertEqual(clientCheck.ownerFingerprint, second.ownFingerprint)
            XCTAssertEqual(hostCheck.requesterFingerprint, first.ownFingerprint)
            let firstToApprove = outcome == .unconfirmedClientCancels ? second : first
            firstToApprove.confirmRegistrationFingerprint(try XCTUnwrap(firstToApprove.registrationFingerprintCheck).id)
            XCTAssertTrue(try XCTUnwrap(firstToApprove.registrationFingerprintCheck).approved)
            XCTAssertTrue(first.registeredPeerFingerprints.isEmpty)
            XCTAssertTrue(second.registeredPeerFingerprints.isEmpty)
            XCTAssertNil(try firstRoutes.route(for: second.ownFingerprint, direction: .outgoing))
            XCTAssertNil(try secondRoutes.route(for: first.ownFingerprint, direction: .incoming))
            if outcome == .bothApprove {
                second.confirmRegistrationFingerprint(hostCheck.id)
            } else {
                first.cancelKeyRegistration()
                try await waitUntil({ !second.registrationBusy && second.registrationFingerprintCheck == nil }, timeout: .seconds(2))
            }
            let joined = await task.value
            await notification?.value
            registrationTimeout?.cancel()
            XCTAssertEqual(joined, outcome == .bothApprove)
            XCTAssertNil(first.registrationFingerprintCheck)
            XCTAssertNil(second.registrationFingerprintCheck)
            XCTAssertEqual(first.canConnectUsingPush(to: second.ownFingerprint), outcome == .bothApprove)
            XCTAssertEqual(second.registeredPeerFingerprints.isEmpty, outcome != .bothApprove)
        }
        await first.unregisterDevice(second.ownFingerprint)
        await second.unregisterDevice(first.ownFingerprint)

        let (phoneID, phoneDefaults) = try device()
        let phoneRoutes = APNSRouteStore(service: "JIKA.tests." + UUID().uuidString)
        defer {
            try? phoneRoutes.remove(for: second.ownFingerprint)
            try? secondRoutes.remove(for: phoneID.fingerprint)
        }
        let phone = model(phoneID, phoneDefaults, routes: phoneRoutes, role: .phone)
        phone.updatePushDeviceToken(Data(repeating: 3, count: 32))
        second.issueMacRegistrationCode()
        let phoneCode = try XCTUnwrap(second.registrationCode)
        let phoneEnrollment = Task { await phone.joinMacRegistrationCode(phoneCode) }
        try await waitUntil { phone.registrationFingerprintCheck != nil && second.registrationFingerprintCheck != nil }
        let phoneCheck = try XCTUnwrap(phone.registrationFingerprintCheck)
        let macCheck = try XCTUnwrap(second.registrationFingerprintCheck)
        XCTAssertEqual(phoneCheck.comparisonCode, macCheck.comparisonCode)
        XCTAssertEqual(macCheck.requesterFingerprint, phone.ownFingerprint)
        phone.confirmRegistrationFingerprint(phoneCheck.id)
        second.confirmRegistrationFingerprint(macCheck.id)
        let enrolledPhone = await phoneEnrollment.value
        await notification?.value
        registrationTimeout?.cancel()
        XCTAssertTrue(enrolledPhone, phone.registrationError ?? "")
        XCTAssertTrue(phone.canConnectUsingPush(to: second.ownFingerprint))
        try await withLoopbackDevices([phone, second]) { try await connect(phone, to: second) }
        await second.unregisterDevice(phone.ownFingerprint)
        second.issueMacRegistrationQR()
        let selfScan = await second.joinMacRegistrationQR(try XCTUnwrap(second.pushPairingQR))
        XCTAssertFalse(selfScan)
        XCTAssertTrue(second.registeredPeerFingerprints.isEmpty)
        try await register(first, with: second)
        XCTAssertTrue(first.pushDeviceTokenAvailable)
        XCTAssertTrue(first.canConnectUsingPush(to: second.ownFingerprint))
        XCTAssertFalse(second.canConnectUsingPush(to: first.ownFingerprint))
        #if os(macOS)
        XCTAssertTrue(first.deviceListPeople.isEmpty)
        XCTAssertEqual(second.deviceListPeople.flatMap(\.devices).map(\.id), [first.ownFingerprint])
        #endif
        try await withLoopbackDevices([first, second]) {
            try await connect(first, to: second)
            first.updatePushDeviceToken(Data(repeating: 1, count: 32))
            try await register(second, with: first)
            XCTAssertTrue(first.canConnectUsingPush(to: second.ownFingerprint))
            XCTAssertTrue(second.canConnectUsingPush(to: first.ownFingerprint))
            try await connect(second, to: first)
            try await connect(first, to: second)
        }
        await first.unregisterDevice(second.ownFingerprint)
        XCTAssertNil(try firstRoutes.route(for: second.ownFingerprint, direction: .outgoing))
        XCTAssertNil(try firstRoutes.route(for: second.ownFingerprint, direction: .incoming))
        XCTAssertFalse(first.canConnectUsingPush(to: second.ownFingerprint))
    }

    func testLegacyRouteKeepsPairingAndExplainsHowToRestorePush() async throws {
        let (client, prefs) = try device()
        let (host, _) = try device()
        let routes = TestPushRoutes()
        let token = String(repeating: "01", count: 32)
        try allowTestGateways("https://jika.example")
        let qr = try APNSGateway.phoneQR(identity: client, token: token, environment: "sandbox")
        let reply = try APNSGateway.acceptPhoneQR(qr, identity: host, token: String(repeating: "02", count: 32),
                                                  environment: "sandbox", gatewayURL: "https://jika.example")
        let oldRoute = try APNSGateway.acceptMacQR(XCTUnwrap(reply.replyQR), identity: client,
                                                   token: token, environment: "sandbox").route
        try routes.save(oldRoute)
        try client.pair(with: host.pairingCode)
        let phone = SessionModel(role: .phone, identityProvider: { client }, cloudStore: TestCloudMailbox(),
                                 cloudPreferences: prefs, pushRouteStore: routes, sendPush: { _, _, _, _ in
            XCTFail("The legacy peer cannot return an Answer via push")
        })
        phone.updatePushDeviceToken(Data(repeating: 1, count: 32))
        phone.personalDevices = [PersonalDevice(id: host.fingerprint, name: "Host", kind: .mac)]
        XCTAssertEqual(phone.preferredOutgoingSignaling(for: host.fingerprint), .cloud)
        phone.personalDevices = []
        // A stale notification route cannot preempt a LAN check or replace its failure message.
        ConnectionRoute.lan.setEnabled(true, in: prefs)
        var refreshed = false
        let home = OutgoingConnections(setup: phone, localDiscovery: .init(availableRoutes: { [] }, connect: { _, _ in
            XCTFail("No network was allowed")
            return false
        }, refreshLAN: { refreshed = true }))
        let link = try XCTUnwrap(home.connect(to: host.fingerprint))
        try await waitUntil { !home.isStartingConnection(to: host.fingerprint) }
        XCTAssertTrue(refreshed)
        XCTAssertEqual(link.model.error, L("connection.lan.needs.network"))
        XCTAssertTrue(phone.pushProgress.attempts.isEmpty)
        await home.disconnect(host.fingerprint)
        ConnectionRoute.lan.setEnabled(false, in: prefs)
        await phone.connectUsingPush(to: host.fingerprint)
        XCTAssertEqual(phone.error, APNSGatewayError.requiresReregistration.localizedDescription)
        XCTAssertEqual(phone.registeredPeerFingerprints, [host.fingerprint])
        XCTAssertEqual(phone.pushProgress.attempts.first?.stage, .failed(.route))
    }

    func testIncomingPushReportsInterruptedAndUnconfirmedAnswers() async throws {
        let (phoneKey, phonePrefs) = try device()
        let (macKey, macPrefs) = try device()
        let cloud = TestCloudMailbox()
        let phone = SessionModel(role: .phone, identityProvider: { phoneKey }, cloudStore: cloud, cloudPreferences: phonePrefs)
        let hostRoutes = TestPushRoutes()
        try registerBilateral(phoneKey, with: macKey, clientRoutes: TestPushRoutes(), hostRoutes: hostRoutes)
        var reply: CheckedContinuation<Void, Error>?
        let mac = SessionModel(role: .mac, identityProvider: { macKey }, cloudStore: cloud, cloudPreferences: macPrefs,
                               pushRouteStore: hostRoutes, sendAnswer: { _, _, _, _, _ in
            try await withCheckedThrowingContinuation { reply = $0 }
        })
        defer { reply?.resume(throwing: CancellationError()) }
        try phone.savePairingCode(macKey.pairingCode)
        mac.updatePushDeviceToken(Data(repeating: 2, count: 32))


        try await withLoopbackDevices([phone, mac]) {
            await phone.createOffer()
            let interruptedOffer = phone.outbound
            let interrupted = Task { await mac.receivePushSignal(interruptedOffer) }
            try await waitUntil { reply != nil }
            XCTAssertTrue(mac.canRejectIncomingPushOffer(matching: interruptedOffer))
            await mac.rejectIncomingPushOffer(matching: interruptedOffer)
            XCTAssertFalse(mac.canRejectIncomingPushOffer(matching: interruptedOffer))
            guard case .cancelled = mac.incomingPushExchange?.answer else {
                return XCTFail("Declining this notification must end its unconfirmed send")
            }
            await phone.reset()
            await phone.createOffer()
            let stun = mac.stunAddress
            mac.stunAddress = "bad address"
            let prepared = await mac.receivePushSignal(phone.outbound)
            XCTAssertFalse(prepared)
            let failure = try XCTUnwrap(mac.incomingPushExchange)
            guard case .preparationFailed = failure.answer else { return XCTFail("Expected an Answer preparation failure") }
            reply?.resume()
            reply = nil
            let handled = await interrupted.value
            XCTAssertFalse(handled)
            XCTAssertEqual(mac.incomingPushExchange, failure, "A late gateway response belongs to the older Offer")
            XCTAssertEqual(mac.pushProgress.attempts.map(\.stage),
                           [.failed(.prepareAnswer), .cancelled])
            mac.stunAddress = stun

            await phone.reset()
            await phone.createOffer()
            let deliveredOffer = phone.outbound
            let delivered = Task { await mac.receivePushSignal(deliveredOffer) }
            try await waitUntil { reply != nil }
            await mac.rejectIncomingPushOffer(matching: interruptedOffer)
            XCTAssertTrue(mac.canRejectIncomingPushOffer(matching: deliveredOffer),
                          "Declining an older notification must leave a newer connection active")
            guard case let .sending(sentAt) = mac.incomingPushExchange?.answer else { return XCTFail("Expected sending time") }
            phone.inbound = mac.outbound
            await phone.acceptAnswer()
            try await waitUntil({ phone.phase == .connected && mac.phase == .connected }, timeout: .seconds(25))
            let lostResponse = URLError(.timedOut)
            reply?.resume(throwing: lostResponse)
            reply = nil
            let connected = await delivered.value
            XCTAssertTrue(connected)
            XCTAssertEqual(mac.phase, .connected)
            guard case let .failed(attempted, _, message) = mac.incomingPushExchange?.answer else {
                return XCTFail("A connected peer must not imply that the Mac saw the relay acknowledgement")
            }
            XCTAssertEqual(attempted, sentAt)
            XCTAssertEqual(message, lostResponse.localizedDescription)
            XCTAssertEqual(mac.pushProgress.attempts.first?.stage, .failed(.forwardAnswer))
            XCTAssertTrue(mac.canRejectIncomingPushOffer(matching: deliveredOffer))
            await mac.rejectIncomingPushOffer(matching: deliveredOffer)
            XCTAssertEqual(mac.phase, .idle)
            await phone.reset()
        }
    }

    func testDeclinedNotificationCannotStartWhenOfferOrTokenArrivesLater() async throws {
        let (phoneKey, _) = try device()
        let (macKey, macPrefs) = try device()
        try phoneKey.pair(with: macKey.pairingCode)
        let mac = SessionModel(role: .mac, identityProvider: { macKey },
                               cloudStore: TestCloudMailbox(), cloudPreferences: macPrefs, pushRouteStore: TestPushRoutes())
        let pending = try phoneKey.makeOffer(sdp: "test").token
        let received = await mac.receivePushSignal(pending)
        XCTAssertFalse(received)
        XCTAssertEqual(mac.pushProgress.attempts.first?.stage, .waitingForToken)
        await mac.rejectIncomingPushOffer(matching: pending)
        XCTAssertEqual(mac.pushProgress.attempts.first?.stage, .cancelled)
        mac.updatePushDeviceToken(Data(repeating: 2, count: 32))
        let repeated = await mac.receivePushSignal(pending)
        XCTAssertFalse(repeated)
        XCTAssertEqual(mac.pushProgress.attempts.first?.stage, .cancelled)
        let next = try phoneKey.makeOffer(sdp: "next").token
        await mac.rejectIncomingPushOffer(matching: next)
        let relaunched = SessionModel(role: .mac, identityProvider: { macKey }, cloudStore: TestCloudMailbox(),
                                      cloudPreferences: macPrefs, pushRouteStore: TestPushRoutes())
        let declined = await relaunched.receivePushSignal(next)
        XCTAssertFalse(declined)
        XCTAssertEqual(relaunched.pushProgress.attempts.first?.stage, .cancelled)
        XCTAssertNil(relaunched.incomingPushExchange)
    }

    func testRecoveryResendsTheSamePushOfferWhileTheMacIsBusy() async throws {
        let (phoneKey, phonePrefs) = try device()
        let (macKey, macPrefs) = try device()
        let cloud = TestCloudMailbox()
        let routes = TestPushRoutes()
        var offers: [String] = []
        let hostRoutes = TestPushRoutes()
        try registerBilateral(phoneKey, with: macKey, clientRoutes: routes, hostRoutes: hostRoutes)
        var answers = 0
        weak var host: SessionModel?
        var releaseOldPeer: (() async throws -> Void)?
        var dropOffers = false
        let phone = SessionModel(role: .phone, identityProvider: { phoneKey }, cloudStore: cloud,
                                 cloudPreferences: phonePrefs, pushRouteStore: routes, sendPush: { signal, _, _, _ in
            offers.append(signal)
            guard !dropOffers, let host else { return }
            if offers.count == 2 { try await releaseOldPeer?() }
            let handled = await host.receivePushSignal(signal)
            if offers.count == 1 {
                XCTAssertFalse(handled)
                XCTAssertEqual(host.phase, .connected, "The first recovery Offer must not evict the existing connection")
                try self.assertPushTimeline(host, [.offerReceived, .failed(.activeSession)])
            } else {
                XCTAssertTrue(handled)
            }
        })
        let mac = SessionModel(role: .mac, identityProvider: { macKey }, cloudStore: cloud,
                               cloudPreferences: macPrefs, pushRouteStore: hostRoutes, sendAnswer: { answer, id, _, _, _ in
            answers += 1
            // APNs hands the Answer to the phone on its own task. Accepting it cancels the Offer
            // retries, so running it inside the retry's send would cancel the Answer as well.
            let handled = await Task { await phone.receivePushAnswer(answer, session: id) }.value
            XCTAssertTrue(handled)
        })
        host = mac
        phone.updatePushDeviceToken(Data(repeating: 1, count: 32))
        mac.updatePushDeviceToken(Data(repeating: 2, count: 32))
        let oldPhone = try XCTUnwrap(phone.makeOutgoingSession(for: mac.ownFingerprint))
        releaseOldPeer = {
            await oldPhone.reset()
            try await self.waitUntil { mac.phase == .ended }
        }
        defer { releaseOldPeer = nil }
        let retries: [Duration] = [.milliseconds(80), .milliseconds(80)]
        try await withLoopbackDevices([oldPhone, phone, mac]) {
            await oldPhone.createOffer()
            mac.inbound = oldPhone.outbound
            await mac.createAnswer()
            oldPhone.inbound = mac.outbound
            await oldPhone.acceptAnswer()
            try await waitUntil { oldPhone.phase == .connected && mac.phase == .connected }

            await phone.connectUsingPush(to: mac.ownFingerprint, retryIntervals: retries)
            try await waitUntil({ phone.phase == .connected && mac.phase == .connected }, timeout: .seconds(25))
            try await Task.sleep(for: .milliseconds(180))
            XCTAssertEqual(offers.count, 2)
            XCTAssertEqual(Set(offers).count, 1)
            XCTAssertEqual(answers, 1)

            await phone.reset()
            await mac.reset()
            dropOffers = true
            await phone.connectUsingPush(to: mac.ownFingerprint, retryIntervals: retries)
            XCTAssertEqual(phone.phase, .awaitingAnswer)
            XCTAssertEqual(phone.pushStatus, L("connection.progress.waiting.for.mac"))
            XCTAssertEqual(phone.connectionProgress?.stage, .waitingForAnswer)
            await phone.reset()
            XCTAssertNil(phone.connectionProgress)
            try await Task.sleep(for: .milliseconds(180))
            XCTAssertEqual(offers.count, 3, "An explicitly cancelled recovery must not resend the Offer")
            XCTAssertEqual(answers, 1)
        }
    }

    func testBilateralAnswerPushReachesOnlyItsWaitingLinkAndConnectsWithoutASocket() async throws {
        try await exerciseBilateralPush(afterUnreachableServer: false)
    }

    #if DEBUG
    func testNoServerReceiptConnectsByBilateralPushWithoutWritingToICloud() async throws {
        try await exerciseBilateralPush(afterUnreachableServer: true)
    }
    #endif

    private func exerciseBilateralPush(afterUnreachableServer: Bool) async throws {
        let (phoneKey, phonePrefs) = try device()
        // Neither the former preference nor the older diagnostic override changes automatic selection.
        phonePrefs.set(true, forKey: "connection.preferPush")
        phonePrefs.set(true, forKey: "JIKAPreferAPNs")
        let (macKey, macPrefs) = try device()
        let phoneRoutes = TestPushRoutes()
        let macRoutes = TestPushRoutes()
        let phoneToken = Data(repeating: 1, count: 32)
        let macToken = Data(repeating: 2, count: 32)
        let local = (token: APNSGateway.hexToken(phoneToken), environment: "sandbox")
        try allowTestGateways("https://jika.example")
        let invite = try KeyExchangeBridge.makeInvite(identity: macKey, token: APNSGateway.hexToken(macToken),
                                                       environment: "sandbox", gatewayURL: "https://jika.example",
                                                       mode: .registration)
        let enrollmentID = UUID()
        let hello = try APNSGateway.enrollmentHello(identity: phoneKey, invite: invite, attempt: enrollmentID, local: local)
        let reply = try APNSGateway.enrollmentReply(to: hello, identity: macKey, invite: invite, attempt: enrollmentID,
                                                    macToken: APNSGateway.hexToken(macToken), environment: "sandbox", bilateral: true)
        try macRoutes.save(reply.route)
        try phoneRoutes.save(APNSGateway.registeredRoute(from: reply.message, identity: phoneKey, invite: invite,
                                                         attempt: enrollmentID, local: local))
        try phoneKey.pair(with: macKey.pairingCode)
        try macKey.pair(with: phoneKey.pairingCode)
        let cloud = TestCloudMailbox()
        cloud.check = { XCTFail("Two-way APNs must work without CloudKit") }
        weak var home: OutgoingConnections?
        let mac = SessionModel(role: .mac, identityProvider: { macKey }, cloudStore: cloud, cloudPreferences: macPrefs,
                               pushRouteStore: macRoutes, sendAnswer: { signal, session, _, route, _ in
            XCTAssertTrue(route.usesBilateralPush)
            let receiver = try XCTUnwrap(home)
            func deliver(_ value: String, to id: UUID) async -> Bool {
                await receiver.receivePushNotification(["kind": "answer", "session": id.uuidString.lowercased(), "s": value])
            }
            let link = try XCTUnwrap(receiver.link(for: macKey.fingerprint))
            XCTAssertEqual(link.model.connectionProgress?.stage, .sendingOffer)
            let otherSession = UUID()
            XCTAssertTrue(link.model.matchesOutgoingPush(session: session))
            XCTAssertFalse(link.model.matchesOutgoingPush(session: otherSession))
            let wrongLink = await deliver(signal, to: otherSession)
            XCTAssertFalse(wrongLink)
            let unauthenticated = await deliver("not a signed answer", to: session)
            XCTAssertFalse(unauthenticated)
            XCTAssertEqual(link.model.connectionProgress?.stage, .sendingOffer)
            let received = await deliver(signal, to: session)
            XCTAssertTrue(received)
            let duplicate = await deliver(signal, to: session)
            XCTAssertFalse(duplicate)
            XCTAssertTrue(link.model.matchesOutgoingPush(session: session), "Opening a delivered notification can follow automatic handling")
        })
        let phone = SessionModel(role: .phone, identityProvider: { phoneKey }, cloudStore: cloud, cloudPreferences: phonePrefs,
                                 pushRouteStore: phoneRoutes, sendPush: { signal, _, route, _ in
            XCTAssertTrue(route.usesBilateralPush)
            let handled = await mac.receivePushSignal(signal)
            XCTAssertTrue(handled, mac.pushStatus ?? "")
        })
        mac.updatePushDeviceToken(macToken)
        let connections = OutgoingConnections(setup: phone, localDiscovery: nil)
        home = connections
        phone.personalDevices = [PersonalDevice(id: macKey.fingerprint, name: "Mac", kind: .mac)]
        XCTAssertEqual(phone.preferredOutgoingSignaling(for: macKey.fingerprint), .cloud)
        phone.updatePushDeviceToken(phoneToken)
        XCTAssertEqual(phone.preferredOutgoingSignaling(for: macKey.fingerprint), .cloud)
        XCTAssertEqual(connections.targets.first?.canConnectUsingCloud, true)
        let savedRoute = try XCTUnwrap(phoneRoutes.route(for: macKey.fingerprint, direction: .outgoing))
        try phoneRoutes.remove(for: macKey.fingerprint, direction: .outgoing)
        XCTAssertEqual(phone.preferredOutgoingSignaling(for: macKey.fingerprint), .cloud)
        phone.personalDevices = []
        XCTAssertNil(phone.preferredOutgoingSignaling(for: macKey.fingerprint))
        try phoneRoutes.save(savedRoute)
        XCTAssertEqual(phone.preferredOutgoingSignaling(for: macKey.fingerprint), .push)
        phone.personalDevices = [PersonalDevice(id: macKey.fingerprint, name: "Mac", kind: .mac)]
        XCTAssertEqual(phone.preferredOutgoingSignaling(for: macKey.fingerprint), .cloud)
        if afterUnreachableServer {
            ConnectionRoute.icloud.setEnabled(false, in: phonePrefs)
            XCTAssertEqual(phone.preferredAppleRoute(for: macKey.fingerprint), .push)
            ConnectionRoute.signaling.setEnabled(true, in: phonePrefs)
            let url = try SignalingServer.endpoint("ws://127.0.0.1:1")
            try phone.saveCustomExchangeServer(url)
            let card = try SignalingCard(identity: macKey, endpoint: url, key: .init())
            try phone.saveSignalDestination(code: card.encode(by: macKey))
            XCTAssertEqual(phone.preferredOutgoingSignaling(for: macKey.fingerprint), .signaling)
        }
        try await withLoopbackDevices([phone, mac]) {
            let link = try XCTUnwrap(afterUnreachableServer
                ? connections.connect(to: macKey.fingerprint)
                : connections.connectUsingPush(to: macKey.fingerprint))
            let container = try XCTUnwrap(phone.transport.webView.superview)
            container.addSubview(link.model.transport.webView)
            try await waitUntil({ link.model.phase == .connected && mac.phase == .connected }, timeout: .seconds(25))
            try await waitUntil { mac.pushProgress.attempts.first?.stage == .pushAnswerAccepted }
            XCTAssertEqual(link.model.connectionProgress?.method, .push)
            XCTAssertEqual(link.model.connectionProgress?.stage, .connected)
            XCTAssertNil(mac.connectionProgress)
            try assertPushTimeline(phone, [.preparingOffer, .sendingPushOffer, .pushAnswerReceived, .answerVerified])
            try assertPushTimeline(mac, [.offerReceived, .offerVerified, .sendingAnswer, .pushAnswerAccepted])
            XCTAssertEqual(link.model.connectionProgress?.afterMissingServerReceipt, afterUnreachableServer)
            XCTAssertTrue(cloud.offers.isEmpty && cloud.answers.isEmpty && cloud.fetchedPairs.isEmpty)
            if afterUnreachableServer {
                await connections.disconnect(macKey.fingerprint)
                await mac.reset()
                return
            }
            XCTAssertEqual(phone.preferredOutgoingSignaling(for: macKey.fingerprint), .cloud)
            XCTAssertTrue(connections.connect(to: macKey.fingerprint)?.model === link.model)
            XCTAssertTrue(link.model.usesPushSignaling)
            await connections.disconnect(macKey.fingerprint)
            await mac.reset()
            phone.updatePushDeviceToken(Data(repeating: 3, count: 32))
            XCTAssertEqual(phone.preferredOutgoingSignaling(for: macKey.fingerprint), .cloud)
            phone.personalDevices = []
            XCTAssertEqual(phone.preferredOutgoingSignaling(for: macKey.fingerprint), .push)
            let stale = try XCTUnwrap(connections.connect(to: macKey.fingerprint))
            try await waitUntil { stale.model.error != nil }
            XCTAssertEqual(phone.pushProgress.attempts.first?.stage, .failed(.route))
            await connections.disconnect(macKey.fingerprint)
        }
    }

    #if os(macOS)
    func testPushReceptionKeepsFourDistinctClientsConnectedAcrossReconnect() async throws {
        let (macKey, macPreferences) = try device()
        let macRoutes = TestPushRoutes()
        let cloud = TestCloudMailbox()
        cloud.check = { XCTFail("APNs signaling must work without a CloudKit account") }
        var viewers: [String: SessionModel] = [:]
        let mac = SessionModel(role: .mac, identityProvider: { macKey }, cloudStore: cloud,
                               cloudPreferences: macPreferences, pushRouteStore: macRoutes,
                               sendAnswer: { signal, session, expires, route, identity in
            _ = try APNSGateway.bilateralReplyRequest(signal, session: session, expires: expires, route: route, identity: identity)
            let viewer = try XCTUnwrap(viewers[route.peerFingerprint])
            let handled = await viewer.receivePushAnswer(signal, session: session)
            XCTAssertTrue(handled)
        })
        mac.updatePushDeviceToken(Data(repeating: 2, count: 32))
        mac.enableConcurrentRegisteredReception()

        func makeViewer(tokenByte: UInt8) throws -> SessionModel {
            let (key, preferences) = try device()
            let routes = TestPushRoutes()
            let token = Data(repeating: tokenByte, count: 32)
            try registerBilateral(key, with: macKey, clientRoutes: routes, hostRoutes: macRoutes, clientToken: token)
            let viewer = SessionModel(role: .phone, identityProvider: { key }, cloudStore: cloud,
                                      cloudPreferences: preferences, pushRouteStore: routes,
                                      sendPush: { [weak mac] signal, expires, route, identity in
                _ = try APNSGateway.pushRequest(signal, expires: expires, route: route, identity: identity)
                // APNs acceptance is independent from the Mac's decision to open a session.
                _ = await mac?.receivePushSignal(signal)
            })
            viewer.updatePushDeviceToken(token)
            viewers[key.fingerprint] = viewer
            return viewer
        }
        let first = try makeViewer(tokenByte: 1)
        let second = try makeViewer(tokenByte: 3)
        let third = try makeViewer(tokenByte: 4)
        let fourth = try makeViewer(tokenByte: 5)

        try await withLoopbackDevices([mac, first, second, third, fourth]) {
            let container = try XCTUnwrap(mac.transport.webView.superview)
            @MainActor
            func connected(_ viewer: SessionModel) -> Bool {
                viewer.phase == .connected && mac.incomingRegisteredSession(for: viewer.ownFingerprint)?.phase == .connected
            }

            @MainActor
            func connect(_ viewer: SessionModel) async throws {
                let request = Task { await viewer.connectUsingPush(to: mac.ownFingerprint) }
                defer { request.cancel() }
                try await waitUntil({
                    for incoming in mac.incomingRegisteredSessions where incoming.transport.webView.superview == nil {
                        incoming.transport.webView.frame = CGRect(x: 0, y: 0, width: 100, height: 80)
                        container.addSubview(incoming.transport.webView)
                    }
                    return connected(viewer)
                }, timeout: .seconds(25))
                await request.value
            }

            let clients = [first, second, third, fourth]
            for viewer in clients { try await connect(viewer) }
            XCTAssertEqual(mac.incomingRegisteredSessions.count, 4)
            for viewer in clients {
                XCTAssertTrue(connected(viewer))
                XCTAssertNil(viewer.connectionRejectionReason)
            }

            await mac.disconnectRegisteredDevice(first.ownFingerprint)
            try await waitUntil { first.phase == .ended && mac.incomingRegisteredSessions.count == 3 }
            XCTAssertNil(mac.incomingRegisteredSession(for: first.ownFingerprint))
            for survivor in clients.dropFirst() { XCTAssertTrue(connected(survivor)) }

            try await connect(first)
            XCTAssertEqual(mac.incomingRegisteredSessions.count, 4)
            for viewer in clients { XCTAssertTrue(connected(viewer)) }
            for viewer in clients { await viewer.reset() }
            await mac.reset()
        }
    }
    #endif

    func testQRPairedDevicesExchangePushWithoutCloudAndMeasureVerifiedAnswer() async throws {
        let (phoneKey, phonePrefs) = try device()
        let (macKey, macPrefs) = try device()
        let cloud = TestCloudMailbox()
        cloud.check = { XCTFail("APNs signaling must work without a CloudKit account") }
        let phoneRoutes = TestPushRoutes()
        let macRoutes = TestPushRoutes()
        let directory = InMemoryPersonalDirectory()
        var discoveryPending = false
        directory.beforeRegister = {
            discoveryPending = true
            try await Task.sleep(for: .seconds(120))
        }
        weak var recipient: SessionModel?
        weak var initiator: SessionModel?
        weak var activeHome: OutgoingConnections?
        try registerBilateral(phoneKey, with: macKey, clientRoutes: phoneRoutes, hostRoutes: macRoutes)
        var sentOffer: String?
        var sentAnswer: String?
        var macTokenAtDelivery: Data?
        var notificationDate = Date.now.addingTimeInterval(-1)
        let timingKey = "apns.socketTimings.v1." + macKey.fingerprint
        let neighboringKey = "apns.socketTimings.v1.preference"
        phonePrefs.set(["roundTrip": 1, "total": 2], forKey: timingKey)
        phonePrefs.set("unrelated", forKey: neighboringKey)
        let phone = SessionModel(role: .phone, identityProvider: { phoneKey }, cloudStore: cloud,
                                 cloudPreferences: phonePrefs, pushRouteStore: phoneRoutes, sendPush: { signal, _, route, _ in
            XCTAssertEqual(route.peerFingerprint, macKey.fingerprint)
            sentOffer = signal
            let previous = recipient?.incomingPushExchange
            let received = await recipient?.receivePushSignal(signal, receivedAt: notificationDate)
            if let token = macTokenAtDelivery {
                XCTAssertEqual(received, false)
                XCTAssertEqual(recipient?.incomingPushExchange, previous)
                recipient?.updatePushDeviceToken(token)
                macTokenAtDelivery = nil
            } else {
                XCTAssertEqual(received, true, recipient?.pushStatus ?? "")
            }
        })
        XCTAssertNil(phonePrefs.object(forKey: timingKey))
        XCTAssertEqual(phonePrefs.string(forKey: neighboringKey), "unrelated")
        let mac = SessionModel(role: .mac, identityProvider: { macKey }, cloudStore: cloud,
                               cloudPreferences: macPrefs, personalDirectoryFactory: { directory },
                               pushRouteStore: macRoutes, sendAnswer: { signal, id, _, route, _ in
            XCTAssertEqual(route.peerFingerprint, phoneKey.fingerprint)
            let status = try XCTUnwrap(recipient?.incomingPushExchange)
            XCTAssertEqual(status.peerFingerprint, phoneKey.fingerprint)
            XCTAssertEqual(status.receivedAt, notificationDate)
            guard case .sending = status.answer else {
                return XCTFail("The Mac must show that it is sending before calling the gateway.")
            }
            sentAnswer = signal
            let legacyPush = await initiator?.receivePushSignal(signal)
            XCTAssertEqual(legacyPush, false)
            let handled: Bool?
            if let activeHome {
                handled = await activeHome.receivePushNotification(["kind": "answer", "session": id.uuidString, "s": signal])
            } else {
                handled = await initiator?.receivePushAnswer(signal, session: id)
            }
            XCTAssertEqual(handled, true)
        })
        recipient = mac
        initiator = phone
        mac.startPersonalDiscovery(deviceName: "Mac")
        defer { mac.stopPersonalDiscovery() }
        try await waitUntil { discoveryPending }
        let phoneToken = Data(repeating: 1, count: 32)
        phone.updatePushDeviceToken(phoneToken)
        mac.updatePushDeviceToken(Data(repeating: 2, count: 32))
        XCTAssertTrue(phone.canConnectUsingPush(to: macKey.fingerprint), phone.pushStatus ?? "")
        let (otherDevice, _) = try device()
        try mac.savePairingCode(otherDevice.pairingCode)
        try otherDevice.pair(with: macKey.pairingCode)
        let unauthorizedOffer = try otherDevice.makeOffer(sdp: "untrusted push route")
        let ignored = await mac.receivePushSignal(unauthorizedOffer.token)
        XCTAssertFalse(ignored)
        XCTAssertNil(mac.incomingPushExchange)
        XCTAssertEqual(mac.phase, .idle)

        try await withLoopbackDevices([phone, mac]) {
            let logStart = DebugLogStore.shared.entries.last?.id ?? 0
            await phone.connectUsingPush(to: mac.ownFingerprint)
            try await waitUntil({ phone.phase == .connected && mac.phase == .connected }, timeout: .seconds(25))
            XCTAssertNotNil(sentOffer)
            XCTAssertNotNil(sentAnswer)
            let newLogs = DebugLogStore.shared.entries.filter { $0.id > logStart }
            func duration(_ event: String) throws -> Int {
                let line = try XCTUnwrap(newLogs.last { $0.line.contains(" " + event + " durationMs=") })
                return try XCTUnwrap(Int(line.line.components(separatedBy: "durationMs=").last ?? ""))
            }
            let roundTrip = try duration("push.answer.notification-verified")
            XCTAssertGreaterThanOrEqual(roundTrip, 0)
            XCTAssertGreaterThanOrEqual(try duration("push.connect.verified"), roundTrip)
            XCTAssertNil(phonePrefs.object(forKey: timingKey))
            XCTAssertFalse(phone.pushBusy)
            XCTAssertFalse(mac.pushBusy)
            let accepted = try XCTUnwrap(mac.incomingPushExchange)
            guard case let .accepted(sentAt, acceptedAt) = accepted.answer else {
                return XCTFail("Expected APNs to accept the reply")
            }
            XCTAssertLessThanOrEqual(accepted.receivedAt, sentAt)
            XCTAssertLessThanOrEqual(sentAt, acceptedAt)
            XCTAssertEqual(accepted.peerFingerprint, phone.ownFingerprint)
            XCTAssertEqual(accepted.receivedAt, notificationDate)
            try assertPushTimeline(mac, [.offerReceived, .offerVerified, .sendingAnswer, .pushAnswerAccepted])
            try assertPushTimeline(phone, [.preparingOffer, .sendingPushOffer, .pushAnswerReceived, .answerVerified])
            XCTAssertNil(phone.incomingPushExchange)
            XCTAssertEqual(cloud.offers.count, 0)
            XCTAssertEqual(cloud.answers.count, 0)
            #if os(macOS)
            XCTAssertFalse(mac.allowRemoteTerminal)
            XCTAssertFalse(mac.receiverServices(for: phoneKey.fingerprint).screenEnabled)
            #endif
            ConnectionRoute.icloud.setEnabled(false, in: phonePrefs)
            phone.connectionRoutesDidChange()
            XCTAssertEqual(phone.phase, .connected)
            ConnectionRoute.apns.setEnabled(false, in: phonePrefs)
            phone.connectionRoutesDidChange()
            try await waitUntil { phone.phase == .idle }
            await mac.reset()
            let replayed = await mac.receivePushSignal(try XCTUnwrap(sentOffer))
            XCTAssertFalse(replayed)
            XCTAssertEqual(mac.incomingPushExchange, accepted)
            XCTAssertEqual(mac.pushProgress.attempts.first?.stage, .failed(.replay))
            let stale = await phone.receivePushSignal(try XCTUnwrap(sentAnswer))
            XCTAssertFalse(stale)
            XCTAssertEqual(mac.phase, .idle)
            XCTAssertNil(phonePrefs.object(forKey: timingKey))
            ConnectionRoute.icloud.setEnabled(true, in: phonePrefs)
            ConnectionRoute.apns.setEnabled(true, in: phonePrefs)
            phone.connectionRoutesDidChange()
            XCTAssertFalse(phone.pushDeviceTokenAvailable)
            phone.updatePushDeviceToken(phoneToken)
            mac.reportPushRegistrationFailure(APNSGatewayError.invalidToken)
            notificationDate = Date.now.addingTimeInterval(-2)
            macTokenAtDelivery = Data(repeating: 2, count: 32)
            let home = OutgoingConnections(setup: phone, localDiscovery: nil)
            activeHome = home
            phone.personalDevices = [PersonalDevice(id: mac.ownFingerprint, name: "Mac", kind: .mac)]
            XCTAssertTrue(phone.canConnectUsingPersonalCloud(to: mac.ownFingerprint))
            let link = try XCTUnwrap(home.connectUsingPush(to: mac.ownFingerprint))
            XCTAssertTrue(home.connect(to: mac.ownFingerprint)?.model === link.model)
            XCTAssertTrue(home.connectUsingCloud(to: mac.ownFingerprint)?.model === link.model)
            let container = try XCTUnwrap(phone.transport.webView.superview)
            container.addSubview(link.model.transport.webView)
            try await waitUntil({ link.model.phase == .connected && mac.phase == .connected }, timeout: .seconds(25))
            XCTAssertTrue(link.model.usesPushSignaling)
            XCTAssertNil(macTokenAtDelivery)
            XCTAssertTrue(link.model.pushProgress === phone.pushProgress)
            try await waitUntil { mac.pushProgress.attempts.first?.stage == .pushAnswerAccepted }
            try assertPushTimeline(mac, [.offerReceived, .waitingForToken, .offerVerified, .sendingAnswer, .pushAnswerAccepted])
            NotificationCenter.default.post(name: .CKAccountChanged, object: nil)
            try await Task.sleep(for: .milliseconds(80))
            XCTAssertTrue(home.link(for: mac.ownFingerprint)?.model === link.model)
            XCTAssertEqual(link.model.phase, .connected)
            await home.disconnect(mac.ownFingerprint)
            await mac.reset()
            // A rejected STUN setting fails before the WebRTC transport leaves idle.
            // An explicit iCloud retry on that link must report its actual signaling route.
            phone.useSTUN = true
            phone.stunAddress = "invalid"
            XCTAssertEqual(phone.preferredOutgoingSignaling(for: mac.ownFingerprint), .push)
            let retry = try XCTUnwrap(home.connect(to: mac.ownFingerprint))
            try await waitUntil { retry.model.error != nil }
            XCTAssertEqual(retry.model.phase, .idle)
            XCTAssertTrue(retry.model.usesPushSignaling)
            cloud.check = { throw CloudSignalStoreError.account }
            phone.useSTUN = false
            // CKAccountChanged removed the previous account's device roster.
            phone.personalDevices = [PersonalDevice(id: mac.ownFingerprint, name: "Mac", kind: .mac)]
            XCTAssertTrue(home.connectUsingCloud(to: mac.ownFingerprint)?.model === retry.model)
            XCTAssertTrue(retry.model.cloudBusy)
            XCTAssertFalse(retry.model.usesPushSignaling)
            await home.disconnect(mac.ownFingerprint)
            phone.updatePushDeviceToken(Data(repeating: 3, count: 32))
            XCTAssertTrue(phone.canConnectUsingPush(to: mac.ownFingerprint))
            phone.reportPushRegistrationFailure(APNSGatewayError.invalidToken)
            XCTAssertTrue(phone.canConnectUsingPush(to: mac.ownFingerprint))
            await mac.unregisterDevice(phone.ownFingerprint)
            XCTAssertNil(try macRoutes.route(for: phone.ownFingerprint, direction: .incoming))
        }
    }
}

#if os(macOS)
extension CloudExchangeTests {
    func testPhoneTransfersFilesOverRegisteredConnection() async throws {
        try await exerciseFileTransfer(as: .phone)
    }

    func testPhoneBrowsesThroughRegisteredMac() async throws {
        try await exerciseBrowser(as: .phone)
    }

    func testMacBrowsesThroughRegisteredMac() async throws {
        try await exerciseBrowser(as: .mac)
    }

    func testHTTPSLocalhostUsesSelectedWorkMacAndChecksItsCertificate() async throws {
        let (viewer, host) = try devices(using: TestCloudMailbox(), initiatorRole: .mac)
        let identity = try BrowserLoopbackTLS()
        let site = try BrowserPageTestServer(parameters: identity.listenerParameters())
        site.html = "<title>Work Mac TLS</title><a href='https://localhost:3111/api'>API</a>"
        try await site.start()
        defer { site.stop() }
        let reservation = try BrowserPageTestServer()
        try await reservation.start()
        let port = reservation.port
        reservation.stop()
        var trustFixture = true
        host.browser = BrowserTunnelSession(session: host) { name, requestedPort, stream, secure in
            guard secure, name == "localhost", requestedPort == port else { throw URLError(.unsupportedURL) }
            let options = NWProtocolTLS.Options()
            if trustFixture {
                // Trust only this test server, without touching the system's trusted roots.
                sec_protocol_options_set_verify_block(options.securityProtocolOptions, { _, peer, complete in
                    let trust = sec_trust_copy_ref(peer).takeRetainedValue()
                    SecTrustSetAnchorCertificates(trust, [identity.certificate] as CFArray)
                    SecTrustSetAnchorCertificatesOnly(trust, true)
                    complete(SecTrustEvaluateWithError(trust, nil))
                }, .main)
            }
            try await BrowserHostConnection.connect(host: name, port: site.port, stream: stream, tls: options)
        }
        try await withLoopbackDevices([viewer, host]) {
            host.setBrowserAllowed(true, for: viewer.ownFingerprint)
            host.enableAutomaticCloudListening()
            defer { host.stopCloudListening() }
            viewer.connectUsingCloud()
            try await waitUntil({ viewer.browser.allowed }, timeout: .seconds(25))
            let url = try XCTUnwrap(URL(string: "https://localhost:\(port)/result"))
            let browser = RemoteBrowserTabs(session: viewer.browser, initialURL: url)
            defer { browser.stop() }
            await browser.start()
            let tab = browser.selectedTab
            let view = try XCTUnwrap(tab.webView)
            try XCTUnwrap(viewer.transport.webView.superview).addSubview(view)
            try await waitUntil({ tab.pageError != nil || view.title == "Work Mac TLS" ||
                (!view.isLoading && view.url == url) }, timeout: .seconds(20))
            XCTAssertNil(tab.pageError?.message)
            XCTAssertEqual(view.title, "Work Mac TLS")
            XCTAssertTrue(site.paths.contains("/result"), site.paths.description)
            XCTAssertFalse(site.receivedForwardingCredential)
            try await waitUntil { tab.suggestedPorts == [3111] }
            trustFixture = false
            tab.navigate("https://localhost:\(port)/untrusted")
            try await waitUntil { !view.isLoading && view.url?.path == "/untrusted" || tab.pageError != nil }
            XCTAssertFalse(site.paths.contains("/untrusted"))
            await viewer.reset()
            await host.reset()
        }
    }

    func testBrowserDistributesOnlyOfferedRootsAndRevokesLive() async throws {
        let (viewer, host) = try devices(using: TestCloudMailbox())
        let distribution = MacBrowserAuthorities(defaults: host.cloudPreferences)
        let ca = try XCTUnwrap(BrowserAuthority(Data(BrowserAuthorityTests.root.utf8)))
        XCTAssertNil(distribution.add(ca))
        try await withLoopbackDevices([viewer, host]) {
            host.enableAutomaticCloudListening()
            defer { host.stopCloudListening() }
            viewer.connectUsingCloud()
            try await waitUntil({ viewer.browser.tabStore != nil }, timeout: .seconds(25))
            XCTAssertFalse(viewer.browser.allowed)
            XCTAssertTrue(viewer.browser.offeredAuthorities.isEmpty)
            host.setBrowserAllowed(true, for: viewer.ownFingerprint)
            try await waitUntil { viewer.browser.allowed }
            let tabs = RemoteBrowserTabs(session: viewer.browser)
            defer { tabs.stop() }
            let roots = try XCTUnwrap(tabs.authorities)
            let gateway = BrowserLocalGateway.shared(for: viewer.browser)
            let originalID = try XCTUnwrap(gateway.store.identifier)
            let originalTab = tabs.selectedTab
            XCTAssertEqual(roots.items.map(\.id), [ca.id])
            XCTAssertEqual(roots.items.first?.enabled, false)
            roots.setEnabled(true, id: ca.id)
            XCTAssertEqual(roots.items.first?.enabled, true)
            XCTAssertNotEqual(gateway.store.identifier, originalID)
            XCTAssertFalse(originalTab === tabs.selectedTab)
            distribution.remove(id: ca.id)
            try await waitUntil { roots.items.isEmpty }
            XCTAssertEqual(gateway.store.identifier, originalID)
            XCTAssertTrue(viewer.browser.allowed)
            XCTAssertNil(distribution.add(ca))
            try await waitUntil { roots.items.first?.enabled == false }
            host.setBrowserAllowed(false, for: viewer.ownFingerprint)
            try await waitUntil { !viewer.browser.allowed }
            XCTAssertTrue(viewer.browser.offeredAuthorities.isEmpty)
            await viewer.reset()
            await host.reset()
        }
    }

    func testBrowserTabsKeepTheirPagesAndShareTheConnectedMacsLocalhost() async throws {
        let (viewer, host) = try devices(using: TestCloudMailbox())
        let site = try BrowserPageTestServer()
        try await site.start()
        defer { site.stop() }
        let api = try BrowserPageTestServer()
        try await api.start()
        defer { api.stop() }

        // Both test peers share a kernel. Give the simulated Mac its own port
        // namespace while keeping the actual WebKit, WebRTC and TCP paths.
        let reservation = try BrowserPageTestServer()
        try await reservation.start()
        let forwardedPort = reservation.port
        let secondReservation = try BrowserPageTestServer()
        try await secondReservation.start()
        let apiPort = secondReservation.port
        secondReservation.stop()
        reservation.stop()
        api.corsOrigin = "http://localhost:\(forwardedPort)"
        var dials: [String] = []
        host.browser = BrowserTunnelSession(session: host) { name, port, stream, secure in
            XCTAssertFalse(secure)
            if name == "localhost", port == apiPort {
                return try await BrowserHostConnection.connect(host: "127.0.0.1", port: api.port, stream: stream)
            }
            guard ["localhost", "127.0.0.1", "development-site.invalid"].contains(name), port == forwardedPort else {
                throw URLError(.cannotConnectToHost)
            }
            dials.append(name)
            try await BrowserHostConnection.connect(host: "127.0.0.1", port: site.port, stream: stream)
        }
        try await withLoopbackDevices([viewer, host]) {
            host.enableAutomaticCloudListening()
            defer { host.stopCloudListening() }
            host.setBrowserAllowed(true, for: viewer.ownFingerprint)
            viewer.connectUsingCloud()
            try await waitUntil({ viewer.browser.allowed }, timeout: .seconds(25))
            let setup = SessionModel(role: .mac, identityProvider: { throw PairingError.missingPeer },
                                     cloudPreferences: viewer.cloudPreferences)
            let delegate = JIKAAppDelegate(model: setup, windowAutosaveName: "JIKA.BrowserWorkspaceTests",
                                           preferences: viewer.cloudPreferences)
            let previousPolicy = NSApp.activationPolicy()
            delegate.openHomePage()
            let window = try XCTUnwrap(NSApp.windows.compactMap { $0 as? UnifiedWorkspaceWindow }
                .first { $0.delegate === delegate })
            let workspace = window.workspace
            window.navigation.page = .terminal
            defer { workspace.closeAll(); window.close(); NSApp.setActivationPolicy(previousPolicy) }
            let peer = TerminalWorkspace.RemotePeer(session: viewer, name: "Test Mac")
            let terminalURL = try XCTUnwrap(URL(string: "http://localhost:\(forwardedPort)/from-terminal?q=one"))
            let tabStore = try XCTUnwrap(viewer.browser.tabStore)
            tabStore.save(BrowserTabSession(pages: [.init(url: terminalURL, title: "Unpinned from a previous version")], selectedIndex: 0))
            let parent = try XCTUnwrap(workspace.openTool(.browser, for: peer))
            let browser = try XCTUnwrap(parent.browserTabs)
            XCTAssertNil(browser.selectedTab.url)
            browser.openTerminalLink(terminalURL)
            XCTAssertTrue(workspace.openTool(.browser, for: peer) === parent)
            XCTAssertEqual(workspace.tabs.count, 1)
            await browser.start()
            let first = browser.selectedTab
            try await waitUntil { first.webView?.url == terminalURL && first.webView?.title == "Test Page" }
            XCTAssertEqual(browser.tabs.count, 1)
            let nextLink = try XCTUnwrap(URL(string: "http://localhost:\(forwardedPort)/from-second-link"))
            workspace.openLocal()
            let localID = workspace.selectedTabID
            try await waitUntil { first.webView?.window == nil }
            XCTAssertEqual(first.webView?.url, terminalURL)
            XCTAssertNil(window.selectedBrowser)
            XCTAssertTrue(workspace.openTool(.browser, for: peer) === parent)
            XCTAssertEqual(workspace.tabs.count, 2)
            browser.openTerminalLink(nextLink)
            let second = browser.selectedTab
            await second.start()
            try await waitUntil { second.webView?.url == nextLink && second.webView?.title == "Test Page" }
            XCTAssertEqual(browser.tabs.count, 2)
            XCTAssertEqual(first.webView?.url, terminalURL)
            let firstPage = try XCTUnwrap(first.webView)
            let secondPage = try XCTUnwrap(second.webView)
            try await checkStoppingNavigation(in: browser, site: site, origin: terminalURL, apiPort: apiPort)
            XCTAssertEqual(secondPage.url, nextLink)
            XCTAssertFalse(firstPage === secondPage)
            let registration = try XCTUnwrap(viewer.browser.browserDataStoreIdentifier)
            XCTAssertEqual(firstPage.configuration.websiteDataStore.identifier, registration)
            XCTAssertEqual(secondPage.configuration.websiteDataStore.identifier, registration)
            @MainActor func load(_ path: String, on tab: RemoteBrowserTab, host name: String = "localhost") async throws {
                let web = try XCTUnwrap(tab.webView)
                browser.select(tab)
                try await waitUntil { web.window === window }
                let url = "http://\(name):\(forwardedPort)\(path)"
                tab.navigate(url)
                try await waitUntil { tab.errorText != nil || (!web.isLoading && web.title == "Test Page" && web.url?.absoluteString == url) }
                XCTAssertNil(tab.errorText)
                XCTAssertTrue(site.paths.contains(path))
                XCTAssertTrue(dials.contains(name))
            }
            try await load("/first", on: first)
            try checkBrowserCommands(in: window, tabs: browser, delegate: delegate)
            let savedURL = try XCTUnwrap(firstPage.url)
            let bookmarks = viewer.browser.makeBookmarks()
            bookmarks.add(url: savedURL, title: firstPage.title)
            XCTAssertEqual(viewer.browser.makeBookmarks().items.map(\.url), [savedURL])
            _ = try await firstPage.evaluateJavaScript("window.tabMarker = 'first'")
            try await load("/second", on: second)
            let numeric = browser.addTab()
            await numeric.start()
            try await load("/numeric", on: numeric, host: "127.0.0.1")
            browser.close(numeric)
            browser.select(first)
            let marker = try await firstPage.evaluateJavaScript("window.tabMarker")
            XCTAssertEqual(marker as? String, "first")
            try await checkAdditionalPorts(first: first, second: second, apiPort: apiPort, api: api)
            XCTAssertEqual(secondPage.url?.path, "/second")
            let socket = BrowserSocket(NWConnection(host: .ipv4(.loopback),
                                                    port: try XCTUnwrap(.init(rawValue: forwardedPort)), using: .tcp))
            defer { socket.close() }
            try await socket.start()
            try await socket.write(Data("GET /unrelated HTTP/1.1\r\nHost: localhost:\(forwardedPort)\r\n\r\n".utf8))
            let head = try await BrowserHTTPReader().through(Data("\r\n\r\n".utf8), maximum: 4096, from: socket)
            XCTAssertTrue(String(decoding: head, as: UTF8.self).hasPrefix("HTTP/1.1 403"))
            XCTAssertFalse(site.paths.contains("/unrelated"))

            browser.select(second)
            try await load("/proxied", on: second, host: "development-site.invalid")
            second.traverse(forward: false)
            try await waitUntil { !secondPage.isLoading && secondPage.url?.path == "/second" }
            browser.close(second)
            XCTAssertTrue(browser.selectedTab === first)
            XCTAssertNil(second.webView)
            let live = try await BrowserPageTestServer.liveMessage(in: firstPage)
            XCTAssertEqual(live, BrowserPageTestServer.livePayload)
            _ = try await firstPage.evaluateJavaScript("""
                const link = document.createElement('a');
                link.href = '/new-tab';
                link.target = '_blank';
                document.body.append(link);
                link.click();
                """)
            try await waitUntil { browser.tabs.count == 2 && browser.selectedTab.url?.path == "/new-tab" }
            XCTAssertEqual(firstPage.url?.path, "/first")
            browser.close(browser.selectedTab)
            XCTAssertFalse(site.receivedForwardingCredential)
            _ = try await firstPage.evaluateJavaScript("""
                const archive = document.createElement('a');
                archive.href = '/archive';
                archive.download = 'archive.zip';
                document.body.append(archive);
                archive.click();
                """)
            let downloadNotice = L("browser.download.unsupported")
            try await waitUntil { first.errorText == downloadNotice }
            XCTAssertEqual(firstPage.url?.path, "/first")
            XCTAssertFalse(site.paths.contains("/archive"))

            _ = try await firstPage.evaluateJavaScript("document.cookie = 'login=active; Path=/; Max-Age=3600'")
            let cookieStore = firstPage.configuration.websiteDataStore.httpCookieStore
            let beforeClear = await cookieStore.allCookies()
            XCTAssertTrue(beforeClear.contains { $0.name == "login" && $0.value == "active" })
            await browser.clearWebsiteData(.all)
            let afterClear = await cookieStore.allCookies()
            XCTAssertFalse(afterClear.contains { $0.name == "login" })
            let response = try await firstPage.callAsyncJavaScript("""
                return (await fetch('/after-clear', {cache: 'no-store'})).status;
                """, arguments: [:], in: nil, contentWorld: .page)
            XCTAssertEqual(response as? Int, 200)
            XCTAssertTrue(site.paths.contains("/after-clear"))
            XCTAssertFalse(site.receivedForwardingCredential)

            // A service already bound on the viewer must never receive this navigation.
            first.navigate("http://localhost:\(site.port)/wrong-mac")
            try await waitUntil { first.errorText != nil }
            XCTAssertFalse(site.paths.contains("/wrong-mac"))
            browser.close(first)
            let blank = browser.selectedTab
            await blank.start()
            XCTAssertEqual(browser.tabs.count, 1)
            XCTAssertNil(first.webView)
            XCTAssertNotNil(blank.webView)
            XCTAssertNil(blank.url)
            let savedTab = browser.addTab()
            await savedTab.start()
            let blankView = try XCTUnwrap(blank.webView)
            blank.webView(blankView, didFailProvisionalNavigation: nil, withError: try BrowserCertificateTests.untrustedPeerError())
            XCTAssertEqual(blank.pageError?.certificate?.issuer, "C=US, O=JIKA Test Issuer")
            XCTAssertNil(savedTab.pageError)
            blank.navigate(nil)
            XCTAssertNotNil(blank.errorText)
            XCTAssertNil(blank.pageError?.certificate)
            try await load("/restore", on: savedTab)
            try await waitUntil { savedTab.url?.path == "/restore" && savedTab.title == "Test Page" }
            let savedPageAddress = try XCTUnwrap(savedTab.url)
            browser.togglePinned(savedTab)
            let otherPinned = browser.addTab()
            await otherPinned.start()
            try await load("/restore-first", on: otherPinned)
            try await waitUntil { otherPinned.url?.path == "/restore-first" && otherPinned.title == "Test Page" }
            let otherAddress = try XCTUnwrap(otherPinned.url)
            browser.togglePinned(otherPinned)
            browser.moveTab(otherPinned.id, toOffset: 0)
            try await load("/discard", on: blank)
            host.setBrowserAllowed(false, for: viewer.ownFingerprint)
            try await waitUntil { blank.webView == nil && !viewer.browser.allowed && workspace.selectedTabID == localID }
            XCTAssertNil(workspace.openTool(.browser, for: peer))
            host.setBrowserAllowed(true, for: viewer.ownFingerprint)
            try await waitUntil { viewer.browser.allowed }
            let reopened = try XCTUnwrap(workspace.openTool(.browser, for: peer))
            let restored = try XCTUnwrap(reopened.browserTabs)
            XCTAssertEqual(restored.tabs.map(\.url), [otherAddress, savedPageAddress])
            XCTAssertTrue(restored.tabs.allSatisfy(\.isPinned))
            XCTAssertTrue(restored.selectedTab === restored.tabs.first)
            let restoredPage = try XCTUnwrap(restored.tabs.dropFirst().first)
            XCTAssertEqual(restoredPage.title, "Test Page")
            await restored.start()
            XCTAssertNil(restoredPage.webView)
            restored.select(restoredPage)
            try await waitUntil {
                restored.selectedTab.webView?.title == "Test Page" && restored.selectedTab.webView?.url == savedPageAddress
            }
            XCTAssertFalse(restored.selectedTab.canGoBack)
            restored.togglePinned(try XCTUnwrap(restored.tabs.first))
            window.requestCloseTab(reopened.id)
            XCTAssertEqual(workspace.selectedTabID, localID)
            let selectedOnReopen = RemoteBrowserTabs(session: viewer.browser)
            XCTAssertEqual(selectedOnReopen.selectedTab.url, savedPageAddress)
            XCTAssertEqual(selectedOnReopen.tabs.count, 1)
            selectedOnReopen.close(selectedOnReopen.selectedTab)
            selectedOnReopen.stop()
            XCTAssertNil(tabStore.read())
            await viewer.reset()
            await host.reset()
            XCTAssertEqual(bookmarks.items.map(\.url), [savedURL])
            await viewer.unregisterDevice(host.ownFingerprint)
            XCTAssertTrue(bookmarks.items.isEmpty)
        }
    }

    private func checkStoppingNavigation(in browser: RemoteBrowserTabs, site: BrowserPageTestServer,
                                         origin: URL, apiPort: UInt16) async throws {
        let destination = try XCTUnwrap(URL(string: "/stoppable", relativeTo: origin)?.absoluteURL)
        let tab = browser.addTab()
        defer { browser.close(tab) }
        tab.navigate(destination)
        XCTAssertEqual(tab.addressURL, destination)
        tab.stopLoading()
        XCTAssertFalse(tab.loading)
        XCTAssertNil(tab.url)
        XCTAssertEqual(tab.retryURL, destination)
        XCTAssertEqual(tab.addressURL, destination)
        await tab.start()
        let view = try XCTUnwrap(tab.webView)
        XCTAssertFalse(site.paths.contains(destination.path))

        let document = AsyncStream<Void>.makeStream()
        let image = AsyncStream<Void>.makeStream()
        let otherDocument = AsyncStream<Void>.makeStream()
        let otherURL = try XCTUnwrap(URL(string: "/other-loading-tab", relativeTo: origin)?.absoluteURL)
        let originalHTML = site.html
        site.html = "<!doctype html><title>Stoppable</title><img src='/held-image'>"
        site.beforeResponse = { path in
            if path == destination.path { for await _ in document.stream {} }
            if path == "/held-image" { for await _ in image.stream {} }
            if path == otherURL.path { for await _ in otherDocument.stream {} }
        }
        defer {
            site.beforeResponse = nil
            site.html = originalHTML
            document.continuation.finish()
            image.continuation.finish()
            otherDocument.continuation.finish()
        }

        // Stop a real pending response before WebKit has any history to reload.
        tab.reload()
        try await waitUntil { view.isLoading && tab.loading && site.paths.contains(destination.path) }
        tab.stopLoading()
        try await waitUntil { !view.isLoading && !tab.loading }
        XCTAssertNil(tab.url)
        XCTAssertEqual(tab.retryURL, destination)
        XCTAssertNil(tab.errorText)
        document.continuation.finish()

        // Stop after the document commits, while an image is still outstanding.
        tab.reload()
        try await waitUntil { tab.url == destination && tab.loading && site.paths.contains("/held-image") }
        let page = try XCTUnwrap(tab.portSettingsOrigin)
        try await tab.setPort(apiPort, allowed: true, on: page)
        let other = browser.addTab()
        defer { browser.close(other) }
        await other.start()
        let unavailableURL = try XCTUnwrap(URL(string: "http://localhost:\(site.port)/unavailable"))
        other.navigate(unavailableURL)
        try await waitUntil { !other.loading && other.errorText != nil }
        XCTAssertEqual(other.addressURL, unavailableURL)
        XCTAssertNil(other.url)
        other.navigate(otherURL)
        try await waitUntil { other.loading && site.paths.contains(otherURL.path) }
        browser.select(tab)
        tab.stopLoading()
        try await waitUntil { !view.isLoading && !tab.loading }
        XCTAssertEqual(view.backForwardList.currentItem?.url, destination)
        XCTAssertEqual(tab.additionalPorts, [apiPort])
        XCTAssertNil(tab.retryURL)
        XCTAssertNil(tab.errorText)
        XCTAssertTrue(other.loading)
        otherDocument.continuation.finish()
        image.continuation.finish()
        try await waitUntil { !other.loading && other.url == otherURL }

        let count = site.paths.filter { $0 == destination.path }.count
        tab.reload()
        try await waitUntil {
            !tab.loading && !view.isLoading && view.title == "Stoppable"
                && site.paths.filter { $0 == destination.path }.count > count
        }
        XCTAssertEqual(tab.url, destination)
        XCTAssertFalse(tab.canGoBack)
        XCTAssertNil(tab.errorText)

        // Before a page commits, the address bar names it only if the user asked for it.
        var released = false
        defer { released = true }
        site.beforeResponse = { path in
            while path.hasPrefix("/pending"), !released { try? await Task.sleep(for: .milliseconds(20)) }
        }
        _ = try await view.evaluateJavaScript("location.href = '/pending-link'")
        try await waitUntil { tab.loading && view.url?.path == "/pending-link" && site.paths.contains("/pending-link") }
        XCTAssertEqual(tab.addressURL, destination)
        let typedURL = try XCTUnwrap(URL(string: "/pending-typed", relativeTo: origin)?.absoluteURL)
        tab.navigate(typedURL)
        try await waitUntil { tab.loading && site.paths.contains(typedURL.path) }
        XCTAssertEqual(tab.addressURL, typedURL)
        // The page replaces that request with a navigation of its own.
        _ = try await view.evaluateJavaScript("location.href = '/pending-again'")
        try await waitUntil { tab.loading && view.url?.path == "/pending-again" && site.paths.contains("/pending-again") }
        XCTAssertEqual(tab.addressURL, destination)
        // A request that cannot start is not shown over the page's own navigation.
        tab.navigate(URL(string: "http://localhost/unqualified"))
        try await waitUntil { tab.errorText != nil }
        XCTAssertEqual(tab.errorText, L("browser.localhost.port.hint"))
        XCTAssertTrue(tab.loading)
        XCTAssertEqual(tab.addressURL, destination)
        released = true
        try await waitUntil { !tab.loading && tab.url?.path == "/pending-again" }
        XCTAssertEqual(tab.addressURL, tab.url)

        // A traversal the page starts moves WebKit's history position before that page commits.
        // WebKit can also restore a page from its cache at once; then there is no load to hold.
        site.beforeResponse = nil
        for step in ["/step-1", "/step-2"] {
            tab.navigate(URL(string: step, relativeTo: origin)?.absoluteURL)
            try await waitUntil { !tab.loading && tab.url?.path == step }
        }
        let last = try XCTUnwrap(tab.url)
        var held = true
        defer { held = false }
        site.beforeResponse = { path in
            while held, path == destination.path || path == last.path { try? await Task.sleep(for: .milliseconds(20)) }
        }
        func requests(_ url: URL) -> Int { site.paths.filter { $0 == url.path }.count }
        var earlier = requests(destination)
        _ = try await view.evaluateJavaScript("history.go(-3); true")
        try await waitUntil { requests(destination) > earlier || (!view.isLoading && view.url == destination) }
        if requests(destination) > earlier {
            XCTAssertTrue(tab.loading)
            XCTAssertEqual(tab.url, last)
            XCTAssertEqual(tab.addressURL, last)
        }
        held = false
        try await waitUntil { !tab.loading && !view.isLoading && tab.url == destination }
        XCTAssertEqual(tab.addressURL, destination)

        // A traversal that never commits leaves that position behind. The tab still names the displayed page.
        held = true
        earlier = requests(last)
        _ = try await view.evaluateJavaScript("history.go(3); true")
        try await waitUntil { requests(last) > earlier || (!view.isLoading && view.url == last) }
        if requests(last) > earlier {
            _ = try await view.evaluateJavaScript("location.href = '/no-content'")
            try await waitUntil { site.paths.contains("/no-content") && !tab.loading && !view.isLoading }
            XCTAssertEqual(view.url, destination)
            XCTAssertEqual(tab.url, destination)
            XCTAssertEqual(tab.addressURL, destination)
            XCTAssertNil(tab.errorText)
        }
        held = false
        try await waitUntil { !tab.loading && !view.isLoading }

        // WebKit accepts a PDF and can then refuse to show it in this tab. That does not pass in silence.
        let shown = tab.url
        _ = try await view.evaluateJavaScript("location.href = '/manual.pdf'")
        try await waitUntil {
            site.paths.contains("/manual.pdf") && !tab.loading && (tab.url?.path == "/manual.pdf" || tab.errorText != nil)
        }
        if tab.url?.path != "/manual.pdf" {
            XCTAssertEqual(tab.errorText, L("browser.download.unsupported"))
            XCTAssertEqual(tab.pageError?.keepsTypedAddress, false)
            XCTAssertEqual(tab.url, shown)
            XCTAssertEqual(tab.addressURL, shown)
        }
    }

    private func checkBrowserCommands(in window: UnifiedWorkspaceWindow, tabs: RemoteBrowserTabs, delegate: JIKAAppDelegate) throws {
        XCTAssertTrue(delegate.commandWindow === window)
        let oldMenu = NSApp.mainMenu, oldWindows = NSApp.windowsMenu, oldServices = NSApp.servicesMenu
        defer {
            NSApp.windowsMenu = oldWindows
            NSApp.servicesMenu = oldServices
            NSApp.mainMenu = oldMenu
        }
        delegate.installMainMenu()
        let shortcut = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "f",
            charactersIgnoringModifiers: "f", isARepeat: false, keyCode: 3))
        var recipient: RemoteBrowserTabs?
        let observation = NotificationCenter.default.publisher(for: .browserFindAction).sink {
            recipient = $0.object as? RemoteBrowserTabs
        }
        defer { observation.cancel() }
        XCTAssertTrue(try XCTUnwrap(NSApp.mainMenu).performKeyEquivalent(with: shortcut))
        XCTAssertTrue(recipient === tabs)
        let parentID = window.workspace.selectedTabID
        let originalPage = tabs.selectedTab
        defer { tabs.select(originalPage) }
        let childCount = tabs.tabs.count
        let newTab = NSMenuItem(title: "", action: #selector(delegate.newTerminalTab), keyEquivalent: "t")
        let close = NSMenuItem(title: "", action: NSSelectorFromString("closeTabOrWindow"), keyEquivalent: "w")
        for item in [newTab, close] {
            XCTAssertTrue(delegate.validateMenuItem(item))
            XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: delegate, from: item))
            XCTAssertEqual(window.workspace.selectedTabID, parentID)
            XCTAssertEqual(tabs.tabs.count, item === newTab ? childCount + 1 : childCount)
        }
        XCTAssertEqual(newTab.title, L("browser.tab.new"))
        XCTAssertEqual(close.title, L("browser.tab.close"))
    }

    private func checkAdditionalPorts(first: RemoteBrowserTab, second: RemoteBrowserTab, apiPort: UInt16,
                                      api: BrowserPageTestServer) async throws {
        let firstView = try XCTUnwrap(first.webView), secondView = try XCTUnwrap(second.webView)
        let origin = try XCTUnwrap(first.portSettingsOrigin)
        let url = "http://localhost:\(apiPort)"
        func fetch(_ view: WKWebView, path: String) async throws -> String? {
            let value = try await view.callAsyncJavaScript("""
                try { return await (await fetch(url)).text(); } catch { return "blocked"; }
                """, arguments: ["url": url + path], in: nil, contentWorld: .page)
            return value as? String
        }
        try await first.setPort(apiPort, allowed: true, on: origin)
        let denied = try await fetch(secondView, path: "/cors-denied")
        XCTAssertEqual(denied, "blocked")
        try await waitUntil { second.suggestedPorts.contains(apiPort) }
        XCTAssertFalse(api.paths.contains("/cors-denied"))

        let get = try await fetch(firstView, path: "/cors?q=hello%20world")
        XCTAssertEqual(get, "remote API")
        XCTAssertTrue(api.paths.contains("/cors?q=hello%20world"))
        let post = try await firstView.callAsyncJavaScript("""
            const request = new Request(url, {method: 'POST', headers: {'Content-Type': 'application/json'}, body: '{}'});
            const response = await fetch(request);
            return [response.url, response.clone().url, await response.text()];
            """, arguments: ["url": url + "/cors-json"], in: nil, contentWorld: .page)
        XCTAssertEqual(post as? [String], [url + "/cors-json", url + "/cors-json", "remote API"])
        XCTAssertTrue(api.corsMethods.contains("OPTIONS"))
        XCTAssertTrue(api.corsMethods.contains("POST"))
        XCTAssertEqual(api.corsBodies, ["{}"])
        let xhr = try await firstView.callAsyncJavaScript("""
            return await new Promise((resolve, reject) => {
                const xhr = new XMLHttpRequest();
                xhr.open("GET", url); xhr.onload = () => resolve([xhr.responseURL, xhr.responseText]); xhr.onerror = reject; xhr.send();
            });
            """, arguments: ["url": url + "/cors-xhr"], in: nil, contentWorld: .page)
        XCTAssertEqual(xhr as? [String], [url + "/cors-xhr", "remote API"])
        let rejectedBySite = try await fetch(firstView, path: "/no-cors-header")
        XCTAssertEqual(rejectedBySite, "blocked")
        XCTAssertTrue(api.paths.contains("/no-cors-header"))
        let message = try await firstView.callAsyncJavaScript("""
            return await new Promise((resolve, reject) => {
                const ws = new WebSocket(url); ws.onmessage = event => resolve(event.data); ws.onerror = reject;
            });
            """, arguments: ["url": "ws://localhost:\(apiPort)/live"], in: nil, contentWorld: .page)
        XCTAssertEqual(message as? String, BrowserPageTestServer.livePayload)
        XCTAssertFalse(api.receivedPortTicket)
        XCTAssertFalse(api.receivedForwardingCredential)

        try await second.setPort(apiPort, allowed: true, on: origin)
        try await first.setPort(apiPort, allowed: false, on: origin)
        try await waitUntil { !firstView.isLoading && firstView.title == "Test Page" }
        let removed = try await fetch(firstView, path: "/cors-revoked")
        XCTAssertEqual(removed, "blocked")
        XCTAssertFalse(api.paths.contains("/cors-revoked"))
        let retained = try await fetch(secondView, path: "/cors-retained")
        XCTAssertEqual(retained, "remote API")
    }

    private func exerciseBrowser(as role: SessionModel.Role) async throws {
        let (viewer, host) = try devices(using: TestCloudMailbox(), initiatorRole: role)
        let destination = role == .phone ? "localhost" : "127.0.0.1"
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let server = try NWListener(using: parameters)
        defer { server.cancel() }
        server.newConnectionHandler = { connection in
            Task { @MainActor in
                let socket = BrowserSocket(connection)
                defer { socket.close() }
                do {
                    try await socket.start()
                    while let data = try await socket.read() { try await socket.write(data) }
                    try await socket.finishWriting()
                } catch { /* Revoking permission closes the active TCP connection. */ }
            }
        }
        server.start(queue: .main)
        try await waitUntil { server.state == .ready && (server.port?.rawValue ?? 0) > 0 }
        let port = try XCTUnwrap(server.port?.rawValue)

        try await withLoopbackDevices([viewer, host]) {
            host.enableAutomaticCloudListening()
            defer { host.stopCloudListening() }
            viewer.connectUsingCloud()
            try await waitUntil({ viewer.phase == .connected && host.phase == .connected }, timeout: .seconds(25))
            XCTAssertFalse(viewer.browser.allowed)
            do {
                _ = try await viewer.browser.open(host: destination, port: port)
                XCTFail("An ungranted viewer opened a TCP connection")
            } catch {}
            host.setBrowserAllowed(true, for: viewer.ownFingerprint)
            try await waitUntil { viewer.browser.allowed }
            let stream = try await viewer.browser.open(host: destination, port: port)
            let payload = Data((0..<120_000).map { UInt8(truncatingIfNeeded: $0) })
            try await stream.write(payload)
            try await stream.finishWriting()
            var echoed = Data()
            while let bytes = try await stream.read() { echoed.append(bytes) }
            XCTAssertEqual(echoed, payload)
            stream.close()

            let active = try await viewer.browser.open(host: destination, port: port)
            host.setBrowserAllowed(false, for: viewer.ownFingerprint)
            try await waitUntil { !viewer.browser.allowed }
            do {
                try await active.write(Data([1]))
                XCTFail("Revoked session still forwarded data")
            } catch {}
            XCTAssertEqual(viewer.phase, .connected)
            await viewer.reset()
            await host.reset()
        }
    }

    func testCommonMCPLocalShellPowerAndInvitations() async throws {
        let (setup, peer) = try devices(using: TestCloudMailbox(), initiatorRole: .mac)
        let defaults = setup.cloudPreferences
        setup.personalDevices = [PersonalDevice(id: peer.ownFingerprint, name: "Office", kind: .mac)]
        setup.updatePushDeviceToken(Data(repeating: 17, count: 32))
        let workspace = TerminalWorkspace(model: setup)
        defer { workspace.closeAll(); setup.cancelKeyRegistration() }
        let reception = MacGuestReception(preferences: defaults)
        defer { for entry in reception.entries { reception.remove(entry) } }
        let local = MCPCommonOperations(setup: setup, workspace: workspace, reception: reception,
                                        guests: OutgoingGuests(preferences: defaults)) { _ in }
        let settings = MCPSettings(defaults: defaults)
        var approvals: [CommandApprovalRequest] = []
        let connections = OutgoingConnections(setup: setup, localDiscovery: nil)
        let service = MacMCPService(connections: connections, settings: settings, local: local) { request in
            approvals.append(request)
            return true
        }
        let session = MCPAuthorization()
        func call(_ tool: MCPTool, _ args: [String: Any] = [:]) async throws -> [[String: Any]] {
            try await service.call(tool, args, session: session)
        }
        func decode<T>(_ result: [[String: Any]], as type: T.Type) throws -> T {
            let text = try XCTUnwrap(result.first?["text"] as? String)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? T)
        }
        func expectFailure(_ tool: MCPTool, _ args: [String: Any] = [:]) async {
            do { _ = try await call(tool, args); XCTFail("Unexpected success for \(tool)") } catch {}
        }
        settings.update { $0.enabled = true }
        await expectFailure(.peers)
        await expectFailure(.localCreate)
        XCTAssertTrue(approvals.isEmpty)
        settings.update { $0.common = Set(MCPCommonAccess.allCases) }
        let rows = try decode(await call(.peers), as: [[String:Any]].self)
        XCTAssertEqual(rows.first?["peer_id"] as? String, peer.ownFingerprint)
        XCTAssertEqual(rows.first?["state"] as? String, "disconnected")
        XCTAssertEqual(rows.first?["enabled_tools"] as? [String], ["connect_peer"])
        let created = try decode(await call(.localCreate), as: [String:String].self)
        let tab = try XCTUnwrap(created["tab_id"])
        let shells = try decode(await call(.localList), as: [[String:Any]].self)
        XCTAssertTrue(shells.contains { $0["tab_id"] as? String == tab && $0["notifications_enabled"] as? Bool == false })
        let peerID = peer.ownFingerprint
        let tabOn: [String: Any] = ["tab_id":tab, "enabled":true]
        let peerOn: [String: Any] = ["peer_id":peerID, "enabled":true]
        await expectFailure(.localNotifications, ["tab_id":tab, "enabled":1])
        await expectFailure(.localNotifications, ["tab_id":UUID().uuidString, "enabled":true])
        await expectFailure(.peerNotifications, peerOn)
        XCTAssertTrue(setup.updateReceiverDevice(peerID) { $0.isListed = true })
        let independent = try decode(await call(.peerNotifications, peerOn), as: [String: Any].self)
        XCTAssertEqual(independent["notifications_enabled"] as? Bool, true)
        XCTAssertNil(setup.terminalNotificationRoute(for: peerID), "Notifications do not grant access to terminals")
        _ = try await call(.peerNotifications, ["peer_id":peerID, "enabled":false])
        XCTAssertFalse(setup.receiverServices(for: peerID).terminalEnabled)
        setup.setReceiverTerminalPermissions(enabled: true, allowsInput: false, for: peerID)
        settings.update { $0.common.subtract([.localNotifications, .peerNotifications]) }
        await expectFailure(.localNotifications, tabOn)
        await expectFailure(.peerNotifications, peerOn)
        settings.update { $0.common.insert(.localNotifications) }
        _ = try await call(.localNotifications, tabOn)
        XCTAssertTrue(workspace.activeLocalTerminals.first?.notificationsEnabled == true)
        let updatedTabs = try decode(await call(.localList), as: [[String: Any]].self)
        XCTAssertEqual(updatedTabs.first?["notifications_enabled"] as? Bool, true)
        await expectFailure(.peerNotifications, peerOn)
        settings.update { $0.common.insert(.peerNotifications) }
        let subscribed = try decode(await call(.peerNotifications, peerOn), as: [String: Any].self)
        XCTAssertEqual(subscribed["notifications_enabled"] as? Bool, true)
        XCTAssertEqual(subscribed["notification_delivery"] as? String, "waiting")
        XCTAssertFalse(setup.receiverServices(for: peerID).terminalInputAllowed)
        let updatedPeers = try decode(await call(.peers), as: [[String: Any]].self)
        XCTAssertEqual(updatedPeers.first?["notifications_enabled"] as? Bool, true)
        XCTAssertEqual(updatedPeers.first?["notification_delivery"] as? String, "waiting")
        _ = try await call(.localNotifications, ["tab_id":tab, "enabled":false])
        XCTAssertTrue(workspace.activeLocalTerminals.first?.notificationsEnabled == false)
        XCTAssertTrue(TerminalNotificationPreference(model: setup, peer: peerID).enabled)
        _ = try await call(.peerNotifications, ["peer_id":peerID, "enabled":false])
        XCTAssertFalse(TerminalNotificationPreference(model: setup, peer: peerID).enabled)
        let text = "JIKA_MCP_" + UUID().uuidString
        _ = try await call(.localInput, ["tab_id":tab, "text":"printf '%s\\n' '\(text)'", "submit":true])
        _ = try await call(.localInput, ["tab_id":tab, "text":"", "submit":true])
        XCTAssertEqual(approvals.map(\.title), [L("mcp.session.approve")])
        let deadline = ContinuousClock.now + .seconds(8)
        while true {
            let result = try await call(.localRead, ["tab_id":tab])
            if (result.first?["text"] as? String)?.contains(text) == true { break }
            guard ContinuousClock.now < deadline else { return XCTFail("Missing local shell output") }
            try await Task.sleep(for: .milliseconds(80))
        }
        await expectFailure(.localInput, ["tab_id":UUID().uuidString,"text":"x"])
        let applied = try decode(await call(.powerSet, ["enabled":true, "mode":"whileSharing"]), as: [String:Any].self)
        XCTAssertEqual(applied["mode"] as? String, "whileSharing")
        XCTAssertEqual(applied["enabled"] as? Bool, true)
        XCTAssertTrue(defaults.bool(forKey: MacScreenSharingPreferences.displayAwakeEnabledKey))
        await expectFailure(.powerSet, ["enabled":false, "mode":"never"])
        let read = try decode(await call(.powerGet), as: [String:Any].self)
        XCTAssertEqual(read["enabled"] as? Bool, true)

        let code = try decode(await call(.pairingCode), as: [String:String].self)
        XCTAssertEqual(code["code"], setup.registrationCode)
        let reused = try decode(await call(.pairingCode), as: [String:String].self)
        XCTAssertEqual(code, reused)
        await expectFailure(.pairingQR)
        XCTAssertEqual(setup.registrationCode, code["code"])
        setup.cancelKeyRegistration()
        let qr = try await call(.pairingQR)
        XCTAssertNotNil(setup.pushPairingQR)
        var assembler = SignalQR.Assembler(kind: .keyRegistration)
        var decoded: String?
        for frame in qr.dropFirst() {
            let png = try XCTUnwrap(Data(base64Encoded: XCTUnwrap(frame["data"] as? String)))
            let image = try XCTUnwrap(NSBitmapImageRep(data: png)?.cgImage)
            let request = makeQRBarcodeRequest()
            try VNImageRequestHandler(cgImage: image).perform([request])
            decoded = try assembler.add(XCTUnwrap(request.results?.first?.payloadStringValue))
        }
        XCTAssertEqual(decoded, setup.pushPairingQR)
        setup.cancelKeyRegistration()
        await expectFailure(.joinPairing, ["code":"invalid"])

        for kind in ["code", "qr"] {
            let result = try await call(.guestGet, ["kind":kind])
            let entry = try XCTUnwrap(reception.pending(kind == "code" ? .code : .qr))
            let info = try decode(result, as: [String:String].self)
            XCTAssertEqual(info["session_id"], entry.exchangeID.uuidString)
            if kind == "code" { XCTAssertEqual(info["code"], entry.model.keyInvitation?.qr) }
            else {
                XCTAssertEqual(result.last?["mimeType"] as? String, "image/png")
                XCTAssertEqual(info["qr_payload"], entry.model.keyInvitation?.qr)
            }
        }
        await expectFailure(.guestGet, ["kind":"answer","session_id":"stale"])
        await expectFailure(.guestInput, ["kind":"code","value":"invalid"])
        ConnectionRoute.guest.setEnabled(false, in: defaults)
        await expectFailure(.guestGet, ["kind":"code"])
        XCTAssertEqual(approvals.count, 1)
        XCTAssertFalse(approvals.contains { $0.details.contains(code["code"]!) })
    }

    func testMCPManualGuestOffersAndAnswersRequireLocalComparison() async throws {
        let (setup, _) = try devices(using: TestCloudMailbox(), initiatorRole: .mac)
        let defaults = setup.cloudPreferences
        let settings = MCPSettings(defaults: defaults)
        settings.update { $0.enabled = true; $0.common = [.guestInput, .guestGet] }
        let inputs = MacGuestReception(preferences: defaults), outputs = OutgoingGuests(preferences: defaults)
        defer {
            for entry in inputs.entries { inputs.remove(entry) }
            for guest in outputs.sessions { guest.model.stop() }
        }
        try await withLoopbackDevices([setup]) {
            let container = try XCTUnwrap(setup.transport.webView.superview)
            let local = MCPCommonOperations(setup: setup, workspace: TerminalWorkspace(model: setup),
                                            reception: inputs, guests: outputs) { presentation in
                switch presentation {
                case .host(let method):
                    if let entry = inputs.pending(method) { container.addSubview(entry.model.transport.webView) }
                case .join(let guest): container.addSubview(guest.model.transport.webView)
                case .pairing: XCTFail("Unexpected registration")
                }
            }
            let service = MacMCPService(connections: OutgoingConnections(setup: setup, localDiscovery: nil),
                                        settings: settings, local: local) { _ in true }
            let session = MCPAuthorization()
            func call(_ tool: MCPTool, _ args: [String:String]) async throws -> [String:String] {
                let result = try await service.call(tool, args, session: session)
                let bytes = Data(try XCTUnwrap(result.first?["text"] as? String).utf8)
                return try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String:String])
            }
            let offer = try await call(.guestGet, ["kind":"offer"])
            let reply = try await call(.guestInput, ["kind":"offer", "value":try XCTUnwrap(offer["code"])])
            let host = try XCTUnwrap(inputs.pending(.manual))
            let guest = try XCTUnwrap(outputs.sessions.first)
            let answerArgs = ["kind":"answer", "session_id":try XCTUnwrap(reply["session_id"])]
            XCTAssertEqual(host.model.phase, .hostApproval)
            do { _ = try await call(.guestGet, answerArgs); XCTFail("Released an unapproved guest answer") } catch {}
            await host.model.approve(stunURL: nil)
            let answer = try await call(.guestGet, answerArgs)
            _ = try await call(.guestInput, ["kind":"answer", "session_id":try XCTUnwrap(offer["session_id"]),
                                             "value":try XCTUnwrap(answer["code"])])
            XCTAssertEqual(guest.phase, .viewerApproval)
            XCTAssertEqual(guest.model.comparisonCode, host.model.comparisonCode)
        }
    }

    func testMCPUploadsBuildAndControlsSelectedRemoteTerminal() async throws {
        let (setup, host) = try devices(using: TestCloudMailbox(sharesAppleAccount: true), initiatorRole: .mac)
        let peer = host.ownFingerprint
        setup.personalDevices = [PersonalDevice(id: peer, name: "Office Mac", kind: .mac)]
        let connections = OutgoingConnections(setup: setup, localDiscovery: nil)
        let settings = MCPSettings(defaults: setup.cloudPreferences)
        let registration = try XCTUnwrap(setup.mcpRegistration(for: peer))
        let service = MacMCPService(connections: connections, settings: settings) { _ in true }
        let mcpSession = MCPAuthorization()
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let inbox = directory.appendingPathComponent("inbox")
        try fm.createDirectory(at: inbox, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: directory) }
        let marker = "build-" + UUID().uuidString
        try Data(marker.utf8).write(to: directory.appendingPathComponent("artifact.txt"))
        let export = try MacSharedFolderGrant(url: directory, access: .readOnly)
        settings.update {
            $0.enabled = true
            $0.exportFolder = export
            $0.common.insert(.connect)
            $0.devices[registration.uuidString] = [.upload, .terminalInput, .terminalView]
        }
        try host.setSharedFolder(inbox, access: .readWrite, for: setup.ownFingerprint)
        host.setReceiverTerminalEnabled(true, for: setup.ownFingerprint)
        host.setReceiverTerminalInputAllowed(true, for: setup.ownFingerprint)
        let workspace = TerminalWorkspace(model: host)
        defer { workspace.closeAll() }
        let terminal = try XCTUnwrap(workspace.createLocalTerminalForPeer(in: inbox,
            environment: ["SHELL": "/bin/sh", "PATH": "/bin:/usr/bin"]))
        try await withLoopbackDevices([setup, host]) {
            host.enableAutomaticCloudListening()
            defer { host.stopCloudListening() }
            let connect = Task { try await service.call(.connect, ["peer_id":peer], session: mcpSession) }
            try await waitUntil { connections.link(for: peer) != nil }
            let link = try XCTUnwrap(connections.link(for: peer))
            let container = try XCTUnwrap(setup.transport.webView.superview)
            container.addSubview(link.model.transport.webView)
            try await waitUntil({ link.model.remoteTerminalInputAllowed && !link.model.files.sharedFolders.isEmpty },
                                timeout: .seconds(25))
            _ = try await connect.value
            XCTAssertFalse(settings.config.permits(.upload, on: registration))
            settings.setEnabled(true, for: registration)
            let root = try XCTUnwrap(link.model.files.sharedFolders.first)
            _ = try await service.call(.upload, ["peer_id": peer, "source": "artifact.txt",
                "folder_id": root.grant.uuidString, "path": "delivered.txt"], session: mcpSession)
            XCTAssertEqual(try String(contentsOf: inbox.appendingPathComponent("delivered.txt"), encoding: .utf8), marker)
            _ = try await service.call(.input, ["peer_id": peer, "tab_id": terminal.uuidString,
                "text": "cat delivered.txt | tee observed.txt", "submit": true], session: mcpSession)
            try await waitUntil { (try? String(contentsOf: inbox.appendingPathComponent("observed.txt"), encoding: .utf8)) == marker }
            let result = try await service.call(.read, ["peer_id": peer, "tab_id": terminal.uuidString], session: mcpSession)
            XCTAssertTrue((result.first?["text"] as? String)?.contains(marker) == true)
            await connections.disconnect(peer)
            await host.reset()
        }
    }

    private func runCLI(_ arguments: [String], socket path: String) async throws -> (status: Int32, output: String, error: String) {
        let executable = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/jika")
        return try await Task.detached {
            let process = Process()
            process.executableURL = executable
            process.arguments = arguments
            process.environment = ["JIKA_MCP_SOCKET": path]
            let output = Pipe(), error = Pipe()
            process.standardOutput = output
            process.standardError = error
            try process.run()
            process.waitUntilExit()
            return (process.terminationStatus, String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self),
                    String(decoding: error.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
        }.value
    }

    func testBundledCLISendRequiresApprovalForEachFile() async throws {
        let store = TestCloudMailbox(sharesAppleAccount: true)
        let (setup, host) = try devices(using: store, initiatorRole: .mac)
        let (secondKey, preferences) = try device()
        let second = SessionModel(role: .mac, identityProvider: { secondKey }, cloudStore: store,
                                  cloudPollInterval: .milliseconds(25), cloudPreferences: preferences)
        try setup.savePairingCode(second.ownCode)
        try second.savePairingCode(setup.ownCode)
        let peer = host.ownFingerprint
        setup.personalDevices = [PersonalDevice(id: peer, name: "Office Mac", kind: .mac),
                                 PersonalDevice(id: second.ownFingerprint, name: "Studio Mac", kind: .mac)]
        let connections = OutgoingConnections(setup: setup, localDiscovery: nil)
        let settings = MCPSettings(defaults: setup.cloudPreferences)
        XCTAssertFalse(settings.config.enabled)
        let work = URL(fileURLWithPath: "/tmp/jika-send-" + UUID().uuidString)
        let inbox = work.appendingPathComponent("inbox")
        let file = work.appendingPathComponent("build.zip")
        let delivered = inbox.appendingPathComponent(file.lastPathComponent)
        let fm = FileManager.default
        try fm.createDirectory(at: inbox, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }
        let bytes = Data([9, 7, 5])
        try bytes.write(to: file)
        try host.setSharedFolder(inbox, access: .readWrite, for: setup.ownFingerprint)
        var prompts: [CommandApprovalRequest] = []
        let service = MacMCPService(connections: connections, settings: settings) { request in
            prompts.append(request)
            if prompts.count == 2 {
                // Replace the path after the CLI opened it. The approved descriptor still refers to the original file.
                try Data([0]).write(to: file, options: .atomic)
                return true
            }
            return false
        }
        let path = work.appendingPathComponent("command.sock").path
        let listener = MCPListener(service: service, path: path)
        try listener.start()
        defer { listener.stop() }
        try await withLoopbackDevices([setup, host, second]) {
            let offline = try await runCLI(["list"], socket: path)
            XCTAssertEqual(offline.status, 0, offline.error)
            let offlineRows = offline.output.split(separator: "\n").dropFirst()
            for (id, name) in [(peer, "Office Mac"), (second.ownFingerprint, "Studio Mac")] {
                XCTAssertTrue(offlineRows.contains { $0.hasPrefix("disconnected") && $0.contains(id) && $0.hasSuffix(name) }, offline.output)
            }
            let noTarget = try await runCLI(["send", file.path], socket: path)
            XCTAssertNotEqual(noTarget.status, 0)
            XCTAssertTrue(noTarget.error.contains("No destination is connected"), noTarget.error)
            XCTAssertTrue(prompts.isEmpty)
            host.enableAutomaticCloudListening()
            second.enableAutomaticCloudListening()
            defer { host.stopCloudListening(); second.stopCloudListening() }
            let container = try XCTUnwrap(setup.transport.webView.superview)
            let link = try XCTUnwrap(connections.connect(to: peer))
            container.addSubview(link.model.transport.webView)
            try await waitUntil({ link.model.files.access == .readWrite }, timeout: .seconds(25))
            let name = try XCTUnwrap(MCPPeer.all(in: connections).first(where: { $0.id == peer })).name
            let denied = try await runCLI(["send", file.path, "--to", name], socket: path)
            XCTAssertNotEqual(denied.status, 0)
            XCTAssertFalse(fm.fileExists(atPath: delivered.path))
            let accepted = try await runCLI(["send", file.path], socket: path)
            XCTAssertEqual(accepted.status, 0, accepted.error)
            XCTAssertEqual(try Data(contentsOf: delivered), bytes)
            let secondLink = try XCTUnwrap(connections.connect(to: second.ownFingerprint))
            container.addSubview(secondLink.model.transport.webView)
            try await waitUntil({ secondLink.model.phase == .connected }, timeout: .seconds(25))
            let connected = try await runCLI(["list"], socket: path)
            XCTAssertEqual(connected.status, 0, connected.error)
            let rows = connected.output.split(separator: "\n").dropFirst()
            XCTAssertEqual(rows.count, 2)
            for id in [peer, second.ownFingerprint] {
                XCTAssertTrue(rows.contains { $0.hasPrefix("connected ") && $0.contains("outgoing") && $0.contains(id) }, connected.output)
            }
            let ambiguous = try await runCLI(["send", file.path], socket: path)
            XCTAssertNotEqual(ambiguous.status, 0)
            XCTAssertTrue(ambiguous.output.isEmpty)
            XCTAssertTrue(ambiguous.error.contains("--to"))
            XCTAssertTrue(ambiguous.error.contains(peer) && ambiguous.error.contains(second.ownFingerprint), ambiguous.error)
            XCTAssertEqual(prompts.count, 2)
            let deniedAgain = try await runCLI(["send", file.path, "--to", peer], socket: path)
            XCTAssertNotEqual(deniedAgain.status, 0)
            XCTAssertEqual(prompts.count, 3)
            XCTAssertTrue(prompts.allSatisfy { $0.details.contains(file.lastPathComponent) && $0.details.contains(name) })
            await connections.disconnect(peer)
            await connections.disconnect(second.ownFingerprint)
            await host.reset()
            await second.reset()
        }
    }

    func testBundledCLIReturnsWorkToControllingMacOverIncomingConnection() async throws {
        let (viewer, host) = try devices(using: TestCloudMailbox(sharesAppleAccount: true), initiatorRole: .mac)
        let fm = FileManager.default
        let work = URL(fileURLWithPath: "/tmp/jika-return-" + UUID().uuidString)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }
        let source = work.appendingPathComponent("成果物.zip")
        let destination = work.appendingPathComponent("saved.zip")
        let bytes = Data((0..<(FileTransferSession.chunkSize * 20 + 3)).map { UInt8(truncatingIfNeeded: $0) })
        try bytes.write(to: source)
        let connections = OutgoingConnections(setup: host, localDiscovery: nil)
        let service = MacMCPService(connections: connections, settings: MCPSettings(defaults: host.cloudPreferences)) { _ in true }
        let socket = work.appendingPathComponent("command.sock").path
        let listener = MCPListener(service: service, path: socket)
        try listener.start()
        defer { listener.stop() }
        try await withLoopbackDevices([viewer, host]) {
            host.enableAutomaticCloudListening()
            defer { host.stopCloudListening() }
            viewer.connectUsingCloud()
            try await waitUntil({ host.files.fileReturns.supported }, timeout: .seconds(25))
            XCTAssertTrue(connections.links.isEmpty)
            XCTAssertTrue(viewer.files.sharedFolders.isEmpty)
            let list = try await runCLI(["list"], socket: socket)
            XCTAssertEqual(list.status, 0, list.error)
            XCTAssertTrue(list.output.contains("incoming") && list.output.contains("return") && list.output.contains(viewer.ownFingerprint), list.output)
            viewer.files.fileReturns.chooseDestination = { _, _, _ in nil }
            let decline = try await runCLI(["send", source.path], socket: socket)
            XCTAssertNotEqual(decline.status, 0)
            XCTAssertFalse(fm.fileExists(atPath: destination.path))
            viewer.files.fileReturns.chooseDestination = { name, size, _ in
                XCTAssertEqual(name, source.lastPathComponent)
                XCTAssertEqual(size, Int64(bytes.count))
                return destination
            }
            let sent = try await runCLI(["send", source.path], socket: socket)
            XCTAssertEqual(sent.status, 0, sent.error)
            XCTAssertEqual(try Data(contentsOf: destination), bytes)
            XCTAssertTrue(connections.links.isEmpty)
            // Explicit targeting, empty files and saving over a receiver-selected file.
            try Data().write(to: source)
            viewer.files.fileReturns.chooseDestination = { _, _, _ in destination }
            let empty = try await runCLI(["send", source.path, "--to", viewer.ownFingerprint], socket: socket)
            XCTAssertEqual(empty.status, 0, empty.error)
            XCTAssertEqual(try Data(contentsOf: destination), Data())
            // Closing the CLI while a destination is being chosen must dismiss the offer.
            var choosing = false
            viewer.files.fileReturns.chooseDestination = { _, _, _ in
                choosing = true
                defer { choosing = false }
                try? await Task.sleep(for: .seconds(30))
                return destination
            }
            let handle = try FileHandle(forReadingFrom: source)
            defer { try? handle.close() }
            let interrupted = Task { try await service.sendOnce(file: handle, target: nil, folder: nil) }
            try await waitUntil { choosing }
            interrupted.cancel()
            if case .success = await interrupted.result { XCTFail("Cancelled return reported success") }
            try await waitUntil { !choosing && viewer.files.fileReturns.receivingID == nil }
            await viewer.reset()
            await host.reset()
        }
    }

    func testControllingMacOpensEachRequestInItsOwnWindowUpToTen() async throws {
        let (viewer, host) = try devices(using: TestCloudMailbox(), initiatorRole: .mac)
        let peer = viewer.ownFingerprint
        let work = URL(fileURLWithPath: "/tmp/jika-windows-" + UUID().uuidString)
        let shared = work.appendingPathComponent("Shared", isDirectory: true)
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        try host.setSharedFolders([try MacSharedFolderGrant(url: shared, access: .readOnly)], for: peer)
        let socket = work.appendingPathComponent("cli.sock").path
        let service = MacMCPService(connections: OutgoingConnections(setup: host, localDiscovery: nil),
                                    settings: MCPSettings(defaults: host.cloudPreferences)) { _ in true }
        let listener = MCPListener(service: service, path: socket)
        try listener.start()
        defer { listener.stop() }
        // As in the app, the window opens while the request is being delivered.
        let presenter = MacPeerPresenter()
        let observer = NotificationCenter.default.publisher(for: PeerPresentationRequest.received).sink { notification in
            guard let request = notification.object as? PeerPresentationRequest, request.model === viewer, !request.claimed else { return }
            presenter.present(request)
        }
        defer {
            observer.cancel()
            presenter.windows.forEach { $0.close() }
        }
        @MainActor func previewName(_ window: NSWindow) -> String? {
            @MainActor func preview(in view: NSView) -> QLPreviewView? {
                if let item = view as? QLPreviewView { return item }
                return view.subviews.lazy.compactMap { preview(in: $0) }.first
            }
            return window.contentView.flatMap(preview(in:))?.previewItem?.previewItemURL?.lastPathComponent
        }
        try await withLoopbackDevices([viewer, host]) {
            host.enableAutomaticCloudListening()
            defer { host.stopCloudListening() }
            viewer.connectUsingCloud()
            try await waitUntil({ host.files.supportsOfferedPreviews && viewer.files.sharedFolders.count == 1 }, timeout: .seconds(25))
            let registration = try XCTUnwrap(viewer.browserDataStoreIdentifier)
            viewer.cloudPreferences.set("allow", forKey: PeerPresentationPolicy.key(for: registration, browser: false))

            // Opening automatically used to start the download before the request was recorded.
            for index in 0..<10 {
                let file = work.appendingPathComponent("file-\(index).txt")
                try Data("file \(index)".utf8).write(to: file)
                let result = try await runCLI(["open", file.path], socket: socket)
                XCTAssertEqual(result.status, 0, "file \(index): \(result.error)")
                XCTAssertEqual(presenter.windows.count, index + 1, "Earlier windows stay open")
                try await waitUntil { presenter.windows.last.flatMap(previewName) == file.lastPathComponent }
            }
            let oldest = try XCTUnwrap(presenter.windows.first)
            let eleventh = work.appendingPathComponent("file-10.txt")
            try Data("file 10".utf8).write(to: eleventh)
            let result = try await runCLI(["open", eleventh.path], socket: socket)
            XCTAssertEqual(result.status, 0, result.error)
            XCTAssertEqual(presenter.windows.count, MacPeerPresenter.maximumWindows)
            XCTAssertFalse(oldest.isVisible, "The oldest window closes to make room")
            XCTAssertFalse(presenter.windows.contains { $0 === oldest })
            try await waitUntil { presenter.windows.last.flatMap(previewName) == eleventh.lastPathComponent }
            XCTAssertEqual(presenter.windows.compactMap(previewName), (1...10).map { "file-\($0).txt" })
            presenter.windows.forEach { $0.close() }
            XCTAssertTrue(presenter.windows.isEmpty)

            // Requests that arrive together download one after another, each into its own window.
            for name in ["a.txt", "b.txt"] { try Data(name.utf8).write(to: shared.appendingPathComponent(name)) }
            let first = try host.files.presentationForFile(shared.appendingPathComponent("a.txt").path)
            let second = try host.files.presentationForFile(shared.appendingPathComponent("b.txt").path)
            async let firstID = host.files.requestPresentation(first)
            async let secondID = host.files.requestPresentation(second)
            let ids = try await [firstID, secondID]
            try await waitUntil { ids.allSatisfy { host.files.presentations[$0] == .opened } }
            XCTAssertEqual(presenter.windows.count, 2)
            // The preview reports `.opened` from SwiftUI's onAppear, a pass before AppKit puts it in the window.
            try await waitUntil { Set(presenter.windows.compactMap(previewName)) == ["a.txt", "b.txt"] }
            presenter.windows.forEach { $0.close() }
            await viewer.reset()
            await host.reset()
        }
    }

    func testBundledCLIOpensTemporaryFilesAndBrowserOnControllingDevice() async throws {
        let (viewer, host) = try devices(using: TestCloudMailbox(), initiatorRole: .mac)
        let peer = viewer.ownFingerprint
        let work = URL(fileURLWithPath: "/tmp/jika-open-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: work) }
        let socket = work.appendingPathComponent("cli.sock").path
        let service = MacMCPService(connections: OutgoingConnections(setup: host, localDiscovery: nil),
                                    settings: MCPSettings(defaults: host.cloudPreferences)) { _ in true }
        let listener = MCPListener(service: service, path: socket)
        try listener.start()
        defer { listener.stop() }
        var requests: [PeerPresentationRequest] = []
        let observer = NotificationCenter.default.publisher(for: PeerPresentationRequest.received).sink { notification in
            guard let request = notification.object as? PeerPresentationRequest, request.model === viewer else { return }
            request.claimed = true
            requests.append(request)
        }
        defer { observer.cancel() }
        try await withLoopbackDevices([viewer, host]) {
            host.enableAutomaticCloudListening()
            defer { host.stopCloudListening() }
            host.setBrowserAllowed(true, for: peer)
            viewer.connectUsingCloud()
            try await waitUntil({ host.files.supportsOfferedPreviews && viewer.browser.allowed }, timeout: .seconds(25))
            XCTAssertTrue(viewer.files.sharedFolders.isEmpty)
            for name in ["写真.jpg", "page.html"] {
                let file = work.appendingPathComponent(name)
                let bytes: Data
                if name.hasSuffix(".jpg") {
                    let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2,
                        bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
                    bytes = try XCTUnwrap(bitmap.representation(using: .jpeg, properties: [:]))
                } else { bytes = Data("<!doctype html><title>Build report</title><h1>Ready</h1>".utf8) }
                try bytes.write(to: file)
                let opening = Task { try await runCLI(["open", file.path], socket: socket) }
                try await waitUntil { requests.count == 1 }
                let request = requests.removeFirst()
                XCTAssertEqual(request.content, .offeredFile(name: name, size: Int64(bytes.count)))
                var copy: PresentationFileCopy? = try await request.temporaryPreview()
                let url = try XCTUnwrap(copy?.url)
                XCTAssertEqual(try Data(contentsOf: url), bytes)
                request.report(.opened)
                let result = try await opening.value
                XCTAssertEqual(result.status, 0, result.error)
                copy = nil
                XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
            }
            // Exercise the shipped Quick Look window, including dismissal and cleanup.
            let registration = try XCTUnwrap(viewer.browserDataStoreIdentifier)
            viewer.cloudPreferences.set("allow", forKey: PeerPresentationPolicy.key(for: registration, browser: false))
            let presenter = MacPeerPresenter()
            let showing = Task { try await runCLI(["open", work.appendingPathComponent("page.html").path], socket: socket) }
            try await waitUntil { requests.count == 1 }
            presenter.present(requests.removeFirst())
            let shown = try await showing.value
            XCTAssertEqual(shown.status, 0, shown.error)
            let window = try XCTUnwrap(NSApp.windows.first { $0.delegate === presenter })
            @MainActor func preview(in view: NSView) -> QLPreviewView? {
                if let item = view as? QLPreviewView { return item }
                return view.subviews.lazy.compactMap { preview(in: $0) }.first
            }
            // The preview reports `.opened` from SwiftUI's onAppear, a pass before AppKit puts it in the window.
            try await waitUntil { window.contentView.flatMap(preview(in:))?.previewItem != nil }
            let url = try XCTUnwrap(preview(in: XCTUnwrap(window.contentView))?.previewItem?.previewItemURL ?? nil)
            XCTAssertEqual(url.lastPathComponent, "page.html")
            window.close()
            try await waitUntil { !FileManager.default.fileExists(atPath: url.path) }
            let address = "https://localhost:2345/test?q=one#two"
            let browsing = Task { try await runCLI(["browser", address, "--to", peer], socket: socket) }
            try await waitUntil { requests.count == 1 }
            XCTAssertEqual(requests.first?.content, .browser(address))
            requests.removeFirst().report(.opened)
            let result = try await browsing.value
            XCTAssertEqual(result.status, 0, result.error)
            viewer.cloudPreferences.set("deny", forKey: PeerPresentationPolicy.key(for: registration, browser: false))
            let denied = try await runCLI(["open", work.appendingPathComponent("page.html").path], socket: socket)
            XCTAssertNotEqual(denied.status, 0)
            let invalid = try await runCLI(["browser", "file:///tmp/file"], socket: socket)
            XCTAssertNotEqual(invalid.status, 0)
            XCTAssertTrue(requests.isEmpty)
            await viewer.reset()
            await host.reset()
        }
    }

    func testMCPDisplaysBrowserAndFileOnIncomingPhone() async throws {
        let (phone, host) = try devices(using: TestCloudMailbox())
        let peer = phone.ownFingerprint
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let image = directory.appendingPathComponent("preview.png")
        let bytes = Data([1, 2, 3, 4])
        try bytes.write(to: image)
        let grant = try MacSharedFolderGrant(url: directory, access: .readOnly)
        try host.setSharedFolders([grant], for: peer)
        host.setBrowserAllowed(true, for: peer)
        let (_, defaults) = try device()
        let settings = MCPSettings(defaults: defaults)
        settings.update { $0.enabled = true; $0.common.insert(.peers) }
        host.personalDevices = [PersonalDevice(id: peer, name: "Phone", kind: .phone)]
        var approvals = 0
        let service = MacMCPService(connections: OutgoingConnections(setup: host, localDiscovery: nil), settings: settings) { _ in
            approvals += 1
            return true
        }
        let mcpSession = MCPAuthorization()
        var requests: [PeerPresentationRequest] = []
        let observer = NotificationCenter.default.publisher(for: PeerPresentationRequest.received).sink { notification in
            guard let request = notification.object as? PeerPresentationRequest, request.model === phone else { return }
            request.claimed = true
            requests.append(request)
        }
        defer { observer.cancel() }
        try await withLoopbackDevices([phone, host]) {
            host.enableAutomaticCloudListening()
            defer { host.stopCloudListening() }
            phone.connectUsingCloud()
            try await waitUntil({ host.files.canRequestPresentation && phone.browser.allowed && !phone.files.sharedFolders.isEmpty },
                                timeout: .seconds(25))
            let address = "https://example.com/demo"
            func expectDisabled(_ tool: MCPTool, _ arguments: [String: Any]) async {
                do {
                    _ = try await service.call(tool, arguments, session: mcpSession)
                    XCTFail("Disabled presentation tool succeeded")
                } catch { XCTAssertEqual(error.localizedDescription, L("command.revoked")) }
            }
            @MainActor func advertised() -> Set<String> { Set(service.tools.compactMap { $0["name"] as? String }) }
            await expectDisabled(.presentURL, ["peer_id": peer, "url": address])
            XCTAssertEqual(advertised(), ["list_peers"])
            settings.update { $0.allowViewerBrowser = true }
            XCTAssertEqual(advertised(), ["list_peers", "show_browser", "presentation_status"])
            await expectDisabled(.presentFile, ["peer_id": peer, "path": image.path])
            let rows = try await service.call(.peers, [:], session: mcpSession)
            let data = Data(try XCTUnwrap(rows.first?["text"] as? String).utf8)
            let devices = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
            XCTAssertEqual(devices.first?["peer_id"] as? String, peer)
            XCTAssertEqual(devices.first?["incoming"] as? Bool, true)
            XCTAssertEqual(devices.first?["outgoing"] as? Bool, false)
            XCTAssertEqual(Set(devices.first?["enabled_tools"] as? [String] ?? []), ["show_browser", "presentation_status"])
            XCTAssertTrue(MCPPeer.pairedMacs(in: service.connections).isEmpty)
            let listing = service.sendDeviceList()
            XCTAssertTrue(listing.contains("incoming") && listing.contains(peer), listing)
            XCTAssertFalse(host.files.fileReturns.supported)
            _ = try await service.call(.presentURL, ["peer_id": peer, "url": address], session: mcpSession)
            try await waitUntil { requests.count == 1 }
            XCTAssertEqual(requests[0].content, .browser(address))
            requests[0].report(.declined)
            try await waitUntil { host.files.presentations[requests[0].id] == .declined }

            settings.update { $0.allowViewerBrowser = false; $0.allowViewerFile = true }
            XCTAssertEqual(advertised(), ["list_peers", "show_file", "presentation_status"])
            await expectDisabled(.presentURL, ["peer_id": peer, "url": address])
            _ = try await service.call(.presentFile, ["peer_id": peer, "path": image.path], session: mcpSession)
            try await waitUntil { requests.count == 2 }
            guard case let .preview(token, path) = requests[1].content else { return XCTFail("Expected a preview") }
            let copy = directory.appendingPathComponent("received")
            try await phone.files.download(path, to: copy, folder: token)
            XCTAssertEqual(try Data(contentsOf: copy), bytes)
            requests[1].report(.opened)
            try await waitUntil { host.files.presentations[requests[1].id] == .opened }
            let result = try await service.call(.status, ["peer_id": peer, "request_id": requests[1].id.uuidString], session: mcpSession)
            XCTAssertTrue((result.first?["text"] as? String)?.contains("opened") == true)
            do {
                _ = try await service.call(.presentFile, ["peer_id": peer, "path": "/outside.png"], session: mcpSession)
                XCTFail("Unshared file accepted")
            } catch {}
            settings.update { $0.allowViewerBrowser = true }
            let viewerRegistration = try XCTUnwrap(phone.browserDataStoreIdentifier)
            phone.cloudPreferences.set("deny", forKey: PeerPresentationPolicy.key(for: viewerRegistration, browser: true))
            let denied = try await service.call(.presentURL, ["peer_id": peer, "url": address], session: mcpSession)
            let payload = Data(try XCTUnwrap(denied.first?["text"] as? String).utf8)
            let resultID = try XCTUnwrap((JSONSerialization.jsonObject(with: payload) as? [String: String])?["request_id"])
            let deniedRequest = try XCTUnwrap(UUID(uuidString: resultID))
            try await waitUntil { host.files.presentations[deniedRequest] == .declined }
            XCTAssertEqual(requests.count, 2)
            XCTAssertEqual(approvals, 1)
            await phone.reset()
            await host.reset()
        }
    }

    func testMacTransfersFilesOverRegisteredConnection() async throws {
        try await exerciseFileTransfer(as: .mac)
    }

    func testLargeFileUsesBoundedChunkWindowsOverADelayedLink() async throws {
        let (client, host) = try devices(using: TestCloudMailbox(), initiatorRole: .mac)
        let fm = FileManager.default
        let fixture = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = fixture.appendingPathComponent("shared")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: fixture) }
        let source = fixture.appendingPathComponent("source")
        var bytes = Data()
        for index in 0..<1024 {
            var chunk = Data(repeating: UInt8(truncatingIfNeeded: index), count: FileTransferSession.chunkSize)
            chunk[0] = UInt8(index >> 8)
            bytes.append(chunk)
        }
        bytes.append(contentsOf: [0x80, 0x00, 0xFF])
        try bytes.write(to: source)

        try await withLoopbackDevices([client, host]) {
            host.enableAutomaticCloudListening()
            defer { host.stopCloudListening() }
            client.connectUsingCloud()
            try await waitUntil { client.phase == .connected && host.phase == .connected }
            try host.setSharedFolder(folder, access: .readWrite, for: client.ownFingerprint)
            try await waitUntil { client.files.access == .readWrite }
            let serve = host.transport.onFileTransferFrame
            let receive = client.transport.onFileTransferFrame
            defer {
                host.transport.onFileTransferFrame = serve
                client.transport.onFileTransferFrame = receive
            }
            var outstanding = Set<UUID>()
            var peak = 0
            host.transport.onFileTransferFrame = { frame in
                if case let .request(_, _, id, request) = frame {
                    switch request {
                    case .read, .write:
                        outstanding.insert(id)
                        peak = max(peak, outstanding.count)
                    default: break
                    }
                }
                serve?(frame)
            }
            client.transport.onFileTransferFrame = { frame in
                guard case let .response(id, _) = frame, outstanding.contains(id) else { receive?(frame); return }
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(15))
                    outstanding.remove(id)
                    receive?(frame)
                }
            }
            var measurements = [String]()
            let name = "payload.bin"
            let output = fixture.appendingPathComponent("downloaded")
            for upload in [true, false] {
                peak = 0
                let start = ContinuousClock.now
                if upload {
                    try await client.files.upload(source, to: [name])
                } else {
                    try await client.files.download([name], to: output)
                }
                measurements.append("\(upload ? "upload" : "download") \(start.duration(to: .now)), peak \(peak)")
                XCTAssertTrue(outstanding.isEmpty)
                XCTAssertGreaterThan(peak, 1)
                XCTAssertLessThanOrEqual(peak, FileTransferSession.maximumChunkWindow)
                XCTAssertEqual(try Data(contentsOf: upload ? folder.appendingPathComponent(name) : output), bytes)
            }
            let attachment = XCTAttachment(string: measurements.joined(separator: "\n"))
            attachment.name = "File transfer timings, 32 MiB + 3 bytes, 15 ms response delay"
            attachment.lifetime = .keepAlways
            add(attachment)
            await client.reset()
            await host.reset()
        }
    }

    func testMultipleSharedFoldersRouteTransfersAndHomeLinks() async throws {
        let (client, host) = try devices(using: TestCloudMailbox(), initiatorRole: .mac)
        let fm = FileManager.default
        let fixture = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let temp = fixture.appendingPathComponent("Temporary", isDirectory: true)
        let cache = try fm.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let work = cache.appendingPathComponent("JIKA-Share-\(UUID().uuidString)", isDirectory: true)
        let nested = work.appendingPathComponent("nested", isDirectory: true)
        try fm.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: fixture) }
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }
        let alias = fixture.appendingPathComponent("Alias", isDirectory: true)
        try fm.createSymbolicLink(at: alias, withDestinationURL: temp)
        let workGrant = try MacSharedFolderGrant(url: work, access: .readWrite)
        let tempGrant = try MacSharedFolderGrant(url: alias, access: .readWrite)
        let nestedGrant = try MacSharedFolderGrant(url: nested, access: .readWrite)
        let filename = "same name.txt"
        try Data([1]).write(to: work.appendingPathComponent(filename))
        try Data([2]).write(to: temp.appendingPathComponent(filename))
        try Data([3]).write(to: nested.appendingPathComponent(filename))
        try host.setSharedFolders([workGrant, tempGrant, nestedGrant], for: client.ownFingerprint)
        host.setReceiverTerminalEnabled(true, for: client.ownFingerprint)

        try await withLoopbackDevices([client, host]) {
            host.enableAutomaticCloudListening()
            defer { host.stopCloudListening() }
            client.connectUsingCloud()
            try await waitUntil({
                client.phase == .connected && host.phase == .connected &&
                client.remoteTerminalAllowed && client.files.sharedFolders.count == 3 && client.files.terminalHome != nil
            }, timeout: .seconds(25))
            let roots = client.files.sharedFolders
            XCTAssertEqual(Set(roots.map(\.grant)).count, 3)
            let home = try XCTUnwrap(client.files.terminalHome)
            let workPath = try XCTUnwrap(workGrant.selectedPath)
            let tempPath = try XCTUnwrap(tempGrant.selectedPath)
            let relative = try XCTUnwrap(FileTransferSession.relativeTerminalPath(workPath, in: home)).joined(separator: "/")
            let link = try XCTUnwrap(client.files.terminalLocation(for: "~/" + relative + "/nested/" + filename))
            XCTAssertEqual(link.grant, roots[2].grant)
            let listing = try await client.files.list(opening: link)
            XCTAssertEqual(listing.revealedFile, filename)
            XCTAssertEqual(client.files.terminalLocation(for: tempPath + "/" + filename)?.grant, roots[1].grant)
            XCTAssertNil(client.files.terminalLocation(for: "~/" + relative + "-unauthorized/" + filename))
            XCTAssertNil(client.files.terminalLocation(for: "~/" + relative + "/../" + filename))

            for (index, root) in roots.enumerated() {
                let output = fixture.appendingPathComponent("download-\(index)")
                try await client.files.download([filename], to: output, folder: root.grant)
                XCTAssertEqual(try Data(contentsOf: output), Data([UInt8(index + 1)]))
            }
            let source = fixture.appendingPathComponent("download-0")
            try await client.files.upload(source, to: ["uploaded.txt"], folder: roots[1].grant)
            XCTAssertEqual(try Data(contentsOf: temp.appendingPathComponent("uploaded.txt")), Data([1]))
            XCTAssertFalse(fm.fileExists(atPath: work.appendingPathComponent("uploaded.txt").path))

            // A duplicate in a Finder selection must preserve the original and allow later files to finish.
            let batch = ["download-0", "download-1", "download-0", "download-2"].map { fixture.appendingPathComponent($0) }
            var started: [String] = []
            var completed = 0
            let failures = try await client.files.uploadFiles(batch, to: [], folder: roots[1].grant) { index, name in
                XCTAssertEqual(index, started.count)
                started.append(name)
            } didUpload: { completed += 1 }
            XCTAssertEqual(started, batch.map(\.lastPathComponent))
            XCTAssertEqual(completed, 3)
            XCTAssertEqual(failures.count, 1)
            XCTAssertTrue(failures.first?.contains("download-0") == true)
            for index in 0..<3 {
                XCTAssertEqual(try Data(contentsOf: temp.appendingPathComponent("download-\(index)")), Data([UInt8(index + 1)]))
            }

            try host.setSharedFolders([workGrant], for: client.ownFingerprint)
            try await waitUntil { client.files.sharedFolders.count == 1 }
            XCTAssertNil(client.files.terminalLocation(for: tempPath + "/" + filename))
            do {
                _ = try await client.files.list([], folder: roots[1].grant)
                XCTFail("Removed folder still accepted requests")
            } catch FileTransferError.unavailable {}
            await client.reset()
            await host.reset()
        }
    }

    func testEachMacsGatekeeperSettingCoversFilesFromThatDeviceInBothDirections() async throws {
        let (client, host) = try devices(using: TestCloudMailbox(), initiatorRole: .mac)
        let fm = FileManager.default
        let fixture = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let shared = fixture.appendingPathComponent("Shared", isDirectory: true)
        try fm.createDirectory(at: shared, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: fixture) }
        try Data("echo hi".utf8).write(to: shared.appendingPathComponent("tool.command"))
        try host.setSharedFolders([try MacSharedFolderGrant(url: shared, access: .readWrite)], for: client.ownFingerprint)
        let marked: @Sendable (URL) throws -> Bool = { url in
            try url.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil
        }
        XCTAssertFalse(try marked(shared.appendingPathComponent("tool.command")))
        // Each Mac keeps the setting for the other under its own pairing.
        let hostOnClient = try XCTUnwrap(client.mcpRegistration(for: host.ownFingerprint))
        let clientOnHost = try XCTUnwrap(host.mcpRegistration(for: client.ownFingerprint))
        XCTAssertTrue(GatekeeperCheck.enabled(for: hostOnClient, in: client.cloudPreferences))
        XCTAssertTrue(GatekeeperCheck.enabled(for: clientOnHost, in: host.cloudPreferences))

        try await withLoopbackDevices([client, host]) {
            host.enableAutomaticCloudListening()
            defer { host.stopCloudListening() }
            client.connectUsingCloud()
            try await waitUntil({
                client.phase == .connected && host.phase == .connected && client.files.sharedFolders.count == 1
            }, timeout: .seconds(25))
            let folder = try XCTUnwrap(client.files.sharedFolders.first).grant
            var round = 0
            func exchange() async throws -> (downloaded: Bool, uploaded: Bool) {
                round += 1
                let output = fixture.appendingPathComponent("download-\(round).command")
                try await client.files.download(["tool.command"], to: output, folder: folder)
                XCTAssertEqual(try Data(contentsOf: output), Data("echo hi".utf8))
                let source = fixture.appendingPathComponent("source-\(round).command")
                try Data("echo \(round)".utf8).write(to: source)
                XCTAssertFalse(try marked(source))
                try await client.files.upload(source, to: ["upload-\(round).command"], folder: folder)
                return (try marked(output), try marked(shared.appendingPathComponent("upload-\(round).command")))
            }

            var result = try await exchange()
            XCTAssertTrue(result.downloaded, "A download from the other Mac is checked by default")
            XCTAssertTrue(result.uploaded, "An upload from the other Mac is checked by default")

            // The connecting Mac turns it off for the host: only what it takes from the host loses the mark.
            client.cloudPreferences.set(false, forKey: GatekeeperCheck.key(for: hostOnClient))
            XCTAssertFalse(client.files.checksDownloadsWithGatekeeper)
            result = try await exchange()
            XCTAssertFalse(result.downloaded)
            XCTAssertTrue(result.uploaded, "The host's own setting still marks what reaches it")

            // The host turns it off for the client too, read for the next upload without reconnecting.
            host.cloudPreferences.set(false, forKey: GatekeeperCheck.key(for: clientOnHost))
            XCTAssertFalse(host.checksPeerFilesWithGatekeeper)
            result = try await exchange()
            XCTAssertFalse(result.downloaded)
            XCTAssertFalse(result.uploaded)

            client.cloudPreferences.removeObject(forKey: GatekeeperCheck.key(for: hostOnClient))
            result = try await exchange()
            XCTAssertTrue(result.downloaded, "Turning it back on applies to the next file")
            XCTAssertFalse(result.uploaded)
            await client.reset()
            await host.reset()
        }
    }

    func testMacImageDropRequiresPermissionAndInsertsTheUploadedPath() async throws {
        let (client, host) = try devices(using: TestCloudMailbox(), initiatorRole: .mac)
        let workspace = TerminalWorkspace(model: host)
        defer { workspace.closeAll() }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let image = directory.appendingPathComponent("Dropped image.png")
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 3, pixelsHigh: 2,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 32))
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: image)
        _ = try XCTUnwrap(workspace.createLocalTerminalForPeer(in: directory, environment: ["SHELL": "/bin/sh", "PATH": "/bin:/usr/bin"]))
        host.setReceiverTerminalEnabled(true, for: client.ownFingerprint)
        host.setReceiverTerminalInputAllowed(true, for: client.ownFingerprint)
        try await withLoopbackDevices([client, host]) {
            host.enableAutomaticCloudListening()
            defer { host.stopCloudListening() }
            client.connectUsingCloud()
            try await waitUntil({ client.terminalChannelReady && client.remoteTerminalInputAllowed }, timeout: .seconds(25))
            client.openTerminal(columns: 80, rows: 24)
            try await waitUntil { client.terminalState == .active }
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 400),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentViewController = NSHostingController(rootView: RemoteTerminalPane(model: client))
            window.orderFront(nil)
            defer { window.close() }
            let display = client.terminalDisplay
            try await waitUntil { display.canInsertImagePath }
            let web = try XCTUnwrap(display.desktopWebView)
            let pasteboard = NSPasteboard.withUniqueName()
            defer { pasteboard.releaseGlobally() }
            XCTAssertTrue(pasteboard.writeObjects([image as NSURL]))
            let drag = TerminalTestDrag(pasteboard: pasteboard)
            XCTAssertTrue(web.draggingEntered(drag).isEmpty)
            web.draggingExited(drag)

            host.setReceiverTerminalImagePasteAllowed(true, for: client.ownFingerprint)
            try await waitUntil { client.terminalImagePasteTarget(for: display) != nil }
            let cache = try MacTerminalClipboard.imageDirectory()
            let before = Set(try FileManager.default.contentsOfDirectory(atPath: cache.path))
            var input = Data()
            display.onInput = { input.append($0) }
            XCTAssertEqual(web.draggingEntered(drag), .copy)
            XCTAssertTrue(web.prepareForDragOperation(drag))
            XCTAssertTrue(web.performDragOperation(drag))
            try await waitUntil { !display.uploadingTerminalImage && !input.isEmpty }
            let newFiles = Set(try FileManager.default.contentsOfDirectory(atPath: cache.path)).subtracting(before)
            XCTAssertEqual(newFiles.count, 1)
            let uploaded = cache.appendingPathComponent(try XCTUnwrap(newFiles.first))
            defer { try? FileManager.default.removeItem(at: uploaded) }
            let uploadedImage = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: uploaded)))
            XCTAssertEqual(uploadedImage.pixelsWide, 3)
            XCTAssertEqual(uploadedImage.pixelsHigh, 2)
            let argument = String(decoding: input, as: UTF8.self)
                .replacingOccurrences(of: "\u{1b}[200~", with: "").replacingOccurrences(of: "\u{1b}[201~", with: "")
            XCTAssertEqual(argument, TerminalImagePath.shellArgument(uploaded.path))
            await client.reset()
            await host.reset()
        }
    }

    func testTerminalImagePermissionIsIndependentOfFileSharingAndRevocable() async throws {
        let (client, host) = try devices(using: TestCloudMailbox())
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: folder) }
        let png = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGNg+M8AAAICAQB7CYF4AAAAAElFTkSuQmCC"))
        let peer = client.ownFingerprint
        try await withLoopbackDevices([client, host]) {
            host.setReceiverTerminalEnabled(true, for: peer)
            host.setReceiverTerminalInputAllowed(true, for: peer)
            try host.setSharedFolder(folder, access: .readWrite, for: peer)
            host.enableAutomaticCloudListening()
            defer { host.stopCloudListening() }
            client.connectUsingCloud()
            try await waitUntil({ client.files.access == .readWrite && client.remoteTerminalInputAllowed }, timeout: .seconds(25))
            XCTAssertNil(client.files.terminalImageGrant)
            do {
                _ = try await client.files.uploadTerminalImage(png)
                XCTFail("General uploads must not authorize image paste")
            } catch FileTransferError.terminalImagesUnsupported {}
            host.clearSharedFolder(for: peer)
            host.setReceiverTerminalInputAllowed(false, for: peer)
            host.setReceiverTerminalImagePasteAllowed(true, for: peer)
            try await waitUntil { client.files.access == .off && !client.remoteTerminalInputAllowed }
            XCTAssertNil(client.files.terminalImageGrant)
            host.setReceiverTerminalInputAllowed(true, for: peer)
            try await waitUntil { client.files.supportsTerminalImages && client.remoteTerminalInputAllowed }
            XCTAssertNil(host.sharedFolder(for: peer))
            let grant = try XCTUnwrap(client.files.terminalImageGrant)
            let fileGrant = try XCTUnwrap(client.files.grant)
            XCTAssertNotEqual(fileGrant, grant)
            let previousHandler = client.transport.onFileTransferFrame
            var failures = Set<UUID>()
            client.transport.onFileTransferFrame = { frame in
                if case let .response(id, .failure) = frame { failures.insert(id) }
                previousHandler?(frame)
            }
            defer { client.transport.onFileTransferFrame = previousHandler }
            for (credential, request) in [(fileGrant, FileTransferRequest.openTerminalImage(size: Int64(png.count))),
                                          (grant, .list(path: [], offset: 0)), (grant, .openRead(path: ["sample"])),
                                          (grant, .openWrite(path: ["sample"], size: 1))] {
                let id = UUID()
                try await client.transport.sendFileFrame(.request(grant: credential, operation: UUID(), id: id, body: request))
                try await waitUntil { failures.contains(id) }
            }
            let cache = try MacTerminalClipboard.imageDirectory()
            let filesBefore = Set(try fm.contentsOfDirectory(atPath: cache.path))
            let revoke = client.files.$progress.compactMap { $0 }.first { $0.transferredBytes > 0 }.sink { _ in
                host.setReceiverTerminalImagePasteAllowed(false, for: peer)
            }
            do {
                _ = try await client.files.uploadTerminalImage(png + Data(repeating: 0, count: 3 * FileTransferSession.chunkSize))
                XCTFail("Revoked image upload returned a path")
            } catch {}
            revoke.cancel()
            try await waitUntil { !client.files.supportsTerminalImages && (try? Set(fm.contentsOfDirectory(atPath: cache.path))) == filesBefore }
            host.setReceiverTerminalImagePasteAllowed(true, for: peer)
            try await waitUntil { client.files.supportsTerminalImages }
            XCTAssertNotEqual(grant, client.files.terminalImageGrant)
            let path = try await client.files.uploadTerminalImage(png)
            let saved = URL(fileURLWithPath: path)
            defer { try? fm.removeItem(at: saved) }
            XCTAssertTrue(FileTransferSession.validTerminalImagePath(path))
            XCTAssertEqual(saved.deletingLastPathComponent().resolvingSymlinksInPath().path, cache.resolvingSymlinksInPath().path)
            XCTAssertEqual(try Data(contentsOf: saved), png)
            XCTAssertTrue(try fm.contentsOfDirectory(atPath: folder.path).isEmpty)
            await client.reset()
            await host.reset()
        }
    }

    func testConcurrentFileGrantsAreIsolatedAndRevocationStopsUpload() async throws {
        let store = TestCloudMailbox()
        let (phone, host) = try devices(using: store)
        let (identity, preferences) = try device()
        try identity.pair(with: host.ownCode)
        try host.savePairingCode(identity.pairingCode)
        let second = SessionModel(role: .mac, identityProvider: { identity }, cloudStore: store,
                                  cloudPollInterval: .milliseconds(25), cloudPreferences: preferences)
        let fm = FileManager.default
        let fixture = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let root = fixture.appendingPathComponent("Shared", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: fixture) }
        let source = fixture.appendingPathComponent("payload")
        try Data(repeating: 0xAB, count: 256 * 1024).write(to: source)
        host.enableConcurrentRegisteredReception()
        try await withLoopbackDevices([host, phone, second]) {
            let container = try XCTUnwrap(host.transport.webView.superview)
            host.enableAutomaticCloudListening()
            defer { host.stopCloudListening() }
            for client in [phone, second] {
                client.connectUsingCloud()
                try await waitUntil({
                    for child in host.incomingRegisteredSessions where child.transport.webView.superview == nil {
                        container.addSubview(child.transport.webView)
                    }
                    return client.phase == .connected && host.incomingRegisteredSession(for: client.ownFingerprint)?.phase == .connected
                }, timeout: .seconds(25))
            }
            try host.setSharedFolder(root, access: .readWrite, for: phone.ownFingerprint)
            try await waitUntil { phone.files.access == .readWrite && second.files.grant != nil }
            XCTAssertEqual(second.files.access, .off)
            let workspace = TerminalWorkspace(model: host)
            let peer = TerminalWorkspace.RemotePeer(session: phone, name: "Test Mac")
            let secondPeer = TerminalWorkspace.RemotePeer(session: second, name: "Test Mac")
            let filesTab = try XCTUnwrap(workspace.openTool(.files, for: peer))
            XCTAssertTrue(workspace.openTool(.files, for: peer) === filesTab)
            XCTAssertNil(workspace.openTool(.files, for: secondPeer))
            try host.setSharedFolder(root, access: .readOnly, for: second.ownFingerprint)
            try await waitUntil { second.files.access == .readOnly }
            let otherTab = try XCTUnwrap(workspace.openTool(.files, for: secondPeer))
            XCTAssertEqual(workspace.tabs.count, 2)
            let revoke = phone.files.$progress.compactMap { $0 }.first { $0.transferredBytes > 0 }.sink { _ in
                host.clearSharedFolder(for: phone.ownFingerprint)
            }
            defer { revoke.cancel() }
            do {
                try await phone.files.upload(source, to: ["payload"])
                XCTFail("Revoked transfer completed")
            } catch {}
            try await waitUntil { phone.files.access == .off }
            try await waitUntil { (try? fm.contentsOfDirectory(atPath: root.path)) == [] }
            XCTAssertEqual(workspace.tabs.count, 1)
            XCTAssertEqual(workspace.selectedTabID, otherTab.id)
            XCTAssertEqual(second.files.access, .readOnly)
            XCTAssertEqual(second.phase, .connected)
            XCTAssertEqual(phone.files.access, .off)
            let remaining = try await second.files.list([])
            XCTAssertTrue(remaining.isEmpty)
            await host.disconnectRegisteredDevice(second.ownFingerprint)
            await host.disconnectRegisteredDevice(phone.ownFingerprint)
        }
    }

    private func exerciseFileTransfer(as role: SessionModel.Role) async throws {
        let (client, host) = try devices(using: TestCloudMailbox(), initiatorRole: role)
        let fm = FileManager.default
        let fixture = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let root = fixture.appendingPathComponent("Shared", isDirectory: true)
        let folder = root.appendingPathComponent("Álbum", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: fixture) }
        // Cross a full window and a partial tail, with different bytes at each chunk boundary.
        let bytes = Data((0..<(FileTransferSession.chunkSize * FileTransferSession.maximumChunkWindow + 100_003))
            .map { UInt8(truncatingIfNeeded: $0 ^ ($0 / FileTransferSession.chunkSize)) })
        let source = fixture.appendingPathComponent("original.bin")
        try bytes.write(to: source)
        try Data().write(to: folder.appendingPathComponent("empty"))
        try await withLoopbackDevices([client, host]) {
            host.enableAutomaticCloudListening()
            defer { host.stopCloudListening() }
            client.connectUsingCloud()
            try await waitUntil({ client.phase == .connected && host.phase == .connected }, timeout: .seconds(25))
            XCTAssertEqual(client.files.access, .off)
            try host.setSharedFolder(root, access: .readOnly, for: client.ownFingerprint)
            try await waitUntil { client.files.access == .readOnly }
            XCTAssertTrue(client.files.terminalPathRoots.isEmpty)
            host.setReceiverTerminalEnabled(true, for: client.ownFingerprint)
            try await waitUntil { client.remoteTerminalAllowed && !client.files.terminalPathRoots.isEmpty }
            let advertisedRoot = try XCTUnwrap(client.files.terminalPathRoots.first)
            XCTAssertTrue(client.files.terminalPathRoots.contains(root.path))
            let directory = try XCTUnwrap(client.files.terminalLocation(for: advertisedRoot + "/Álbum/"))
            let file = try XCTUnwrap(client.files.terminalLocation(for: advertisedRoot + "/Álbum/empty"))
            XCTAssertNil(client.files.terminalLocation(for: advertisedRoot + "-outside/file"))
            XCTAssertNil(client.files.terminalLocation(for: advertisedRoot + "/../original.bin"))
            XCTAssertEqual(client.files.terminalLocation(for: root.path + "/Álbum")?.path, ["Álbum"])
            let directoryListing = try await client.files.list(opening: directory)
            XCTAssertEqual(directoryListing.path, ["Álbum"])
            XCTAssertNil(directoryListing.revealedFile)
            let fileListing = try await client.files.list(opening: file)
            XCTAssertEqual(fileListing.path, ["Álbum"])
            XCTAssertEqual(fileListing.revealedFile, "empty")
            let children = try await client.files.list([])
            XCTAssertEqual(children.map(\.name), ["Álbum"])
            XCTAssertTrue(try XCTUnwrap(children.first).isDirectory)
            var downloadProgress: [FileTransferProgress] = []
            let observation = client.files.$progress.compactMap { $0 }
                .filter { $0.direction == .download }
                .sink { downloadProgress.append($0) }
            defer { observation.cancel() }
            let output = fixture.appendingPathComponent("received")
            try await client.files.download(["Álbum", "empty"], to: output)
            XCTAssertEqual(try Data(contentsOf: output), Data())
            XCTAssertEqual(downloadProgress, [FileTransferProgress(direction: .download, transferredBytes: 0, totalBytes: 0)])
            XCTAssertEqual(downloadProgress.first?.fractionCompleted, 1)
            XCTAssertNil(client.files.progress)
            downloadProgress.removeAll()
            try fm.removeItem(at: output)
            let target = ["Álbum", "original.bin"]
            do {
                try await client.files.upload(source, to: target)
                XCTFail("Read-only access permitted an upload")
            } catch {}
            XCTAssertFalse(fm.fileExists(atPath: folder.appendingPathComponent("original.bin").path))
            try host.setSharedFolder(root, access: .readWrite, for: client.ownFingerprint)
            try await waitUntil { client.files.access == .readWrite }
            try await client.files.upload(source, to: target)
            do {
                try await client.files.download(target, to: output, maximumSize: 32)
                XCTFail("Preview downloaded a file over its limit")
            } catch FileTransferError.previewTooLarge {}
            XCTAssertFalse(fm.fileExists(atPath: output.path))
            XCTAssertTrue(downloadProgress.isEmpty)
            do {
                let receive = client.transport.onFileTransferFrame
                client.transport.onFileTransferFrame = { frame in
                    receive?(frame)
                    if case .response(_, .chunk) = frame { client.files.cancel() }
                }
                defer { client.transport.onFileTransferFrame = receive }
                do {
                    try await client.files.download(target, to: output)
                    XCTFail("A cancelled download completed")
                } catch is CancellationError {}
                XCTAssertEqual(downloadProgress.map(\.transferredBytes), [0])
                XCTAssertNil(client.files.progress)
                XCTAssertFalse(fm.fileExists(atPath: output.path))
                downloadProgress.removeAll()
            }
            try await client.files.download(target, to: output)
            XCTAssertEqual(try Data(contentsOf: output), bytes)
            let total = Int64(bytes.count)
            XCTAssertEqual(downloadProgress.first?.transferredBytes, 0)
            XCTAssertTrue(downloadProgress.allSatisfy { $0.totalBytes == total })
            XCTAssertTrue(downloadProgress.contains { 0 < $0.transferredBytes && $0.transferredBytes < total })
            XCTAssertEqual(downloadProgress.last?.transferredBytes, total)
            XCTAssertNil(client.files.progress)
            try Data([0xFF]).write(to: source)
            do {
                try await client.files.upload(source, to: target)
                XCTFail("An upload replaced an existing file")
            } catch {}
            XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("original.bin")), bytes)
            host.setReceiverTerminalEnabled(false, for: client.ownFingerprint)
            try await waitUntil { client.files.terminalPathRoots.isEmpty && !client.remoteTerminalAllowed }
            XCTAssertEqual(client.files.access, .readWrite)
            host.clearSharedFolder(for: client.ownFingerprint)
            try await waitUntil { client.files.access == .off }
            do {
                _ = try await client.files.list([])
                XCTFail("Revoked access permitted listing")
            } catch {}
            await client.reset()
            await host.reset()
        }
    }
}
#endif

#if os(iOS)
extension CloudExchangeTests {
    func testNotificationColdLaunchWaitsForPermissionAndOpensOnlySignedTab() async throws {
        let mailbox = TestCloudMailbox(sharesAppleAccount: true)
        let (phone, preferences) = try device()
        let (mac, hostPreferences) = try device()
        try phone.pair(with: mac.pairingCode)
        try mac.pair(with: phone.pairingCode)
        let directory = InMemoryPersonalDirectory()
        let targetMac = PersonalDevice(id: mac.fingerprint, name: "Mac", kind: .mac)
        _ = try await directory.register(targetMac)
        func viewer() -> OutgoingConnections {
            let setup = SessionModel(role: .phone, identityProvider: { phone }, cloudStore: mailbox,
                                     cloudPollInterval: .milliseconds(25), cloudPreferences: preferences,
                                     personalDirectoryFactory: { directory }, pushRouteStore: TestPushRoutes())
            setup.personalDevices = [targetMac]
            return OutgoingConnections(setup: setup, localDiscovery: nil, resumePreferences: preferences)
        }
        let host = SessionModel(role: .mac, identityProvider: { mac }, cloudStore: mailbox,
                                cloudPollInterval: .milliseconds(25), cloudPreferences: hostPreferences)
        var first: OutgoingConnections? = viewer()
        let setup = try XCTUnwrap(first?.setup)
        let tabs = [TerminalTabInfo(id: UUID(), number: 1, title: "codex", status: .working),
                    TerminalTabInfo(id: UUID(), number: 2, title: "claude", status: .permission)]
        let grant = TerminalFrame.permission(true, allowsInput: false, supportsSplit: true, supportsAlerts: true)
        var received: [TerminalFrame] = []
        let forward = host.transport.onEvent
        host.transport.onEvent = { event in
            if case .terminal(let frame) = event { received.append(frame) }
            forward?(event)
        }
        defer { host.transport.onEvent = forward }
        func subscriptionRequest() -> (UUID, APNSGateway.Envelope?)? {
            received.compactMap {
                if case .alertSubscription(let id, let proof) = $0 { return (id, proof) }
                return nil
            }.last
        }
        try await withLoopbackDevices([setup, host]) {
            let container = try XCTUnwrap(setup.transport.webView.superview)
            host.enableAutomaticCloudListening()
            defer { host.stopCloudListening() }
            setup.updatePushDeviceToken(Data(repeating: 42, count: 32))
            let before = try XCTUnwrap(first?.connect(to: mac.fingerprint))
            before.model.transport.webView.frame = CGRect(x: 0, y: 0, width: 80, height: 60)
            container.addSubview(before.model.transport.webView)
            try await waitUntil({ before.model.terminalChannelReady && host.terminalChannelReady }, timeout: .seconds(25))
            try await host.transport.sendTerminal(.permission(true))
            try await waitUntil { before.model.remoteTerminalAllowed }
            XCTAssertFalse(before.model.supportsTerminalAlerts)
            try await host.transport.sendTerminal(grant)
            try await waitUntil { before.model.supportsTerminalAlerts }
            XCTAssertNil(subscriptionRequest(), "Opt-in must be explicit")
            XCTAssertFalse(before.model.terminalAlertsEnabled)
            before.model.setTerminalAlerts(true)
            try await waitUntil { subscriptionRequest() != nil }
            let (id, proof) = try XCTUnwrap(subscriptionRequest())
            let signed = try XCTUnwrap(proof)
            let initial = try APNSGateway.terminalSubscription(signed, identity: mac, phone: phone.fingerprint)
            defer { TerminalPreviewKeyStore.remove(initial) }
            let previewID = TerminalNotificationPreview.keyID(for: initial)
            let previewKey = try XCTUnwrap(TerminalPreviewKeyStore.read(previewID))
            let manual = try TerminalTestPush.decode(APNSGateway.terminalAlertRequest(tab: tabs[0].id, status: .done,
                                           phone: phone.fingerprint, grant: signed, identity: mac, message: "Subscribed"))
            let encrypted = try XCTUnwrap(manual.preview)
            XCTAssertEqual(try TerminalNotificationPreview.open(encrypted, signal: manual.signal,
                                                               key: TerminalPreviewKeyStore.read), "Subscribed")
            @MainActor func tap(_ tab: UUID) throws -> OutgoingConnections.AlertTap {
                let request = try APNSGateway.terminalAlertRequest(tab: tab, status: .permission,
                                                                  phone: phone.fingerprint, grant: signed, identity: mac)
                let push = try TerminalTestPush.decode(request)
                return try XCTUnwrap(OutgoingConnections.AlertTap(["kind": push.kind, "s": push.signal]))
            }
            let alert = try tap(tabs[1].id)
            let other = try tap(tabs[0].id)
            let missing = try tap(UUID())
            XCTAssertNil(setup.verifiedTerminalAlert(signal: alert.signal, kind: alert.kind))
            try await host.transport.sendTerminal(.alertResult(id: UUID(), accepted: true))
            try await host.transport.sendTerminal(.alertResult(id: id, accepted: true))
            try await waitUntil { before.model.terminalAlertsEnabled }
            XCTAssertNotNil(setup.verifiedTerminalAlert(signal: alert.signal, kind: alert.kind))
            XCTAssertNil(setup.verifiedTerminalAlert(signal: alert.signal, kind: "terminal-done"))
            first?.clientWillResignActive()
            first?.clientDidEnterBackground()
            first = nil
            await before.model.reset()
            try await waitUntil { host.phase == .ended }
            received.removeAll()

            let relaunched = viewer()
            relaunched.setup.stunAddress = setup.stunAddress
            relaunched.setup.personalDevices = []
            let notifications = NotificationCenter()
            let lifecycle = PhoneConnectionLifecycle(connections: relaunched, notifications: notifications)
            notifications.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
            XCTAssertNil(relaunched.followTerminalAlert(alert))
            XCTAssertTrue(relaunched.links.isEmpty)
            relaunched.pendingAlertTap = alert
            preferences.set(true, forKey: "phone.appLock.enabled")
            var unlock: PhoneAppLock.Reply?
            let lock = PhoneAppLock(defaults: preferences, evaluate: { _, _, reply in unlock = reply })
            let root = ContentView(connections: relaunched, lifecycle: lifecycle, appLock: lock)
                .environment(\.scenePhase, .active)
            let controller = UIHostingController(rootView: root)
            let window = UIWindow(windowScene: try XCTUnwrap(container.window?.windowScene))
            window.rootViewController = controller
            window.makeKeyAndVisible()
            defer {
                window.isHidden = true
                relaunched.setup.stopPersonalDiscovery()
            }
            lock.scenePhaseChanged(.active)
            window.layoutIfNeeded()
            XCTAssertTrue(lock.isShielded)
            XCTAssertTrue(relaunched.links.isEmpty)
            XCTAssertEqual(relaunched.pendingAlertTap, alert)
            try XCTUnwrap(unlock)(.success(()))
            try await waitUntil { relaunched.link(for: mac.fingerprint) != nil }
            let after = try XCTUnwrap(relaunched.link(for: mac.fingerprint))
            try await waitUntil({ after.model.terminalChannelReady && host.terminalChannelReady }, timeout: .seconds(25))
            XCTAssertNil(controller.presentedViewController)
            XCTAssertEqual(after.model.alertTabState(tabs[1].id), .waitingForPermission)
            try await host.transport.sendTerminal(grant)
            try await waitUntil { received.contains(.requestAlertTabs) }
            XCTAssertFalse(received.contains(.requestTabs), "Checking a notification must not create a shell")
            XCTAssertNil(controller.presentedViewController)
            try await host.transport.sendTerminal(.tabs(tabs))
            try await waitUntil { controller.presentedViewController != nil && after.model.selectedRemoteTerminalTabID == tabs[1].id }
            XCTAssertFalse(after.model.remoteTerminalInputAllowed)
            XCTAssertEqual(after.model.remoteTerminalTabs, tabs)
            XCTAssertTrue(after.model.terminalAlertsEnabled)
            XCTAssertEqual(TerminalPreviewKeyStore.read(previewID), previewKey, "Disconnecting does not revoke previews")
            XCTAssertFalse(after.model.openAlertTab(UUID()))
            XCTAssertEqual(after.model.selectedRemoteTerminalTabID, tabs[1].id)
            XCTAssertFalse(received.contains { if case .openTab(_, let tab, _, _, _, _) = $0 { return tab != tabs[1].id }; return false })

            let cover = try XCTUnwrap(controller.presentedViewController)
            try await waitUntil { cover.viewIfLoaded?.window != nil && !cover.isBeingPresented }
            let bar = UIGraphicsImageRenderer(size: CGSize(width: window.bounds.width, height: 136)).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            let preview = XCTAttachment(image: bar)
            preview.name = "Terminal notifications – iPhone tabs"
            preview.lifetime = .keepAlways
            add(preview)

            relaunched.pendingAlertTap = other
            try await waitUntil {
                controller.presentedViewController === cover && relaunched.pendingAlertTap == nil &&
                    after.model.selectedRemoteTerminalTabID == tabs[0].id
            }
            try await waitUntil { controller.presentedViewController?.isBeingPresented == false }
            relaunched.pendingAlertTap = missing
            try await waitUntil { relaunched.pendingAlertTap == nil && cover.presentedViewController is UIAlertController }
            XCTAssertTrue(controller.presentedViewController === cover)
            XCTAssertEqual(cover.presentedViewController?.title, L("terminal.alerts.closed"))
            XCTAssertEqual(after.model.selectedRemoteTerminalTabID, tabs[0].id,
                           "A stale alert must not open a fallback tab")
            // A valid alert while another modal is still displayed must
            // wait for dismissal, without replaying an old destination.
            relaunched.pendingAlertTap = try tap(tabs[1].id)
            try await waitUntil { cover.presentedViewController == nil }
            try await waitUntil { relaunched.pendingAlertTap == nil }
            XCTAssertTrue(controller.presentedViewController === cover)
            XCTAssertEqual(after.model.selectedRemoteTerminalTabID, tabs[1].id)
            XCTAssertFalse(received.contains(.requestTabs))
            XCTAssertEqual(mailbox.offers.count, 2, "Warm taps reuse the current connection")
            received.removeAll()
            relaunched.setup.updatePushDeviceToken(Data(repeating: 43, count: 32))
            after.model.usePushRegistration(from: relaunched.setup)
            try await waitUntil { subscriptionRequest() != nil }
            let (renew, replacement) = try XCTUnwrap(subscriptionRequest())
            let updated = try XCTUnwrap(replacement)
            XCTAssertNotEqual(updated, signed)
            XCTAssertEqual(try APNSGateway.terminalSubscription(updated, identity: mac, phone: phone.fingerprint),
                           try APNSGateway.terminalSubscription(signed, identity: mac, phone: phone.fingerprint))
            relaunched.setup.updatePushDeviceToken(Data(repeating: 44, count: 32))
            after.model.usePushRegistration(from: relaunched.setup)
            try await host.transport.sendTerminal(.alertResult(id: renew, accepted: true))
            try await waitUntil { subscriptionRequest()?.0 != renew }
            let (latestID, latestProof) = try XCTUnwrap(subscriptionRequest())
            XCTAssertNotEqual(try XCTUnwrap(latestProof), updated)
            try await host.transport.sendTerminal(.alertResult(id: latestID, accepted: true))
            try await waitUntil { !after.model.savingTerminalAlerts }
            received.removeAll()
            after.model.setTerminalAlerts(false)
            try await waitUntil { subscriptionRequest() != nil }
            let (cancel, empty) = try XCTUnwrap(subscriptionRequest())
            XCTAssertNil(empty)
            try await host.transport.sendTerminal(.alertResult(id: cancel, accepted: true))
            try await waitUntil { !after.model.terminalAlertsEnabled && !after.model.savingTerminalAlerts }
            XCTAssertNil(relaunched.followTerminalAlert(alert), "Old notifications cannot re-open a revoked subscription")
            XCTAssertNil(TerminalPreviewKeyStore.read(previewID))
            XCTAssertThrowsError(try TerminalNotificationPreview.open(encrypted, signal: manual.signal,
                                                                     key: TerminalPreviewKeyStore.read))
            received.removeAll()
            after.model.setTerminalAlerts(true)
            try await waitUntil { subscriptionRequest() != nil }
            let (newID, newProof) = try XCTUnwrap(subscriptionRequest())
            let next = try XCTUnwrap(newProof)
            let renewed = try APNSGateway.terminalSubscription(next, identity: mac, phone: phone.fingerprint)
            defer { TerminalPreviewKeyStore.remove(renewed) }
            let newKey = try XCTUnwrap(TerminalPreviewKeyStore.read(TerminalNotificationPreview.keyID(for: renewed)))
            XCTAssertNotEqual(newKey.publicKey, previewKey.publicKey)
            XCTAssertNotEqual(try APNSGateway.terminalSubscription(next, identity: mac, phone: phone.fingerprint),
                              try APNSGateway.terminalSubscription(signed, identity: mac, phone: phone.fingerprint))
            try await host.transport.sendTerminal(.alertResult(id: newID, accepted: true))
            try await waitUntil { after.model.terminalAlertsEnabled }
            XCTAssertNil(relaunched.followTerminalAlert(alert), "Re-subscribing must not restore old notifications")

            @MainActor func actionTap(_ action: NotificationDestination) throws -> OutgoingConnections.AlertTap {
                let request = try APNSGateway.terminalAlertRequest(tab: nil, status: .done, phone: phone.fingerprint,
                                                                   grant: next, identity: mac, action: action)
                let push = try TerminalTestPush.decode(request)
                return try XCTUnwrap(OutgoingConnections.AlertTap(["kind":push.kind, "s":push.signal]))
            }
            @MainActor func snapshot(_ name: String) {
                let image = UIGraphicsImageRenderer(size: window.bounds.size).image { _ in
                    window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
                }
                let attachment = XCTAttachment(image: image)
                attachment.name = name
                attachment.lifetime = .keepAlways
                add(attachment)
            }
            // Open the dashboard instead of reactivating a previous shell. A
            // separate grant controls notifications even when shell access is off.
            received.removeAll()
            relaunched.pendingAlertTap = try actionTap(.home)
            try await waitUntil { controller.presentedViewController == nil && relaunched.pendingAlertTap == nil }
            try await host.transport.sendTerminal(.permission(false, supportsAlerts: true))
            try await waitUntil { !after.model.remoteTerminalAllowed && after.model.supportsTerminalAlerts }
            XCTAssertTrue(after.model.terminalAlertsEnabled)
            let folder = UUID()
            relaunched.pendingAlertTap = try actionTap(.files)
            try await waitUntil { relaunched.pendingAlertTap == nil }
            XCTAssertNil(controller.presentedViewController, "A tap cannot grant access to files")
            try await host.transport.sendFileFrame(.permission(grant: folder, access: .readOnly, name: "Demo"))
            try await waitUntil { after.model.files.hasFolder(folder) && controller.presentedViewController?.isBeingPresented == false }
            snapshot("Notification – shared folders")
            relaunched.pendingAlertTap = try actionTap(.home)
            try await waitUntil { controller.presentedViewController == nil && relaunched.pendingAlertTap == nil }
            let registration = try XCTUnwrap(after.model.browserDataStoreIdentifier)
            let key = PeerPresentationPolicy.key(for: registration, browser: true)
            preferences.set(PeerPresentationPolicy.ask.rawValue, forKey: key)
            try await host.transport.sendBrowserFrame(.permission(grant: UUID(), secureLoopback: true))
            try await waitUntil { after.model.browser.allowed }
            let browser = try actionTap(.browser("http://localhost:3000/demo"))
            snapshot("Notification – device home")
            relaunched.pendingAlertTap = browser
            try await waitUntil { controller.presentedViewController?.isBeingPresented == false && relaunched.pendingAlertTap == nil }
            snapshot("Notification – browser confirmation")
            relaunched.pendingAlertTap = try actionTap(.home)
            try await waitUntil { controller.presentedViewController == nil && relaunched.pendingAlertTap == nil }
            preferences.set(PeerPresentationPolicy.deny.rawValue, forKey: key)
            relaunched.pendingAlertTap = try actionTap(.browser("http://localhost:3000/private"))
            try await waitUntil { relaunched.pendingAlertTap == nil }
            try await Task.sleep(for: .milliseconds(350))
            XCTAssertNil(controller.presentedViewController, "Browser display policy must also apply on tap")
            XCTAssertFalse(received.contains(.requestAlertTabs))
            XCTAssertFalse(received.contains(.requestTabs))
            XCTAssertFalse(received.contains { if case .createTab = $0 { return true }; return false })
            XCTAssertEqual(mailbox.offers.count, 2)
            await relaunched.disconnect(mac.fingerprint)
            try await waitUntil { host.phase == .ended }
            received.removeAll()

            // Tapping a screen notification when disconnected must reconnect
            // only to its sender and wait for a new screen-sharing grant.
            let screenTap = try actionTap(.screen)
            XCTAssertNil(relaunched.link(for: mac.fingerprint))
            relaunched.pendingAlertTap = screenTap
            try await waitUntil { relaunched.link(for: mac.fingerprint) != nil }
            let fresh = try XCTUnwrap(relaunched.link(for: mac.fingerprint))
            try await waitUntil({ fresh.model.terminalChannelReady && host.terminalChannelReady }, timeout: .seconds(25))
            try await host.transport.sendTerminal(.permission(false, supportsAlerts: true))
            try await waitUntil { fresh.model.supportsTerminalAlerts }
            XCTAssertNil(fresh.model.registeredScreen)
            XCTAssertNil(controller.presentedViewController)
            try await host.transport.setRegisteredScreenGrant(UUID())
            try await waitUntil { fresh.model.registeredScreen != nil && controller.presentedViewController != nil }
            XCTAssertFalse(fresh.model.remoteTerminalAllowed)
            XCTAssertEqual(mailbox.offers.count, 3)
            XCTAssertFalse(received.contains(.requestTabs))
            XCTAssertFalse(received.contains(.requestAlertTabs))
            try await host.transport.setRegisteredScreenGrant(nil)
            try await waitUntil { fresh.model.registeredScreen == nil && controller.presentedViewController == nil }
            await relaunched.disconnect(mac.fingerprint)
        }
    }
}
#endif

#if os(macOS)
extension CloudExchangeTests {
    func testHostReportsPTYStatusAndSendsOnlySubscribedAlertsEvenAfterDisconnect() async throws {
        let mailbox = TestCloudMailbox()
        let (phone, preferences) = try device(), (mac, hostPreferences) = try device()
        try phone.pair(with: mac.pairingCode)
        try mac.pair(with: phone.pairingCode)
        let viewer = SessionModel(role: .phone, identityProvider: { phone }, cloudStore: mailbox,
                                  cloudPollInterval: .milliseconds(25), cloudPreferences: preferences,
                                  pushRouteStore: TestPushRoutes())
        let host = SessionModel(role: .mac, identityProvider: { mac }, cloudStore: mailbox,
                                cloudPollInterval: .milliseconds(25), cloudPreferences: hostPreferences,
                                pushRouteStore: TestPushRoutes())
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let terminal = LocalTerminalSession(directory: directory)
        defer { terminal.close() }
        var requests: [URLRequest] = [], prepared = 0
        host.onPrepareLocalTerminal = { prepared += 1 }
        host.terminalAlertSender.send = { requests.append($0) }
        var received: [TerminalFrame] = []
        let forward = viewer.transport.onEvent
        viewer.transport.onEvent = { event in
            if case .terminal(let frame) = event { received.append(frame) }
            forward?(event)
        }
        defer { viewer.transport.onEvent = forward }
        let subscription = UUID()
        let proof = try APNSGateway.terminalGrant(identity: phone, mac: mac.fingerprint,
                                                 local: (String(repeating: "11", count: 32), "sandbox"),
                                                 subscription: subscription)
        try await withLoopbackDevices([viewer, host]) {
            host.setReceiverTerminalPermissions(enabled: true, allowsInput: false, for: phone.fingerprint)
            host.enableAutomaticCloudListening()
            defer { host.stopCloudListening() }
            viewer.connectUsingCloud()
            try await waitUntil({ viewer.remoteTerminalAllowed && host.terminalChannelReady }, timeout: .seconds(25))
            XCTAssertFalse(viewer.remoteTerminalInputAllowed)
            XCTAssertTrue(received.contains { if case .permission(true, _, _, _, true, _, _) = $0 { return true }; return false })
            try await viewer.transport.sendTerminal(.requestAlertTabs)
            try await waitUntil { viewer.remoteTerminalTabsAvailable }
            XCTAssertTrue(viewer.remoteTerminalTabs.isEmpty)
            XCTAssertEqual(prepared, 0)
            let badID = UUID(), subscribe = UUID()
            let forged = APNSGateway.Envelope(body: proof.body, signature: String(repeating: "a", count: 86))
            try await viewer.transport.sendTerminal(.alertSubscription(id: badID, grant: forged))
            try await waitUntil { received.contains(.alertResult(id: badID, accepted: false)) }
            try await viewer.transport.sendTerminal(.alertSubscription(id: subscribe, grant: proof))
            try await waitUntil { received.contains(.alertResult(id: subscribe, accepted: true)) }
            XCTAssertEqual(host.terminalPerson(for: phone.fingerprint)?.devices.first?.terminalAlertGrant, proof)
            XCTAssertFalse(terminal.notificationsEnabled)
            XCTAssertNil(host.terminalNotificationRoute(for: phone.fingerprint))
            host.setReceiverTerminalNotifications(true, for: phone.fingerprint)
            XCTAssertEqual(host.terminalNotificationRoute(for: phone.fingerprint), .phone(proof))
            terminal.notificationsEnabled = true
            terminal.start(environment: ["SHELL": "/bin/sh", "HOME": directory.path, "PATH": "/usr/bin:/bin",
                                         "ENV": "/dev/null", "HISTFILE": "/dev/null", "PS1": "> ", "LC_CTYPE": "UTF-8"])
            XCTAssertEqual(terminal.state, .active)
            host.setLocalTerminals([terminal])
            try await waitUntil { viewer.remoteTerminalTabs.first?.id == terminal.id }
            @MainActor func report(_ body: String) {
                terminal.sendInput(Data("printf '\\033]7501;\(body)\\007'\n".utf8))
            }
            report("app=codex:state=working")
            try await waitUntil { viewer.remoteTerminalTabs.first?.status == .working }
            XCTAssertTrue(requests.isEmpty)
            report("app=codex:state=blocked:kind=permission")
            report("app=codex:state=blocked:kind=permission:progress=5")
            try await waitUntil { viewer.remoteTerminalTabs.first?.status == .permission && requests.count == 1 }
            let first = try TerminalTestPush.decode(requests[0])
            let alert = try APNSGateway.readTerminalAlert(signal: first.signal, kind: first.kind, identity: phone)
            XCTAssertEqual(alert.status, .permission)
            XCTAssertEqual(alert.subscription, subscription)
            XCTAssertEqual(alert.tab, terminal.id)
            report("app=codex:state=working")
            try await waitUntil { viewer.remoteTerminalTabs.first?.status == .working }
            await viewer.reset()
            try await waitUntil { host.phase == .ended }
            report("app=codex:state=done")
            try await waitUntil { requests.count == 2 }
            let second = try TerminalTestPush.decode(requests[1])
            XCTAssertEqual(second.kind, "terminal-done")
            XCTAssertEqual(terminal.programStatus, .done)
            report("app=claude-code:state=blocked:kind=question")
            try await waitUntil { terminal.programStatus == .question }
            host.setReceiverTerminalEnabled(false, for: phone.fingerprint)
            try await Task.sleep(for: .milliseconds(850))
            XCTAssertEqual(requests.count, 2, "Revoking terminal access must cancel a pending banner")
        }
    }
}
#endif

#if os(macOS)
extension CloudExchangeTests {
    func testMacAlertsUseOnlyTheCurrentAuthorizedConnectionAndReturnToTheExactShell() async throws {
        let store = TestCloudMailbox(sharesAppleAccount: true)
        let (setup, host) = try devices(using: store, initiatorRole: .mac)
        setup.personalDevices = [PersonalDevice(id: host.ownFingerprint, name: "Host", kind: .mac)]
        let connections = MacConnections(setup: setup)
        let viewer = connections.terminalWorkspace, sibling = viewer.makeSibling(), hosted = TerminalWorkspace(model: host)
        defer { viewer.closeAll(); sibling.closeAll(); hosted.closeAll() }
        let environment = ["SHELL": "/bin/sh", "PATH": "/bin:/usr/bin", "HISTFILE": "/dev/null", "ENV": "/dev/null"]
        _ = try XCTUnwrap(hosted.createLocalTerminalForPeer(environment: environment))
        let target = try XCTUnwrap(hosted.createLocalTerminalForPeer(environment: environment))
        let terminal = try XCTUnwrap(hosted.localTerminals.last)
        var received = [TerminalNotice](), local = [TerminalNotice]()
        host.onLocalTerminalAlert = { local.append($0) }
        host.terminalAlertSender.send = { _ in XCTFail("An alert to a Mac cannot go through the Worker") }
        connections.registered.onLiveTerminalAlert = { link, notice in
            XCTAssertEqual(link.id, host.ownFingerprint)
            received.append(notice)
        }
        let peer = setup.ownFingerprint
        host.setReceiverTerminalPermissions(enabled: true, allowsInput: false, for: peer)
        host.cloudPreferences.set(false, forKey: ConnectionRoute.apns.preferenceKey)
        setup.cloudPreferences.set(false, forKey: ConnectionRoute.apns.preferenceKey)
        host.enableConcurrentRegisteredReception()
        try await withLoopbackDevices([setup, host]) {
            host.enableAutomaticCloudListening()
            defer { host.stopCloudListening() }
            let container = try XCTUnwrap(setup.transport.webView.superview)
            let link = try XCTUnwrap(connections.registered.connect(to: host.ownFingerprint))
            container.addSubview(link.model.transport.webView)
            try await waitUntil({
                for child in host.incomingRegisteredSessions where child.transport.webView.superview == nil {
                    container.addSubview(child.transport.webView)
                }
                return link.model.remoteTerminalAllowed && link.model.canReceiveLiveTerminalAlert
            }, timeout: .seconds(25))
            XCTAssertFalse(link.model.remoteTerminalInputAllowed)
            XCTAssertNil(host.terminalNotificationRoute(for: peer))
            XCTAssertTrue(host.setReceiverTerminalNotifications(true, for: peer))
            try await waitUntil { host.terminalNotificationRoute(for: peer) != nil }
            // Session-local channel tokens differ at the two ends of the connection.
            let hostRoute = try XCTUnwrap(host.terminalNotificationRoute(for: peer))
            let channel = link.model.liveAlertChannel
            @MainActor func report(_ body: String) {
                terminal.display.append(Data("\u{1b}]7501;\(body)\u{7}".utf8))
            }
            report("app=codex:state=blocked:kind=permission")
            try await waitUntil { terminal.programStatus == .permission }
            try await Task.sleep(for: .milliseconds(775))
            XCTAssertTrue(received.isEmpty && local.isEmpty, "The bell starts off even for subscribed peers")
            terminal.notificationsEnabled = true
            report("app=codex:state=working")
            report("app=codex:state=done")
            try await waitUntil { local.count == 1 && received.count == 1 }
            XCTAssertEqual(received, local)
            XCTAssertEqual(received.first?.tab, target)
            XCTAssertFalse(link.model.remoteTerminalTabsAvailable)
            let opened = await viewer.revealLiveNotification(target, from: link.model, channel: channel, name: link.name)
            XCTAssertTrue(opened)
            XCTAssertEqual(viewer.selectedTab?.remote?.shell?.id, target)
            let id = try XCTUnwrap(viewer.selectedTabID)
            XCTAssertTrue(viewer.transferTab(id, to: sibling, at: 0))
            var activations = 0
            sibling.onActivate = { activations += 1 }
            let next = TerminalNotice(tab: target, status: .done, message: "Only on the connected Mac")
            let count = try await host.notifyTerminalOnce(next, target: peer)
            XCTAssertEqual(count, 1)
            try await waitUntil { received.last == next }
            XCTAssertEqual(local.count, 1)
            let moved = await viewer.revealLiveNotification(target, from: link.model, channel: channel, name: link.name)
            XCTAssertTrue(moved)
            XCTAssertEqual(activations, 1)
            XCTAssertEqual(sibling.selectedTab?.remote?.shell?.id, target)
            let unknown = await viewer.revealLiveNotification(UUID(), from: link.model, channel: channel, name: link.name)
            XCTAssertFalse(unknown)
            XCTAssertEqual(activations, 1)
            host.setReceiverTerminalNotifications(false, for: peer)
            report("app=claude-code:state=blocked:kind=question")
            try await waitUntil { local.count == 2 }
            XCTAssertEqual(received.count, 2)
            host.setReceiverTerminalNotifications(true, for: peer)
            report("app=claude-code:state=blocked:kind=permission")
            try await waitUntil { terminal.programStatus == .permission }
            terminal.notificationsEnabled = false
            terminal.notificationsEnabled = true
            try await Task.sleep(for: .milliseconds(800))
            XCTAssertEqual(local.count, 2)
            XCTAssertEqual(received.count, 2)
            // A non-terminal message uses the encrypted live channel, even
            // with all shell access removed. It cannot resurrect a connection.
            host.setReceiverTerminalPermissions(enabled: false, allowsInput: false, for: peer)
            try await waitUntil { !link.model.remoteTerminalAllowed }
            XCTAssertNil(host.terminalNotificationRoute(for: peer))
            XCTAssertEqual(host.terminalNotificationRoute(for: peer, action: .home), hostRoute)
            let home = TerminalNotice(action: .home, message: "Select a tool")
            let homeCount = try await host.notifyTerminalOnce(home, target: peer)
            XCTAssertEqual(homeCount, 1)
            try await waitUntil { received.last == home }
            XCTAssertEqual(received.count, 3)
            XCTAssertFalse(link.model.canReceiveLiveTerminalAlert)
            XCTAssertTrue(link.model.canReceiveLiveNotice)
            host.setReceiverTerminalPermissions(enabled: true, allowsInput: false, for: peer)
            try await waitUntil { link.model.remoteTerminalAllowed }
            await connections.registered.disconnect(link.id)
            try await waitUntil { host.terminalNotificationRoute(for: peer) == nil }
            let stale = await viewer.revealLiveNotification(target, from: link.model, channel: channel, name: link.name)
            XCTAssertFalse(stale, "A notification must not reconnect a disconnected Mac")
            report("app=claude-code:state=done")
            try await waitUntil { local.count == 3 }
            XCTAssertEqual(received.count, 3)
            XCTAssertNil(host.terminalNotificationRoute(for: peer, action: .home))
            XCTAssertEqual(TerminalNotificationPreference(model: host, peer: peer).delivery, .waiting)
        }
    }
}
#endif

// MARK: - Foreground recovery

extension CloudExchangeTests {
    func testVisibleToolWaitsForTheDirectoryAfterForegroundTransportLoss() async throws {
        let store = TestCloudMailbox(sharesAppleAccount: true)
        let (setup, mac) = try devices(using: store)
        let id = mac.ownFingerprint
        let peer = PersonalDevice(id: id, name: "Test Mac", kind: .mac)
        setup.personalDevices = [peer]
        let home = OutgoingConnections(setup: setup, localDiscovery: nil, resumePreferences: setup.cloudPreferences)
        try await withLoopbackDevices([setup, mac], hideMacWindow: true) {
            mac.enableAutomaticCloudListening()
            defer { mac.stopCloudListening() }
            let link = try XCTUnwrap(home.connect(to: id))
            let container = try XCTUnwrap(setup.transport.webView.superview)
            link.model.transport.webView.frame = CGRect(x: 0, y: 0, width: 80, height: 60)
            container.addSubview(link.model.transport.webView)
            try await waitUntil({ link.model.phase == .connected && mac.phase == .connected }, timeout: .seconds(25))
            try await waitUntil { store.slots.isEmpty }
            XCTAssertEqual(store.offers.count, 1)
            #if os(macOS)
            mac.setReceiverTerminalEnabled(true, for: setup.ownFingerprint)
            #else
            try await mac.transport.sendTerminal(.permission(true))
            #endif
            try await waitUntil { link.model.remoteTerminalAllowed }
            home.rememberVisibleTool(.terminal, for: id)
            home.clientWillResignActive()
            home.clientDidEnterBackground()
            link.model.transport.webViewWebContentProcessDidTerminate(link.model.transport.webView)
            XCTAssertTrue(link.model.transport.connectionWasInterrupted)
            setup.personalDevices = []
            XCTAssertFalse(home.canConnect(to: id))
            home.clientDidBecomeActive()
            XCTAssertEqual(home.retryingVisibleToolFor, id)
            home.clientDidBecomeActive()
            XCTAssertEqual(store.offers.count, 1)
            setup.personalDevices = [peer]
            XCTAssertTrue(home.canConnect(to: id))
            try await waitUntil({ link.model.phase == .connected && mac.phase == .connected }, timeout: .seconds(20))
            XCTAssertEqual(store.offers.count, 2)
            XCTAssertEqual(store.answers.count, 2)
            XCTAssertTrue(home.link(for: id)?.model === link.model)
            await home.disconnect(id)
        }
    }

    func testRegisteredStillScreenRecoversEvenWhenFourActivityMessagesFail() async throws {
        let store = TestCloudMailbox(sharesAppleAccount: true)
        let (phone, mac) = try devices(using: store)
        try await withLoopbackDevices([phone, mac], hideMacWindow: true) {
            mac.enableAutomaticCloudListening()
            defer { mac.stopCloudListening() }
            phone.connectUsingCloud()
            try await waitUntil({ phone.phase == .connected && mac.phase == .connected }, timeout: .seconds(25))
            let viewer = phone.transport, host = mac.transport
            let id = UUID()
            viewer.registeredScreenID = id
            host.registeredScreenID = id
            defer {
                viewer.onRegisteredScreenGrant = nil
                host.onRegisteredScreenRequested = nil
                viewer.registeredScreenID = nil
                host.registeredScreenID = nil
            }
            var receivedGrant: UUID?
            var requested = false
            viewer.onRegisteredScreenGrant = { receivedGrant = $0 }
            #if os(macOS)
            // Let the host's initial "no screen shared" task finish or become stale.
            // No screen is captured. The sender below uses the test pattern only.
            mac.setRegisteredScreenDisplay(1) { _, _ in }
            #else
            try await host.setRegisteredScreenGrant(UUID())
            #endif
            try await waitUntil { receivedGrant != nil }
            let grant = try XCTUnwrap(receivedGrant)
            host.onRegisteredScreenRequested = { screen, permission, _ in
                requested = screen == id && permission == grant
            }
            try await viewer.openRegisteredScreen(id, hosting: false, grant: grant)
            try await waitUntil { requested }
            try await host.openRegisteredScreen(id, hosting: true, grant: grant)
            var picture: CGImage?
            let sender = GuestVideoSession(transport: host, isHost: true, screenID: id,
                                           onImage: { _, _ in XCTFail("Unexpected host image") }, onFailure: { XCTFail($0) })
            let receiver = GuestVideoSession(transport: viewer, isHost: false, screenID: id,
                                             onImage: { image, _ in picture = image }, onFailure: { XCTFail($0) })
            defer { sender.stop(); receiver.stop() }
            let still = try GuestVideoTestSource.makeBuffer(width: 240, height: 128, index: 1)
            sender.encode(still, at: CMClockGetTime(CMClockGetHostTimeClock()))
            try await waitUntil { picture != nil }
            receiver.suspendViewer()
            try await waitUntil { host.guestVideoViewerPaused }
            XCTAssertNil(picture)
            // Only the four "viewing" calls fail. Keyframe requests still run normally.
            _ = try await viewer.webView.evaluateJavaScript("""
                (() => {
                    const original = window.jika.setGuestVideoViewerPaused;
                    window.resumeCalls = 0;
                    window.jika.setGuestVideoViewerPaused = function(token, args) {
                        if (args.paused === "0" && ++window.resumeCalls <= 4) throw Error("bridge resuming");
                        return original(token, args);
                    };
                    return true;
                })()
                """)
            receiver.resumeViewer()
            try await waitUntil({ !host.guestVideoViewerPaused && picture != nil }, timeout: .seconds(12))
            let calls = try await viewer.webView.evaluateJavaScript("window.resumeCalls")
            XCTAssertEqual(calls as? Int, 5)
            XCTAssertEqual(phone.phase, .connected)
            XCTAssertEqual(picture?.width, 240)
            XCTAssertEqual(store.offers.count, 1)
            await viewer.closeRegisteredScreen(id)
        }
    }

    #if os(iOS)
    func testDisplayTimeoutResumesOnlyTheSelectedAuthorizedShellOnce() async throws {
        let store = TestCloudMailbox(sharesAppleAccount: true)
        let (setup, host) = try devices(using: store)
        let peer = host.ownFingerprint
        setup.personalDevices = [PersonalDevice(id: peer, name: "Mac", kind: .mac)]
        let home = OutgoingConnections(setup: setup, localDiscovery: nil, resumePreferences: setup.cloudPreferences)
        try await withLoopbackDevices([setup, host]) {
            host.enableAutomaticCloudListening()
            defer { host.stopCloudListening() }
            let phone = try XCTUnwrap(home.connect(to: peer)).model
            let container = try XCTUnwrap(setup.transport.webView.superview)
            container.addSubview(phone.transport.webView)
            try await waitUntil({ phone.terminalChannelReady && host.terminalChannelReady }, timeout: .seconds(25))
            let send = try XCTUnwrap(phone.transport.onEvent)
            let first = UUID(), second = UUID()
            let timeout = TerminalFrame.displayTimeout
            let tabs = [TerminalTabInfo(id: first, number: 1, title: "One"),
                        TerminalTabInfo(id: second, number: 2, title: "Two")]
            send(.terminal(.permission(true)))
            phone.openTerminal(columns: 80, rows: 24)
            send(.terminal(.tabs(tabs)))
            @MainActor func open(_ tab: UUID) throws -> UUID {
                phone.selectRemoteTerminalTab(tab)
                let id = try XCTUnwrap(phone.primaryTerminal.id)
                if phone.supportsDisplayResume { send(.terminal(.outputFlow(id: id))) }
                send(.terminal(.opened(id: id)))
                XCTAssertEqual(phone.terminalState, .active)
                home.rememberVisibleTool(.terminal, for: peer)
                return id
            }
            @MainActor func away() {
                home.clientWillResignActive()
                home.clientDidEnterBackground()
            }
            // An ordinary end must not trigger a new attachment.
            let closed = try open(second)
            away()
            send(.terminal(.ended(id: closed, reason: "terminal.remote.closed")))
            home.clientDidBecomeActive()
            try await Task.sleep(for: .milliseconds(120))
            XCTAssertNil(phone.primaryTerminal.id)
            // Leaving the page or locking forgets the visible target.
            let left = try open(second)
            away()
            home.forgetVisibleTool()
            send(.terminal(.ended(id: left, reason: timeout)))
            home.clientDidBecomeActive()
            try await Task.sleep(for: .milliseconds(120))
            XCTAssertNil(phone.primaryTerminal.id)
            // The timeout can be delivered after the active notification.
            let late = try open(second)
            away()
            home.clientDidBecomeActive()
            send(.terminal(.ended(id: late, reason: timeout)))
            try await Task.sleep(for: .milliseconds(200))
            let repaired = try XCTUnwrap(phone.primaryTerminal.id)
            XCTAssertNotEqual(late, repaired)
            XCTAssertEqual(phone.selectedRemoteTerminalTabID, second)
            send(.terminal(.opened(id: repaired)))
            send(.terminal(.ended(id: repaired, reason: timeout)))
            try await Task.sleep(for: .milliseconds(120))
            XCTAssertNil(phone.primaryTerminal.id, "Never loop on a second timeout")
            // The Mac can already have expired the original display by the time
            // the suspension request arrives. Its queued end precedes the refusal.
            send(.terminal(.permission(true, supportsDisplayResume: true)))
            let expired = try open(second)
            away()
            phone.primaryTerminal.suspendOutput()
            home.clientDidBecomeActive()
            let pending = try XCTUnwrap(phone.primaryTerminal.id)
            XCTAssertNotEqual(expired, pending)
            send(.terminal(.ended(id: expired, reason: timeout)))
            send(.terminal(.ended(id: pending, reason: "terminal.remote.not.open")))
            try await waitUntil { phone.primaryTerminal.id != nil && phone.primaryTerminal.id != pending }
            let reopened = try open(second)
            away()
            phone.primaryTerminal.suspendOutput()
            home.clientDidBecomeActive()
            let confirmed = try XCTUnwrap(phone.primaryTerminal.id)
            XCTAssertNotEqual(reopened, confirmed)
            send(.terminal(.outputFlow(id: confirmed, preservesDisplay: true)))
            send(.terminal(.opened(id: confirmed)))
            send(.terminal(.ended(id: reopened, reason: timeout)))
            XCTAssertEqual(phone.primaryTerminal.id, confirmed, "A late end cannot close a confirmed display")
            send(.terminal(.ended(id: confirmed, reason: "terminal.remote.closed")))
            send(.terminal(.permission(true)))
            // A new tab selected before deferred delivery wins.
            let previous = try open(second)
            away()
            home.clientDidBecomeActive()
            send(.terminal(.ended(id: previous, reason: timeout)))
            let replacement = try open(first)
            try await Task.sleep(for: .milliseconds(120))
            XCTAssertEqual(phone.primaryTerminal.id, replacement)
            XCTAssertEqual(phone.selectedRemoteTerminalTabID, first)
            // Split panes are independent. A stale close cannot affect the new display.
            send(.terminal(.permission(true, supportsSplit: true)))
            phone.openSecondaryTerminal(tabID: second)
            let secondary = try XCTUnwrap(phone.secondaryTerminal)
            let secondID = try XCTUnwrap(secondary.id)
            send(.terminal(.opened(id: secondID)))
            away()
            send(.terminal(.ended(id: secondID, reason: timeout)))
            home.clientDidBecomeActive()
            let newRight = try XCTUnwrap(secondary.id)
            XCTAssertNotEqual(newRight, secondID)
            XCTAssertEqual(phone.primaryTerminal.id, replacement)
            send(.terminal(.ended(id: secondID, reason: timeout)))
            XCTAssertEqual(secondary.id, newRight)
            phone.closeSecondaryTerminal()
            // Removing a tab while away must not route subsequent input to its neighbor.
            away()
            send(.terminal(.tabs([tabs[1]])))
            home.clientDidBecomeActive()
            send(.terminal(.tabs([tabs[1]])))
            XCTAssertNil(phone.selectedRemoteTerminalTabID)
            XCTAssertNil(phone.primaryTerminal.id)
            XCTAssertEqual(phone.terminalState, .closed(L("terminal.remote.tab.ended")))
            let last = try open(second)
            // A permission withdrawal while away is final.
            away()
            send(.terminal(.ended(id: last, reason: timeout)))
            send(.terminal(.permission(false)))
            home.clientDidBecomeActive()
            try await Task.sleep(for: .milliseconds(120))
            XCTAssertFalse(phone.remoteTerminalAllowed)
            XCTAssertNil(phone.primaryTerminal.id)
            XCTAssertEqual(store.offers.count, 1)
            await home.disconnect(peer)
        }
    }
    #else
    func testBackgroundOutputKeepsShellGridAndBothPanesWithoutHoldingThePTY() async throws {
        let store = TestCloudMailbox(sharesAppleAccount: true)
        let (setup, host) = try devices(using: store)
        let peer = host.ownFingerprint
        setup.personalDevices = [PersonalDevice(id: peer, name: "Mac", kind: .mac)]
        let home = OutgoingConnections(setup: setup, localDiscovery: nil, resumePreferences: setup.cloudPreferences,
                                       terminalSuspensionDelay: .milliseconds(100))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await withLoopbackDevices([setup, host], hideMacWindow: true) {
            host.enableAutomaticCloudListening()
            defer { host.stopCloudListening() }
            let phone = try XCTUnwrap(home.connect(to: peer)).model
            let container = try XCTUnwrap(setup.transport.webView.superview)
            container.addSubview(phone.transport.webView)
            try await waitUntil({ phone.terminalChannelReady && host.terminalChannelReady }, timeout: .seconds(25))
            let original = try XCTUnwrap(phone.offerID)
            host.setReceiverTerminalPermissions(enabled: true, allowsInput: true, for: setup.ownFingerprint)
            let workspace = TerminalWorkspace(model: host)
            defer { workspace.closeAll() }
            for _ in 0..<2 {
                _ = try XCTUnwrap(workspace.createLocalTerminalForPeer(in: folder, environment: [
                    "SHELL": "/bin/sh", "HOME": folder.path, "PATH": "/bin:/usr/bin"
                ]))
            }
            let shell = workspace.localTerminals[0], other = workspace.localTerminals[1]
            try await waitUntil { phone.remoteTerminalAllowed && phone.remoteTerminalInputAllowed }
            phone.openTerminal(columns: 96, rows: 31)
            try await waitUntil { phone.terminalState == .active && phone.remoteTerminalTabs.count == 2 }
            phone.selectRemoteTerminalTab(shell.id)
            phone.openSecondaryTerminal(tabID: other.id)
            try await waitUntil { phone.terminalState == .active && phone.secondaryTerminal?.state == .active }
            let primary = phone.primaryTerminal, secondary = try XCTUnwrap(phone.secondaryTerminal)
            let left = try XCTUnwrap(primary.id), right = try XCTUnwrap(secondary.id)
            let leftRevision = primary.display.revision, rightRevision = secondary.display.revision
            var suspended = Set<UUID>()
            let receive = host.transport.onEvent
            host.transport.onEvent = { event in
                if case let .terminal(.suspendOutput(id)) = event { suspended.insert(id) }
                receive?(event)
            }
            home.rememberVisibleTool(.terminal, for: peer)
            // Drain the final prompt so the second pane has no outstanding
            // output when the host receives its suspension request.
            _ = try await secondary.display.snapshot()
            home.clientWillResignActive()
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertTrue(suspended.isEmpty, "Inactive alone must not suspend the display")
            home.clientDidBecomeActive()
            home.clientDidEnterBackground()
            try await waitUntil { suspended == [left, right] }
            XCTAssertTrue(primary.outputSuspended && secondary.outputSuspended)
            XCTAssertTrue(host.remoteTerminalAttached)
            let blocked = Data("printf bad > unexpected\n".utf8)
            phone.sendTerminalInput(blocked)
            try await phone.transport.sendTerminal(.input(id: left, bytes: blocked))
            let command = "stty -echo; stty size > size; saved=survived; " +
                "/usr/bin/awk 'BEGIN {for (i=0;i<40000;i++) print \"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789ab\"}' " +
                "&& printf 'COMPLETE-%s\\n' 40000 && printf ok > done\n"
            shell.sendInput(Data(command.utf8))
            try await waitUntil({ FileManager.default.fileExists(atPath: folder.appendingPathComponent("done").path) },
                                timeout: .seconds(15))
            let size = try String(contentsOf: folder.appendingPathComponent("size"), encoding: .utf8)
            XCTAssertEqual(size.trimmingCharacters(in: .whitespacesAndNewlines), "31 96")
            home.clientDidBecomeActive()
            try await waitUntil { primary.state == .active && secondary.state == .active }
            XCTAssertNotEqual(primary.id, left)
            XCTAssertNotEqual(secondary.id, right)
            XCTAssertNotEqual(primary.display.revision, leftRevision)
            XCTAssertEqual(secondary.display.revision, rightRevision, "Do not replace an unchanged renderer")
            XCTAssertEqual(primary.tabID, shell.id)
            XCTAssertEqual(secondary.tabID, other.id)
            try await phone.transport.sendTerminal(.input(id: left, bytes: blocked))
            phone.sendTerminalInput(Data("printf 'STATE=%s\\n' \"$saved\"; stty size\n".utf8))
            var text = ""
            for _ in 0..<80 where !text.contains("STATE=survived") || !text.contains("31 96") {
                try await Task.sleep(for: .milliseconds(50))
                text = String(decoding: try await primary.display.snapshot(), as: UTF8.self)
            }
            XCTAssertTrue(text.contains("COMPLETE-40000"))
            XCTAssertTrue(text.contains("STATE=survived"))
            XCTAssertTrue(text.contains("31 96"))
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("unexpected").path))
            XCTAssertEqual(phone.offerID, original)
            XCTAssertEqual(store.offers.count, 1)
            home.clientDidEnterBackground()
            try await waitUntil { suspended.count == 4 }
            host.setReceiverTerminalEnabled(false, for: setup.ownFingerprint)
            try await waitUntil { !phone.remoteTerminalAllowed && !host.remoteTerminalAttached }
            home.clientDidBecomeActive()
            XCTAssertNil(primary.id)
            XCTAssertNil(secondary.id)
            XCTAssertEqual(shell.state, .active)
            await home.disconnect(peer)
        }
    }

    func testRecoveringHiddenTerminalChannelLeavesTheScreenInPlace() async throws {
        let store = TestCloudMailbox()
        let (setup, host) = try devices(using: store)
        let peer = host.ownFingerprint
        setup.personalDevices = [PersonalDevice(id: peer, name: "Mac", kind: .mac)]
        let home = OutgoingConnections(setup: setup, localDiscovery: nil, resumePreferences: setup.cloudPreferences)
        try await withLoopbackDevices([setup, host], hideMacWindow: true) {
            host.setReceiverTerminalPermissions(enabled: true, allowsInput: true, for: setup.ownFingerprint)
            host.enableAutomaticCloudListening()
            defer { host.stopCloudListening() }
            let viewer = try XCTUnwrap(home.connect(to: peer)).model
            let container = try XCTUnwrap(setup.transport.webView.superview)
            container.addSubview(viewer.transport.webView)
            try await waitUntil({ viewer.remoteTerminalAllowed && host.terminalChannelReady }, timeout: .seconds(25))
            var requests = 0
            host.setRegisteredScreenDisplay(1) { _, _ in requests += 1 }
            try await waitUntil { viewer.remoteScreenAvailable }
            let screen = try await viewer.openRegisteredScreen()
            try await waitUntil { requests == 1 }
            home.rememberVisibleTool(.screen, for: peer)
            home.clientDidEnterBackground()
            await host.transport.closeTerminalChannel(allowRecovery: true)
            try await waitUntil { !viewer.terminalChannelReady && !host.terminalChannelReady }
            home.clientDidBecomeActive()
            try await waitUntil { viewer.terminalChannelReady && viewer.remoteTerminalAllowed }
            XCTAssertTrue(screen === viewer.registeredScreen)
            XCTAssertEqual(requests, 1)
            XCTAssertEqual(store.offers.count, 1)
            XCTAssertNil(viewer.authorizedTerminalReturn)
            XCTAssertNil(viewer.preferredTerminalTabOnReconnect)
            XCTAssertNil(viewer.primaryTerminal.id)
            XCTAssertFalse(viewer.remoteTerminalTabsAvailable)
            await home.disconnect(peer)
        }
    }

    func testResumingVanishedShellRequestsOnlyExistingTabs() async throws {
        let (phone, host) = try devices(using: TestCloudMailbox())
        ConnectionRoute.apns.setEnabled(false, in: host.cloudPreferences)
        try await withLoopbackDevices([phone, host], hideMacWindow: true) {
            var created = 0
            host.onPrepareLocalTerminal = { created += 1 }
            host.setReceiverTerminalPermissions(enabled: true, allowsInput: true, for: phone.ownFingerprint)
            host.enableAutomaticCloudListening()
            defer { host.stopCloudListening() }
            phone.connectUsingCloud()
            try await waitUntil({ phone.remoteTerminalAllowed && phone.terminalChannelReady }, timeout: .seconds(25))
            XCTAssertTrue(phone.supportsDisplayResume)
            phone.preferredTerminalTabOnReconnect = UUID()
            phone.openTerminal(columns: 80, rows: 24)
            try await waitUntil { phone.remoteTerminalTabsAvailable }
            XCTAssertEqual(created, 0)
            XCTAssertNil(phone.selectedRemoteTerminalTabID)
            XCTAssertEqual(phone.terminalState, .closed(L("terminal.remote.tab.ended")))
            await phone.reset()
        }
    }

    func testImmediateRegisteredScreenReloadKeepsConnectionAndGrant() async throws {
        let store = TestCloudMailbox()
        let (viewer, host) = try devices(using: store)
        try await withLoopbackDevices([viewer, host], hideMacWindow: true) {
            host.enableAutomaticCloudListening()
            defer { host.stopCloudListening() }
            viewer.connectUsingCloud()
            try await waitUntil({ viewer.terminalChannelReady && host.terminalChannelReady }, timeout: .seconds(25))
            let connection = try XCTUnwrap(viewer.offerID)
            var requests = 0
            host.setRegisteredScreenDisplay(1) { _, _ in requests += 1 }
            try await waitUntil { viewer.remoteScreenAvailable }
            for index in 1...5 {
                let screen = try await viewer.openRegisteredScreen()
                try await waitUntil { requests == index }
                XCTAssertEqual(screen.registeredScreenID, host.registeredScreen?.registeredScreenID)
                XCTAssertEqual(screen.phase, .connected)
                XCTAssertEqual(viewer.offerID, connection)
                XCTAssertTrue(viewer.terminalChannelReady)
                viewer.closeRegisteredScreen(screen)
            }
            try await waitUntil { host.registeredScreen == nil }
            XCTAssertEqual(store.offers.count, 1)
            await viewer.reset()
        }
    }

    func testHostDisconnectRejectsHandoffButAllowsNewManualConnection() async throws {
        let store = TestCloudMailbox()
        let (setup, host) = try devices(using: store)
        let peer = host.ownFingerprint
        let addresses = try localHotspotFixture()
        for side in [setup, host] {
            ConnectionRoute.lan.setEnabled(true, in: side.cloudPreferences)
            ConnectionRoute.icloud.setEnabled(false, in: side.cloudPreferences)
            ConnectionRoute.apns.setEnabled(false, in: side.cloudPreferences)
        }
        host.enableConcurrentRegisteredReception()
        var offers = 0
        let discovery = OutgoingConnections.LocalDiscovery(availableRoutes: { [.sameNetwork] }, connect: { link, route in
            await link.model.connectUsingLocal(to: peer, addresses: addresses, route: route) { token in
                offers += 1
                link.model.localOfferDidSend(token)
                return try await host.answerLocalOffer(token, addresses: addresses, route: route)
            }
        })
        let home = OutgoingConnections(setup: setup, localDiscovery: discovery, resumePreferences: setup.cloudPreferences)
        try await withLoopbackDevices([setup, host], hideMacWindow: true) {
            let container = try XCTUnwrap(host.transport.webView.superview)
            let mount = host.$incomingRegisteredSessions.sink { sessions in
                for session in sessions where session.transport.webView.superview == nil {
                    container.addSubview(session.transport.webView)
                }
            }
            defer { mount.cancel() }
            let link = try XCTUnwrap(home.connect(to: peer))
            container.addSubview(link.model.transport.webView)
            try await waitUntil({
                link.model.phase == .connected &&
                    host.incomingRegisteredSession(for: setup.ownFingerprint)?.phase == .connected
            }, timeout: .seconds(20))
            let original = try XCTUnwrap(link.model.offerID)
            XCTAssertEqual(offers, 1)
            host.setReceiverTerminalEnabled(true, for: setup.ownFingerprint)
            try await waitUntil { link.model.remoteTerminalAllowed }
            home.rememberVisibleTool(.terminal, for: peer)
            home.clientWillResignActive()
            home.clientDidEnterBackground()
            home.clientDidBecomeActive()

            await host.disconnectRegisteredDevice(setup.ownFingerprint)
            try await waitUntil({ link.model.phase == .ended && !home.isStartingConnection(to: peer) },
                                timeout: .seconds(12))
            XCTAssertNil(host.incomingRegisteredSession(for: setup.ownFingerprint))
            XCTAssertEqual(offers, 2)
            XCTAssertEqual(link.model.connectionRejectionReason, .endedByHost)
            XCTAssertNil(home.retryingVisibleToolFor)
            let nextLaunch = OutgoingConnections(setup: setup, localDiscovery: discovery, resumePreferences: setup.cloudPreferences)
            XCTAssertNil(nextLaunch.restoreVisibleTool())
            // An operator can still initiate a fresh connection without a replacement ID.
            XCTAssertNotNil(home.connect(to: peer))
            try await waitUntil({ link.model.phase == .connected &&
                host.incomingRegisteredSession(for: setup.ownFingerprint)?.phase == .connected
            }, timeout: .seconds(20))
            XCTAssertNotEqual(link.model.offerID, original)
            XCTAssertNil(link.model.replacingConnectionID)
            XCTAssertEqual(offers, 3)
            XCTAssertTrue(store.offers.isEmpty)
            await home.disconnect(peer)
        }
    }
    #endif
}
