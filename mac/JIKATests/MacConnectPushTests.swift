import AppKit
import CryptoKit
import Vision
import SwiftUI
import UserNotifications
import XCTest
@testable import JIKA

@MainActor
final class MacConnectPushTests: XCTestCase {
    func testBannersValidateThePayloadAndOnlyConnectionRequestsOfferRejection() throws {
        typealias Category = MacConnectionNotice.Category
        let session = UUID()
        func payload(_ category: Category, _ kind: String?) -> [String: Any] {
            var info: [String: Any] = ["aps": ["category": category.rawValue],
                                      "s": "PLS1.sample", "session": session.uuidString]
            if let kind { info["kind"] = kind }
            return info
        }
        XCTAssertEqual(MacConnectionNotice(info: payload(.connectionRequest, nil)), .connectionRequest("PLS1.sample"))
        XCTAssertEqual(MacConnectionNotice(info: payload(.connectionReply, "answer")), .connectionReply(session))
        XCTAssertEqual(MacConnectionNotice(info: payload(.registrationReply, "enrollment-reply")), .registrationReply)
        XCTAssertNil(MacConnectionNotice(info: ["s": "PLS1.sample"]))
        XCTAssertNil(MacConnectionNotice(info: ["aps": ["category": Category.connectionRequest.rawValue], "s": "invalid"]))
        XCTAssertNil(MacConnectionNotice(info: payload(.connectionRequest, "answer")))
        XCTAssertNil(MacConnectionNotice(info: payload(.guestRequest, nil)))
        XCTAssertNil(MacConnectionNotice(info: payload(.registrationReply, "answer")))

        let host = try identity()
        for mode in [KeyExchangeMode.registration, .guest] {
            for method in [KeyRegistrationMethod.qr, .code] {
                let invite = try KeyExchangeBridge.makeInvite(identity: host, token: String(repeating: "af", count: 32),
                    environment: "sandbox", gatewayURL: APNSGateway.serviceURL(for: "sandbox"),
                    mode: mode, guestCode: mode == .guest ? "JGI2.test" : nil, method: method)
                let request = try KeyExchangeBridge.request(invite: invite, attempt: UUID(),
                    op: invite.supportsBilateralPush ? "enroll" : "channel-offer", identity: nil, frame: "YWJj")
                let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
                let category: Category = mode == .guest ? .guestRequest : .registrationRequest
                var info: [String: Any] = ["aps": ["category": category.rawValue], "frame": "YWJj", "x": try XCTUnwrap(wire["proof"])]
                XCTAssertEqual(MacConnectionNotice(info: info), mode == .guest ? .guestRequest : .registrationRequest)
                info["aps"] = ["category": Category.connectionRequest.rawValue]
                XCTAssertNil(MacConnectionNotice(info: info))
            }
        }

        let categories = MacConnectionNotice.categories
        XCTAssertEqual(Set(categories.map(\.identifier)), Set(Category.allCases.map(\.rawValue)))
        for category in categories {
            let actions = category.actions
            let expected = category.identifier == Category.connectionRequest.rawValue
                ? [MacConnectionNotice.reviewID, MacConnectionNotice.rejectID] : [MacConnectionNotice.reviewID]
            XCTAssertEqual(actions.map(\.identifier), expected)
            XCTAssertTrue(actions[0].options.contains(.foreground))
            if let reject = actions.first(where: { $0.identifier == MacConnectionNotice.rejectID }) {
                XCTAssertTrue(reject.options.contains(.authenticationRequired))
                XCTAssertTrue(reject.options.contains(.destructive))
            }
        }
    }

    func testVisibleDeliveryStartsProcessingOnceWithoutOpeningAWindow() async throws {
        let local = try identity()
        let defaults = try preferences()
        let setup = SessionModel(role: .mac, identityProvider: { local }, cloudPreferences: defaults,
                                 pushRouteStore: TestPushRoutes())
        let delegate = JIKAAppDelegate(model: setup, preferences: defaults)
        let info: [String: Any] = ["aps": ["category": MacConnectionNotice.Category.connectionRequest.rawValue],
                                   "s": "PLS1.test"]
        delegate.application(NSApp, didReceiveRemoteNotification: info)
        XCTAssertEqual(delegate.presentationOptions(for: info), [.banner, .list])
        let deadline = ContinuousClock.now + .seconds(2)
        while setup.pushProgress.attempts.isEmpty && ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertEqual(setup.pushProgress.attempts.count, 1)
        XCTAssertEqual(setup.pushProgress.attempts.first?.stage, .waitingForToken)
        XCTAssertFalse(NSApp.windows.contains { $0.delegate === delegate })
    }

    func testReviewOpensTheRelevantPageWithoutReplayingAnyNotification() async throws {
        let local = try identity()
        let defaults = try preferences()
        let setup = SessionModel(role: .mac, identityProvider: { local }, cloudPreferences: defaults,
                                 pushRouteStore: TestPushRoutes())
        let autosave = "JIKA.PushReviewTest." + UUID().uuidString
        defer { NSWindow.removeFrame(usingName: autosave + ".v2") }
        let delegate = JIKAAppDelegate(model: setup, windowAutosaveName: autosave, preferences: defaults)
        let signal = "PLS1.old-notification"
        let destinations: [(MacConnectionNotice, MacDestination)] = [
            (.connectionRequest(signal), .incomingPush(signal)), (.registrationRequest, .permissions),
            (.registrationReply, .permissions), (.connectionReply(UUID()), .permissions),
            (.guestRequest, .inviteGuest), (.guestReply, .connectGuest)
        ]
        for (notice, destination) in destinations {
            for action in [UNNotificationDefaultActionIdentifier, MacConnectionNotice.reviewID] {
                await delegate.handleConnectionAction(action, notice: notice)
                let window = try XCTUnwrap(NSApp.windows.compactMap { $0 as? UnifiedWorkspaceWindow }.first { $0.delegate === delegate })
                defer { window.orderOut(nil) }
                XCTAssertEqual(window.navigation.page, .home)
                XCTAssertEqual(window.navigation.destination, destination)
                XCTAssertFalse(window.workspace.hasTabs)
                XCTAssertTrue(setup.pushProgress.attempts.isEmpty)
                XCTAssertEqual(setup.phase, .idle)
                window.navigation.showPreferences(.general)
                await delegate.handleConnectionAction(UNNotificationDismissActionIdentifier, notice: notice)
                XCTAssertEqual(window.navigation.page, .settings)
            }
        }
    }

    func testConnectionListIncludesPushOnlyAndDualRouteMacsOnce() throws {
        let client = try identity()
        let pushHost = try identity()
        let dualHost = try identity()
        let incomingPeer = try identity()
        let routes = TestPushRoutes()
        for host in [pushHost, dualHost] {
            let grants = try register(client: client, host: host)
            try routes.save(grants.outgoing)
        }
        try routes.save(register(client: incomingPeer, host: client).incoming)
        let setup = SessionModel(role: .mac, identityProvider: { client }, cloudPreferences: try preferences(), pushRouteStore: routes)
        setup.personalDevices = [PersonalDevice(id: dualHost.fingerprint, name: "DualMac", kind: .mac)]
        let hosts = OutgoingConnections(setup: setup, localDiscovery: nil).visibleTargets
        XCTAssertEqual(Set(hosts.map(\.id)), [pushHost.fingerprint, dualHost.fingerprint])
        XCTAssertEqual(hosts.count, 2)
        XCTAssertFalse(hosts.contains { $0.id == incomingPeer.fingerprint })
        let connections = MacConnections(setup: setup)
        XCTAssertEqual(Set(connections.pairedMacs.map(\.id)), [pushHost.fingerprint, dualHost.fingerprint])
        setup.cloudPreferences.set(false, forKey: ConnectionRoute.apns.preferenceKey)
        XCTAssertEqual(Set(connections.pairedMacs.map(\.id)), [pushHost.fingerprint, dualHost.fingerprint])
        setup.cloudPreferences.set(true, forKey: ConnectionRoute.apns.preferenceKey)
        XCTAssertTrue(setup.canConnectUsingPush(to: pushHost.fingerprint))
        XCTAssertTrue(setup.canConnectUsingPush(to: dualHost.fingerprint))
        XCTAssertTrue(hosts.first { $0.id == dualHost.fingerprint }?.canConnectUsingCloud == true)
        XCTAssertEqual(setup.preferredOutgoingSignaling(for: dualHost.fingerprint), .cloud)
        XCTAssertEqual(setup.preferredOutgoingSignaling(for: pushHost.fingerprint), .push)
    }

    func testDebugLogIsLastInSettingsAndOpensTheNativeSavePanel() async throws {
        XCTAssertEqual(MacPreferencesSection.allCases, [.connection, .terminal, .screen, .mcp, .general, .debugLog])
        let local = try identity()
        let setup = SessionModel(role: .mac, identityProvider: { local }, cloudPreferences: try preferences(),
                                 pushRouteStore: TestPushRoutes())
        let navigation = MacWorkspaceNavigation()
        navigation.showPreferences(.general)
        let root = MacUnifiedView(model: setup,
                                  connections: MacConnections(setup: setup), guestReception: MacGuestReception(),
                                  navigation: navigation, openTerminal: { _, _ in })
        let size = NSSize(width: 820, height: 540)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let controller = NSHostingController(rootView: root)
        controller.sizingOptions = []
        window.contentViewController = controller
        window.setContentSize(size)
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(200))
        try click(label(L("debug.log.title"), in: window), in: window)
        let deadline = ContinuousClock.now + .seconds(3)
        while navigation.preferences != .debugLog && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(navigation.preferences, .debugLog)
        try click(label(L("debug.log.save"), in: window), in: window)
        let panelDeadline = ContinuousClock.now + .seconds(5)
        while window.attachedSheet == nil && ContinuousClock.now < panelDeadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        let panel = try XCTUnwrap(window.attachedSheet as? NSSavePanel)
        defer { if panel.isVisible { panel.cancel(nil) } }
        let filename = try XCTUnwrap(panel.url).lastPathComponent
        XCTAssertTrue(filename.hasPrefix("JIKA-debug-"), filename)
        XCTAssertTrue(filename.hasSuffix(".txt"), filename)
    }

    func testDirectStatusNamesTheNetworkThatQualifies() throws {
        var rules = LANConnectionRules()
        rules.isEnabled = true
        rules.addSSID("home-5G")
        let onListedWiFi = LANDirectStatus(allowed: true, currentSSIDs: ["home-5G"], rules: rules)
        XCTAssertEqual(onListedWiFi, .wifi("home-5G"))
        XCTAssertTrue(onListedWiFi.qualifies)
        // A listed gateway qualifies a network whose Wi-Fi name is not on the list, or that has none.
        XCTAssertEqual(LANDirectStatus(allowed: true, currentSSIDs: ["cafe"], rules: rules), .network)
        XCTAssertEqual(LANDirectStatus(allowed: true, currentSSIDs: [], rules: rules), .network)
        let elsewhere = LANDirectStatus(allowed: false, currentSSIDs: ["cafe"], rules: rules)
        XCTAssertEqual(elsewhere, .unlistedWiFi("cafe"))
        XCTAssertFalse(elsewhere.qualifies)
        XCTAssertEqual(LANDirectStatus(allowed: false, currentSSIDs: [], rules: rules), .unavailable)
        // The monitor decides. A listed name alone does not claim that a direct connection works.
        XCTAssertEqual(LANDirectStatus(allowed: false, currentSSIDs: ["home-5G"], rules: rules), .unavailable)
    }

    func testNetworkListStaysFoldedUntilDirectConnectionsAreOn() async throws {
        let controller = NSHostingController(rootView: Form {
            LANConnectionSettings { EmptyView() }
        }.formStyle(.grouped))
        controller.sizingOptions = []
        let window = NSWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.setContentSize(NSSize(width: 660, height: 620))
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(300))

        _ = try label(L("lan.direct.enabled"), in: window)
        // The list follows the app-wide switch, which this test leaves as it found it.
        if LANConnectionMonitor.shared.rules.isEnabled {
            _ = try label(L("lan.manual.add"), in: window)
        } else {
            XCTAssertFalse(try isShowing(L("lan.manual.add"), in: window))
            XCTAssertFalse(try isShowing(L("lan.gateway.access"), in: window))
        }
        // Manual entry opens only on request, so its type picker is hidden either way.
        XCTAssertFalse(try isShowing(L("lan.entry.type"), in: window))
    }

    func testHelpMenuOpensTheSiteAndThePrivacyPolicy() throws {
        let local = try identity()
        let defaults = try preferences()
        let setup = SessionModel(role: .mac, identityProvider: { local }, cloudPreferences: defaults,
                                 pushRouteStore: TestPushRoutes())
        let delegate = JIKAAppDelegate(model: setup, preferences: defaults)
        let oldMenu = NSApp.mainMenu, oldWindows = NSApp.windowsMenu, oldServices = NSApp.servicesMenu
        let oldHelp = NSApp.helpMenu
        defer {
            NSApp.windowsMenu = oldWindows
            NSApp.servicesMenu = oldServices
            NSApp.helpMenu = oldHelp
            NSApp.mainMenu = oldMenu
        }
        delegate.installMainMenu()
        let help = try XCTUnwrap(NSApp.mainMenu?.item(withTitle: L("menu.help"))?.submenu)
        XCTAssertTrue(NSApp.helpMenu === help)
        for title in [L("about.support"), L("about.privacy")] {
            let item = try XCTUnwrap(help.item(withTitle: title), title)
            XCTAssertTrue(item.target === delegate)
            XCTAssertTrue(delegate.validateMenuItem(item))
        }
        XCTAssertEqual(JIKALinks.site(for: Locale(identifier: "ja_JP")).absoluteString, "https://jika.hideden.dev/")
        XCTAssertEqual(JIKALinks.site(for: Locale(identifier: "en_US")).absoluteString, "https://jika.hideden.dev/en/")
        XCTAssertEqual(JIKALinks.privacy(for: Locale(identifier: "ja_JP")).absoluteString, "https://jika.hideden.dev/privacy/")
        XCTAssertEqual(JIKALinks.privacy(for: Locale(identifier: "fr_FR")).absoluteString, "https://jika.hideden.dev/en/privacy/")
        XCTAssertEqual(JIKALinks.docs(for: Locale(identifier: "ja_JP")).absoluteString, "https://jika.hideden.dev/docs/")
    }

    func testAddButtonOpensRegistrationWithQRAndInvitationCodeChoices() async throws {
        let local = try identity()
        let setup = SessionModel(role: .mac, identityProvider: { local }, cloudPreferences: try preferences(),
                                 pushRouteStore: TestPushRoutes())
        let connections = MacConnections(setup: setup)
        let navigation = MacWorkspaceNavigation()
        navigation.show(.macConnections)
        let root = MacUnifiedView(model: setup, connections: connections,
                               guestReception: MacGuestReception(), navigation: navigation, openTerminal: { _, _ in })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 820, height: 540),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let autosave = "JIKA.AddMacTest." + UUID().uuidString
        defer { if let sheet = window.attachedSheet { window.endSheet(sheet) }; window.close()
            NSWindow.removeFrame(usingName: autosave + ".v2")
        }
        window.configureContent(root, defaultSize: NSSize(width: 820, height: 540),
                                minimumSize: NSSize(width: 440, height: 480), autosaveName: autosave)
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(200))
        let addMac = try label(L("pairing.add.mac"), in: window)
        try click(addMac, in: window)
        let deadline = ContinuousClock.now + .seconds(3)
        while window.attachedSheet == nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
        let sheet = try XCTUnwrap(window.attachedSheet)
        try await Task.sleep(for: .milliseconds(350))
        _ = try label(L("qr.scan.action"), in: sheet)
        let code = try label(L("invitation.code.title"), in: sheet)
        try click(code, in: sheet)
        try await Task.sleep(for: .milliseconds(250))
        _ = try label(L("invitation.code.paste"), in: sheet)
        let manual = try label(L("exchange.code.enter"), in: sheet)
        try click(manual, in: sheet)
        try await Task.sleep(for: .milliseconds(300))
        _ = try label(L("pairing.code.verify"), in: sheet)
        XCTAssertNil(setup.pushPairingQR)
        XCTAssertTrue(setup.registeredPeerFingerprints.isEmpty)
    }

    func testMacConnectionListOpensDeviceDetailsAtBothWindowWidths() async throws {
        let local = try identity()
        let studio = try identity()
        try local.pair(with: studio.pairingCode)
        let setup = SessionModel(role: .mac, identityProvider: { local }, cloudPreferences: try preferences(),
                                 pushRouteStore: TestPushRoutes())
        setup.personalDevices = [
            PersonalDevice(id: studio.fingerprint, name: "Mac Studio", kind: .mac),
            PersonalDevice(id: try identity().fingerprint, name: "MacBook Air", kind: .mac),
            PersonalDevice(id: try identity().fingerprint, name: "Mac mini", kind: .mac)
        ]
        let navigation = MacWorkspaceNavigation()
        let root = MacUnifiedView(model: setup, connections: MacConnections(setup: setup),
                                  guestReception: MacGuestReception(), navigation: navigation, openTerminal: { _, _ in })
        let sizes = [NSSize(width: 940, height: 540), NSSize(width: 540, height: 440)]
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: sizes[0]),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let controller = NSHostingController(rootView: root)
        controller.sizingOptions = []
        window.contentViewController = controller
        window.setContentSize(sizes[0])
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(200))
        try click(label(L("connection.connect.other.mac"), in: window), in: window)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(navigation.destination, .macConnections)

        for (size, appearance) in zip(sizes, [NSAppearance.Name.aqua, .darkAqua]) {
            window.appearance = NSAppearance(named: appearance)
            window.setContentSize(size)
            try await Task.sleep(for: .milliseconds(150))
            _ = try label(L("pairing.add.mac"), in: window)
            _ = try label("MacBook Air", in: window)
            _ = try label("Mac mini", in: window)
            if size == sizes[0] {
                _ = try label(L("connection.state.disconnected"), in: window)
                _ = try label(L("connection.state.unregistered"), in: window)
            }
            try attachImage(of: window, named: "mac-connections-\(Int(size.width))")

            try click(label("Mac Studio", in: window), in: window)
            try await Task.sleep(for: .milliseconds(150))
            XCTAssertEqual(navigation.destination, .device(studio.fingerprint))
            _ = try label(L("mcp.list.expose"), in: window)
            _ = try label(L("mcp.device.permissions"), in: window)
            _ = try label(L("connection.connect.mac"), in: window)
            _ = try label(L("mcp.destination.settings"), in: window)
            try attachImage(of: window, named: "mac-paired-detail-\(Int(size.width))")
            if size == sizes[0] {
                try click(label(L("mcp.device.permissions"), in: window), in: window)
                let deadline = ContinuousClock.now + .seconds(3)
                while window.attachedSheet == nil && ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(25))
                }
                let sheet = try XCTUnwrap(window.attachedSheet)
                try await Task.sleep(for: .milliseconds(200))
                try attachImage(of: sheet, named: "mac-mcp-device-permissions")
                _ = try label(L("mcp.access.upload"), in: sheet)
                _ = try label(L("mcp.access.terminalinput"), in: sheet)
                try click(label(L("action.done"), in: sheet), in: sheet)
                try await Task.sleep(for: .milliseconds(250))
                XCTAssertNil(window.attachedSheet)

                // The Gatekeeper check for files from this Mac closes the device settings.
                func scrollViews(in view: NSView) -> [NSScrollView] {
                    (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews(in:))
                }
                let detail = try XCTUnwrap(scrollViews(in: try XCTUnwrap(window.contentView))
                    .max { $0.documentView?.frame.height ?? 0 < $1.documentView?.frame.height ?? 0 })
                let document = try XCTUnwrap(detail.documentView)
                document.scroll(NSPoint(x: 0, y: document.isFlipped ? document.frame.height : 0))
                try await Task.sleep(for: .milliseconds(200))
                _ = try label(L("files.gatekeeper.check"), in: window)
                try attachImage(of: window, named: "mac-paired-detail-gatekeeper")
            }
            try click(label(L("connection.connect.other.mac"), in: window), in: window)
            try await Task.sleep(for: .milliseconds(150))
            XCTAssertEqual(navigation.destination, .macConnections)
        }
    }

    func testSidebarOpensTheSelectedDeviceAndInvitationMethod() async throws {
        let owner = try identity()
        let routes = TestPushRoutes()
        let preferences = try preferences()
        var roster: [PersonalDevice] = []
        for name in ["hideden-duo", "hideden-ipad"] {
            let phone = try identity()
            try routes.save(register(client: phone, host: owner).incoming)
            roster.append(PersonalDevice(id: phone.fingerprint, name: name, kind: .phone))
        }
        for name in ["hideden-macbook", "hideden-macmini", "hideden-work"] {
            let mac = try identity()
            try routes.save(register(client: owner, host: mac).outgoing)
            roster.append(PersonalDevice(id: mac.fingerprint, name: name, kind: .mac))
        }
        let setup = SessionModel(role: .mac, identityProvider: { owner }, cloudPreferences: preferences, pushRouteStore: routes)
        setup.personalDevices = roster
        setup.updatePushDeviceToken(Data(repeating: 0x12, count: 32))
        let connections = MacConnections(setup: setup)
        let guests = MacGuestReception(preferences: preferences)
        let navigation = MacWorkspaceNavigation()
        let root = MacUnifiedView(model: setup, connections: connections, guestReception: guests,
                                  navigation: navigation, openTerminal: { _, _ in })
        let controller = NSHostingController(rootView: root)
        controller.sizingOptions = []
        let window = NSWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            for entry in guests.entries { guests.remove(entry) }
            setup.cancelKeyRegistration()
            window.close()
        }
        window.setContentSize(NSSize(width: 1040, height: 790))
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(200))
        let sidebar = CGRect(x: 0, y: 0, width: 0.25, height: 1)
        let detail = CGRect(x: 0.25, y: 0, width: 0.75, height: 1)
        func select(_ name: String, region: CGRect) async throws {
            try click(label(name, in: window, region: region), in: window)
            try await Task.sleep(for: .milliseconds(200))
        }
        XCTAssertEqual(connections.permissionDevices.count, 2)
        XCTAssertEqual(connections.pairedMacs.count, 3)
        try await select(roster[0].name, region: detail)
        XCTAssertEqual(navigation.destination, .permissionDevice(roster[0].id))
        _ = try label(L("pairing.fingerprint.title"), in: window, region: detail)
        _ = try label(L("pairing.unpair"), in: window, region: detail)

        let content = try XCTUnwrap(window.contentView)
        let bitmap = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds))
        content.cacheDisplay(in: content.bounds, to: bitmap)
        let screenshot = XCTAttachment(data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])),
                                      uniformTypeIdentifier: "public.png")
        screenshot.name = "mac-sidebar-device-detail"
        screenshot.lifetime = .keepAlways
        add(screenshot)

        try await select(L("pairing.paired"), region: sidebar)
        XCTAssertEqual(navigation.destination, .pairedMacs)
        _ = try label(L("mcp.list.expose"), in: window, region: detail)
        try attachImage(of: window, named: "paired-macs-mcp-exposure")
        window.setContentSize(NSSize(width: 460, height: 560))
        try await Task.sleep(for: .milliseconds(150))
        _ = try label(roster[4].name, in: window)
        _ = try label(L("device.search"), in: window)
        try attachImage(of: window, named: "paired-macs-compact")
        window.setContentSize(NSSize(width: 1040, height: 790))
        try await Task.sleep(for: .milliseconds(150))
        try await select(roster[4].name, region: detail)
        XCTAssertEqual(navigation.destination, .device(roster[4].id))
        _ = try label(L("mcp.device.permissions"), in: window, region: detail)
        _ = try label(L("mcp.viewer.incoming"), in: window, region: detail)
        _ = try label(L("connection.connect"), in: window, region: detail)
        try attachImage(of: window, named: "paired-mac-device-settings")
        let guestSection = CGRect(x: 0, y: 0, width: sidebar.width, height: 0.65)
        try await select(L("guest.invite.action"), region: guestSection)
        try await select(L("exchange.manual.receive"), region: sidebar)
        XCTAssertEqual(navigation.destination, .guestInvitation(.manual))
        XCTAssertNotNil(guests.pending(.manual))
        try await select(L("guest.invite.action"), region: guestSection)
        try await select(L("device.add.new"), region: sidebar)
        try await select(L("invitation.code.issue"), region: sidebar)
        XCTAssertNotNil(window.attachedSheet)
        XCTAssertNotNil(setup.registrationCode)
        XCTAssertNil(setup.pushPairingQR)
    }

    func testSelectedDeviceDetailsFollowALiveMacConnection() async throws {
        let cloud = TestCloudMailbox()
        let stun = try LoopbackSTUN()
        defer { stun.stop() }
        let host = try identity()
        let client = try identity()
        let grants = try register(client: client, host: host)
        let hostRoutes = TestPushRoutes()
        try hostRoutes.save(grants.incoming)
        let receiver = SessionModel(role: .mac, identityProvider: { host }, cloudStore: cloud,
                                   cloudPollInterval: .milliseconds(25), cloudPreferences: try preferences(), pushRouteStore: hostRoutes)
        let viewerPreferences = try preferences()
        ConnectionRoute.lan.setEnabled(false, in: viewerPreferences)
        let viewer = SessionModel(role: .mac, identityProvider: { client }, cloudStore: cloud,
                                 cloudPollInterval: .milliseconds(25), cloudPreferences: viewerPreferences, pushRouteStore: TestPushRoutes())
        receiver.stunAddress = stun.url
        viewer.stunAddress = stun.url
        receiver.personalDevices = [PersonalDevice(id: client.fingerprint, name: "Client Mac", kind: .mac)]
        viewer.personalDevices = [PersonalDevice(id: host.fingerprint, name: "Host Mac", kind: .mac)]
        func window(_ model: SessionModel, _ connections: MacConnections, at destination: MacDestination) -> NSWindow {
            let navigation = MacWorkspaceNavigation()
            navigation.show(destination)
            let root = MacUnifiedView(model: model, connections: connections, guestReception: MacGuestReception(),
                                      navigation: navigation, openTerminal: { _, _ in })
            let controller = NSHostingController(rootView: root)
            controller.sizingOptions = []
            let window = NSWindow(contentViewController: controller)
            window.isReleasedWhenClosed = false
            window.setContentSize(NSSize(width: 940, height: 660))
            window.orderFront(nil)
            return window
        }
        let hostWindow = window(receiver, MacConnections(setup: receiver), at: .permissionDevice(client.fingerprint))
        let connections = MacConnections(setup: viewer)
        let viewerWindow = window(viewer, connections, at: .pairedMacs)
        defer { receiver.stopCloudListening(); hostWindow.close(); viewerWindow.close() }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try receiver.setSharedFolder(folder, access: .readOnly, for: client.fingerprint)
        receiver.setBrowserAllowed(true, for: client.fingerprint)
        receiver.enableConcurrentRegisteredReception()
        receiver.enableAutomaticCloudListening()
        viewerWindow.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(200))
        let device = try label("Host Mac", in: viewerWindow, region: CGRect(x: 0.25, y: 0, width: 0.75, height: 1))
        let height = try XCTUnwrap(viewerWindow.contentView).bounds.height
        let rowAction = CGRect(x: 0.8, y: (device.y - 26) / height, width: 0.2, height: 42 / height)
        try click(label(L("connection.connect"), in: viewerWindow, region: rowAction), in: viewerWindow)
        let startDeadline = ContinuousClock.now + .seconds(3)
        while connections.registered.link(for: host.fingerprint) == nil && ContinuousClock.now < startDeadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        let link = try XCTUnwrap(connections.registered.link(for: host.fingerprint))
        let deadline = ContinuousClock.now + .seconds(20)
        while link.model.phase != .connected || receiver.incomingRegisteredSession(for: client.fingerprint)?.registeredScreenPeer != client.fingerprint {
            guard ContinuousClock.now < deadline else {
                XCTFail(link.model.error ?? "The local test devices did not connect")
                await connections.registered.disconnect(host.fingerprint)
                return
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        try await Task.sleep(for: .milliseconds(250))
        let content = CGRect(x: 0.27, y: 0, width: 0.73, height: 1)
        for window in [hostWindow, viewerWindow] {
            _ = try label(L("connection.details.title"), in: window, region: content)
            _ = try label(L("connection.disconnect"), in: window, region: content)
        }
        let workspace = connections.terminalWorkspace
        let grantsDeadline = ContinuousClock.now + .seconds(4)
        while workspace.toolDestinations.map(\.kind) != [.browser, .files], ContinuousClock.now < grantsDeadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(workspace.toolDestinations.map(\.kind), [.browser, .files])
        XCTAssertTrue(workspace.remoteDestinations.isEmpty)
        let visibleWindows = Set(NSApp.windows.filter(\.isVisible).map(\.windowNumber))
        workspace.showingNewTabDestinations = true
        try await Task.sleep(for: .milliseconds(250))
        let menu = try XCTUnwrap(NSApp.windows.first { $0.isVisible && !visibleWindows.contains($0.windowNumber) })
        _ = try label(L("browser.open.action"), in: menu)
        try click(label(L("files.sharing.open"), in: menu), in: menu)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(workspace.selectedTab?.tool?.kind, .files)
        XCTAssertEqual(workspace.toolDestinations.map(\.kind), [.browser])
        let tab = try XCTUnwrap(workspace.selectedTabID)
        workspace.closeTab(tab)
        XCTAssertEqual(workspace.toolDestinations.map(\.kind), [.browser, .files])
        await connections.registered.disconnect(host.fingerprint)
        try await Task.sleep(for: .milliseconds(250))
        _ = try label(L("connection.state.disconnected"), in: viewerWindow, region: content)
    }

    private func attachImage(of window: NSWindow, named name: String) throws {
        let content = try XCTUnwrap(window.contentView)
        let bitmap = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds))
        content.cacheDisplay(in: content.bounds, to: bitmap)
        let attachment = XCTAttachment(data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])),
                                      uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    // SwiftUI does not vend NSButton instances for plain sidebar or sheet buttons.
    // Locate the pixels rendered by this test window so that clicks track its actual layout.
    private func recognizedLines(in window: NSWindow, region: CGRect) throws -> [VNRecognizedText] {
        let content = try XCTUnwrap(window.contentView)
        content.layoutSubtreeIfNeeded()
        content.displayIfNeeded()
        let bitmap = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds),
                                   "Could not render the window at \(content.bounds)")
        content.cacheDisplay(in: content.bounds, to: bitmap)
        let image = try XCTUnwrap(bitmap.cgImage)
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["ja-JP", "en-US"]
        try VNImageRequestHandler(cgImage: image).perform([request])
        return (request.results ?? []).filter {
            region.contains(CGPoint(x: $0.boundingBox.midX, y: $0.boundingBox.midY))
        }.compactMap { $0.topCandidates(1).first }
    }

    private func matches(_ line: VNRecognizedText, _ title: String) -> Bool {
        line.string.filter { !$0.isWhitespace }.localizedCaseInsensitiveContains(title.filter { !$0.isWhitespace })
    }

    /// For absence checks: unlike `label`, a missing title records no failure.
    private func isShowing(_ title: String, in window: NSWindow) throws -> Bool {
        try recognizedLines(in: window, region: CGRect(x: 0, y: 0, width: 1, height: 1)).contains { matches($0, title) }
    }

    private func label(_ title: String, in window: NSWindow, region: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)) throws -> NSPoint {
        let content = try XCTUnwrap(window.contentView)
        let lines = try recognizedLines(in: window, region: region)
        let match = try XCTUnwrap(lines.first { matches($0, title) },
                                  "Visible text: " + lines.map(\.string).joined(separator: " • "))
        let rect = try XCTUnwrap(match.boundingBox(for: match.string.startIndex..<match.string.endIndex)?.boundingBox)
        let bounds = content.bounds
        let point = NSPoint(x: bounds.minX + bounds.width * rect.midX,
                            y: bounds.minY + bounds.height * (content.isFlipped ? 1 - rect.midY : rect.midY))
        return content.convert(point, to: nil)
    }

    private func click(_ point: NSPoint, in window: NSWindow) throws {
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                             timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: window.windowNumber, context: nil,
                                             eventNumber: 1, clickCount: 1, pressure: 1))
        }
        NSApp.postEvent(try event(.leftMouseUp), atStart: true)
        window.sendEvent(try event(.leftMouseDown))
    }

    private func preferences() throws -> UserDefaults {
        let suite = "JIKA.MacConnectPush." + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        ConnectionRoute.signaling.setEnabled(false, in: preferences)
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        return preferences
    }

    private func identity() throws -> PairingIdentity {
        let material = Curve25519.Signing.PrivateKey().rawRepresentation + Curve25519.KeyAgreement.PrivateKey().rawRepresentation
        return try PairingIdentity(keyMaterial: material, defaults: preferences(), now: Date.init)
    }

    private func register(client: PairingIdentity, host: PairingIdentity) throws -> (outgoing: APNSRoute, incoming: APNSRoute) {
        let token = String(repeating: "12", count: 32)
        let invite = try KeyExchangeBridge.makeInvite(identity: host, token: token, environment: "sandbox",
                                                      gatewayURL: APNSGateway.serviceURL(for: "sandbox"), mode: .registration, guestCode: nil)
        let attempt = UUID()
        let local = (token: String(repeating: "34", count: 32), environment: "sandbox")
        let hello = try APNSGateway.enrollmentHello(identity: client, invite: invite, attempt: attempt,
                                                     local: local, topic: APNSGateway.macTopic)
        let reply = try APNSGateway.enrollmentReply(to: hello, identity: host, invite: invite, attempt: attempt,
                                                   macToken: token, environment: "sandbox", bilateral: true)
        let outgoing = try APNSGateway.registeredRoute(from: reply.message, identity: client, invite: invite, attempt: attempt, local: local)
        try client.pair(with: host.pairingCode)
        try host.pair(with: client.pairingCode)
        return (outgoing, reply.route)
    }
}
