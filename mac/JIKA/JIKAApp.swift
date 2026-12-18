import AppKit
import Combine
import CryptoKit
import SwiftUI
import UserNotifications

@main
enum JIKAApp {
    @MainActor
    static func main() {
        if CommandLine.arguments.dropFirst().first == ScreenMicrophoneRenderer.argument {
            exit(ScreenMicrophoneRenderer.run())
        }
        #if DEBUG
        let hostsUnitTests = ProcessInfo.processInfo.environment["JIKA_UNIT_TEST_HOST"] == "1"
        #else
        let hostsUnitTests = false
        #endif
        if !hostsUnitTests {
            MacLaunchPreferences.settleSkipShellOnLaunch(in: .standard, domain: Bundle.main.bundleIdentifier)
        }
        let app = NSApplication.shared
        let delegate = JIKAAppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
final class JIKAAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let peerPresenter = MacPeerPresenter()
    private var peerPresentationObservation: AnyCancellable?
    private var mcpListener: MCPListener?
    private var openingTerminalNotice: Task<Void, Never>?
    private var statusItem: NSStatusItem?
    private var statusConnectionObservation: AnyCancellable?
    private var statusIcon: MenuBarStatusIcon?
    private let hotspotAdvertiser = HotspotSignaling.Advertiser()
    private var hotspotObservation: AnyCancellable?
    private var pushRouteObservation: AnyCancellable?
    private var mainWindow: UnifiedWorkspaceWindow?
    private var nextWindowNumber = 2
    private let navigation = MacWorkspaceNavigation()
    // Minimized or hidden windows still belong in the Dock until the user closes them.
    private var openWindows: Set<NSWindow> = []
    private var terminalWorkspace: TerminalWorkspace?
    private var model: SessionModel?
    private let windowAutosaveName: String
    private let preferences: UserDefaults
    let terminalPasteboard: NSPasteboard
    private let guestReception = MacGuestReception()
    private lazy var connections = MacConnections(setup: sessionModel(), terminalWorkspace: workspace())
    private var recentVisibleDeliveries: [(digest: SHA256.Digest, received: ContinuousClock.Instant)] = []

    init(model: SessionModel? = nil, windowAutosaveName: String = "JIKA.MainWindow",
         preferences: UserDefaults = .standard, terminalPasteboard: NSPasteboard = .general) {
        self.model = model
        self.windowAutosaveName = windowAutosaveName
        self.preferences = preferences
        self.terminalPasteboard = terminalPasteboard
        super.init()
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        guard MacConnectionNotice.enabled else { return }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.setNotificationCategories(MacConnectionNotice.categories)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        #if DEBUG
        // Hosted unit tests manage their own keys and WebViews.
        guard ProcessInfo.processInfo.environment["JIKA_UNIT_TEST_HOST"] != "1" else { return }
        #endif
        GuestDiagnostics.record("app.launch")
        ScreenMicrophoneDevice.cleanUpAbandonedDevice()
        MacDisplayAwakeController.shared.start()
        installMainMenu()
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.menu = makeStatusMenu()
        statusItem = item
        statusIcon = item.button.map(MenuBarStatusIcon.init(button:))
        statusConnectionObservation = connections.objectWillChange
            .merge(with: guestReception.objectWillChange)
            .receive(on: DispatchQueue.main)
            .map { [weak self] _ in self?.hasActiveConnection == true }
            .prepend(hasActiveConnection)
            .removeDuplicates()
            .sink { [weak self] connected in self?.statusIcon?.connected = connected }
        let model = sessionModel()
        pushRouteObservation = NotificationCenter.default.publisher(for: .connectionRoutesChanged, object: preferences)
            .map { [preferences] _ in ConnectionRoute.apns.isEnabled(in: preferences) }
            .prepend(ConnectionRoute.apns.isEnabled(in: preferences))
            .removeDuplicates()
            .sink { [weak self] enabled in self?.configurePush(enabled) }
        model.onLocalTerminalAlert = { [weak self] notice in
            await MacTerminalNotifications.shared.post(notice, from: nil) { [weak self] in
                guard let self else { return }
                self.openingTerminalNotice?.cancel()
                guard let tab = notice.tab else { self.openHomePage(); return }
                let window = self.unifiedWindow()
                if !window.workspace.revealLocalNotification(tab) {
                    window.workspace.tabCreationError = L("terminal.alerts.closed")
                    self.present(window)
                }
            }
        }
        connections.registered.onLiveTerminalAlert = { [weak self] link, notice in
            let channel = link.model.liveAlertChannel
            let peer = link.id, name = link.name
            Task { @MainActor [weak self] in
                guard self?.connections.registered.link(for: peer)?.model.liveAlertChannel == channel else { return }
                await MacTerminalNotifications.shared.post(notice, from: name) { [weak self] in
                    self?.openLiveTerminalNotice(notice, peer: peer, channel: channel)
                }
            }
        }
        model.onIncomingPersonalPairing = { [weak self] in self?.presentPairingWindow() }
        model.onPrepareLocalTerminal = { [weak self] in self?.workspace().ensureLocalTerminalForPeer() }
        model.onCreateLocalTerminal = { [weak self] in self?.workspace().createLocalTerminalForPeer() }
        model.onCloseLocalTerminal = { [weak self] id in self?.workspace().closeHostedTab(id) }
        peerPresentationObservation = NotificationCenter.default.publisher(for: PeerPresentationRequest.received)
            .sink { [weak self] notice in
                if let request = notice.object as? PeerPresentationRequest, !request.claimed { self?.peerPresenter.present(request) }
            }
        let local = MCPCommonOperations(setup: model, workspace: workspace(), reception: guestReception,
                                        guests: connections.guests) { [weak self] action in
            guard let self else { return }
            let window = unifiedWindow()
            switch action {
            case .pairing(let id): window.navigation.commandPairing = id
            case .host(let method): window.navigation.show(.guestInvitation(method))
            case .join(let guest): window.navigation.joiningGuest = guest
            }
            present(window)
        }
        let mcp = MCPListener(service: MacMCPService(connections: connections.registered, local: local))
        do { try mcp.start(); mcpListener = mcp }
        catch { NSLog("JIKA MCP listener: %@", error.localizedDescription) }
        model.enableConcurrentRegisteredReception()
        observeHotspotReception(model)
        model.enableAutomaticCloudListening()
        model.startPersonalDiscovery(deviceName: DeviceDisplayName.current)
    }

    private func openLiveTerminalNotice(_ notice: TerminalNotice, peer: String, channel: UUID) {
        openingTerminalNotice?.cancel()
        openingTerminalNotice = Task { @MainActor [weak self] in
            guard let self else { return }
            let window = unifiedWindow()
            if let link = connections.registered.link(for: peer), link.model.liveAlertChannel == channel,
               link.model.canReceiveLiveNotice {
                if let tab = notice.tab {
                    if await window.workspace.revealLiveNotification(tab, from: link.model, channel: channel, name: link.name) {
                        return
                    }
                } else if let action = notice.action {
                    switch action {
                    case .home:
                        window.navigation.show(.device(peer))
                        present(window)
                        return
                    case .screen, .files:
                        if let tool = window.workspace.openTool(action == .screen ? .screen : .files,
                                                                 for: .init(session: link.model, name: link.name)) {
                            if window.workspace.selectedTabID == tool.id {
                                window.navigation.page = .terminal
                                present(window)
                            }
                            return
                        }
                    case .browser(let url):
                        let request = PeerPresentationRequest(id: notice.id, content: .browser(url), model: link.model,
                                                              reportsResult: false)
                        if request.current {
                            NSApp.activate(ignoringOtherApps: true)
                            peerPresenter.present(request)
                            return
                        }
                    }
                }
                guard !Task.isCancelled, link.model.liveAlertChannel == channel else { return }
                window.navigation.show(.device(peer))
            }
            guard !Task.isCancelled else { return }
            window.workspace.tabCreationError = L("terminal.alerts.unavailable")
            present(window)
        }
    }

    private func configurePush(_ enabled: Bool) {
        guard enabled else {
            KeyExchangeBridge.localRegistration = nil
            NSApp.unregisterForRemoteNotifications()
            return
        }
        sessionModel().pushProgress.recordRegistration(.requestingToken)
        MacConnectionNotice.registerForPush(from: .startup)
        guard MacConnectionNotice.enabled else { return }
        Task {
            guard ConnectionRoute.apns.isEnabled(in: preferences) else { return }
            do {
                let allowed = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert])
                GuestDiagnostics.record(allowed ? "push.alert.authorized" : "push.alert.denied")
            } catch {
                GuestDiagnostics.record("push.alert.authorization-failed")
            }
        }
    }

    private func observeHotspotReception(_ model: SessionModel) {
        let preferenceChanges = NotificationCenter.default.publisher(for: .connectionRoutesChanged, object: preferences)
            .map { _ in () }
            .prepend(())
        hotspotObservation = model.$ownFingerprint.combineLatest(preferenceChanges)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] (state: (String, Void)) in
                self?.updateLocalReception(fingerprint: state.0, model: model)
            }
    }

    private func updateLocalReception(fingerprint: String, model: SessionModel) {
        guard !fingerprint.isEmpty, ConnectionRoute.hotspot.isEnabled(in: preferences) || ConnectionRoute.lan.isEnabled(in: preferences) else {
            hotspotAdvertiser.stop()
            return
        }
        let enabled = { [preferences] in HotspotDirectConnectionPreference.isEnabled(in: preferences) }
        hotspotAdvertiser.start(fingerprint: fingerprint, hotspotEnabled: enabled,
                                onUndeliveredAnswer: model.discardUndeliveredLocalAnswer(for:)) { offer, addresses, route in
            try await model.answerLocalOffer(offer, addresses: addresses, route: route)
        }
    }

    private var hasActiveConnection: Bool {
        let registered = connections.registered
        return registered.setup.phase == .connected ||
            registered.setup.incomingRegisteredSessions.contains { $0.phase == .connected } ||
            registered.links.contains { $0.model.phase == .connected } ||
            !guestReception.connected.isEmpty ||
            connections.guests.sessions.contains { $0.phase == .connected }
    }

    func makeStatusMenu(hasLid: Bool? = nil) -> NSMenu {
        let hasLid = hasLid ?? MacDisplayAwakeController.hasLid
        let menu = NSMenu()
        menu.delegate = self
        let open = NSMenuItem(title: L(.menuOpenApp(JIKABrand.name)), action: #selector(openHomePage), keyEquivalent: "")
        open.target = self
        menu.addItem(open)
        let terminal = NSMenuItem(title: L("terminal.open"), action: #selector(openTerminalWindow), keyEquivalent: "")
        terminal.target = self
        menu.addItem(terminal)
        menu.addItem(.separator())
        let preventLock = NSMenuItem(title: L("screen.lock.prevent"), action: #selector(toggleScreenLockPrevention(_:)), keyEquivalent: "")
        preventLock.target = self
        menu.addItem(preventLock)
        if hasLid {
            let closedLid = NSMenuItem(title: L("screen.lock.closed.lid"), action: #selector(toggleKeepAwakeWithLidClosed(_:)), keyEquivalent: "")
            closedLid.target = self
            closedLid.indentationLevel = 1
            menu.addItem(closedLid)
        }
        let settings = NSMenuItem(title: L("menu.settings"), action: #selector(openPreferences), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: L(.menuQuitApp(JIKABrand.name)), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        menu.addItem(quit)
        updateStatusMenu(menu, connections: [])
        return menu
    }

    private static let statusConnectionItem = NSUserInterfaceItemIdentifier("status.connections")

    /// The menu starts with who is connected right now. With the window closed this is the only place that shows it.
    func updateStatusMenu(_ menu: NSMenu, connections: [MacConnections.ActiveConnection]) {
        for item in menu.items where item.identifier == Self.statusConnectionItem { menu.removeItem(item) }
        var section: [NSMenuItem] = []
        if connections.isEmpty {
            let none = NSMenuItem(title: L("menu.status.none"), action: nil, keyEquivalent: "")
            none.isEnabled = false
            section.append(none)
        } else {
            let groups = [(L("connection.incoming.mac.badge"), connections.filter(\.incoming)),
                          (L("connection.outgoing.mac.badge"), connections.filter { !$0.incoming })]
            for (title, devices) in groups where !devices.isEmpty {
                section.append(NSMenuItem.sectionHeader(title: title))
                section += devices.map { statusMenuItem(for: $0) }
            }
            let all = NSMenuItem(title: L("menu.status.disconnect.all"), action: #selector(disconnectAllFromStatusMenu),
                                 keyEquivalent: "")
            all.target = self
            section.append(all)
        }
        section.append(.separator())
        for (index, item) in section.enumerated() {
            item.identifier = Self.statusConnectionItem
            menu.insertItem(item, at: index)
        }
    }

    private func statusMenuItem(for connection: MacConnections.ActiveConnection) -> NSMenuItem {
        let item = NSMenuItem(title: connection.name, action: nil, keyEquivalent: "")
        item.image = NSImage(systemSymbolName: connection.symbol, accessibilityDescription: nil)
        let usage = connection.usage
        if !usage.isEmpty {
            if #available(macOS 14.4, *) { item.subtitle = usage }
            else { item.title = "\(connection.name) — \(usage)" }
        }
        let actions = NSMenu()
        let disconnect = NSMenuItem(title: L("menu.status.disconnect.device"), action: #selector(disconnectFromStatusMenu(_:)),
                                    keyEquivalent: "")
        disconnect.target = self
        disconnect.representedObject = connection.id
        actions.addItem(disconnect)
        item.submenu = actions
        return item
    }

    @objc private func disconnectFromStatusMenu(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? MacConnections.ActiveConnection.ID else { return }
        Task { await connections.disconnect(id, reception: guestReception) }
    }

    @objc private func disconnectAllFromStatusMenu() {
        Task { await connections.disconnectAll(reception: guestReception) }
    }

    var isScreenLockPreventionEnabled: Bool {
        preferences.bool(forKey: MacScreenSharingPreferences.displayAwakeEnabledKey)
    }

    @objc func toggleScreenLockPrevention(_ sender: NSMenuItem) {
        MacScreenSharingPreferences.setDisplayAwakeEnabled(!isScreenLockPreventionEnabled, in: preferences)
        sender.state = isScreenLockPreventionEnabled ? .on : .off
    }

    var isKeepAwakeWithLidClosedEnabled: Bool {
        isScreenLockPreventionEnabled && preferences.bool(forKey: MacScreenSharingPreferences.keepAwakeWithLidClosedKey)
    }

    @objc func toggleKeepAwakeWithLidClosed(_ sender: NSMenuItem) {
        guard isScreenLockPreventionEnabled else { return }
        MacScreenSharingPreferences.setKeepAwakeWithLidClosed(!isKeepAwakeWithLidClosedEnabled, in: preferences)
        sender.state = isKeepAwakeWithLidClosedEnabled ? .on : .off
    }

    func statusItemContains(_ screenPoint: NSPoint) -> Bool {
        guard let button = statusItem?.button, let window = button.window, window.isVisible else { return false }
        return window.convertToScreen(button.convert(button.bounds, to: nil)).contains(screenPoint)
    }

    func applicationShouldOpenUntitledFile(_ sender: NSApplication) -> Bool {
        #if DEBUG
        // XCTest launches its own host process. Test delegates still handle ordinary user-open events.
        if sender.delegate === self, ProcessInfo.processInfo.environment["JIKA_UNIT_TEST_HOST"] == "1" { return false }
        #endif
        return Self.isUserOpen(NSAppleEventManager.shared().currentAppleEvent)
    }

    static func isUserOpen(_ event: NSAppleEventDescriptor?) -> Bool {
        let launchReason = event?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue
        return launchReason != keyAELaunchedAsLogInItem && launchReason != keyAELaunchedAsServiceItem
    }

    func applicationOpenUntitledFile(_ sender: NSApplication) -> Bool {
        openMainWindow()
        return true
    }

    @objc func openMainWindow() {
        if let mainWindow { present(mainWindow) }
        else if MacLaunchPreferences.skipsShellOnLaunch(in: preferences) { openHomePage() }
        else { openTerminalWindow() }
    }

    private func presentPairingWindow() { present(unifiedWindow()) }

    private func unifiedWindow() -> UnifiedWorkspaceWindow {
        if let mainWindow { return mainWindow }
        let window = makeWindow(workspace: workspace(), navigation: navigation, name: windowAutosaveName)
        mainWindow = window
        return window
    }

    private var currentWorkspaceWindow: UnifiedWorkspaceWindow? {
        guard let window = commandWindow as? UnifiedWorkspaceWindow, window.delegate === self else { return nil }
        return window
    }

    private func makeWindow(workspace: TerminalWorkspace, navigation: MacWorkspaceNavigation, name: String) -> UnifiedWorkspaceWindow {
        let content = MacUnifiedView(model: sessionModel(), connections: connections, guestReception: guestReception,
                                     navigation: navigation, workspace: workspace) { [weak workspace, weak navigation] peer, name in
            if let workspace, workspace.openRemote(peer, name: name), workspace.selectedTab?.remote?.peer.session === peer {
                navigation?.page = .terminal
            }
        }
        let window = UnifiedWorkspaceWindow(workspace: workspace, navigation: navigation, autosaveName: name,
                                            appearancePreferences: preferences) { content }
        window.delegate = self
        workspace.onActivate = { [weak self, weak window] in
            guard let window else { return }
            window.navigation.page = .terminal
            self?.present(window)
        }
        workspace.finishExternalDrag = { [weak self, weak window] id, point in
            guard let self, let window else { return false }
            return finishDrag(id, from: window, at: point)
        }
        return window
    }

    private func siblingWindow(of source: UnifiedWorkspaceWindow, topLeft: NSPoint) -> UnifiedWorkspaceWindow {
        let window = makeWindow(workspace: source.workspace.makeSibling(), navigation: MacWorkspaceNavigation(),
                                name: windowAutosaveName + "." + String(nextWindowNumber))
        nextWindowNumber += 1
        window.setFrameTopLeftPoint(topLeft)
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(topLeft) }) {
            window.setFrame(window.constrainFrameRect(window.frame, to: screen), display: false)
        }
        return window
    }

    @objc func newWorkspaceWindow() {
        if mainWindow == nil { openTerminalWindow(); return }
        let source = currentWorkspaceWindow ?? unifiedWindow()
        let window = siblingWindow(of: source, topLeft: NSPoint(x: source.frame.minX + 24, y: source.frame.maxY - 24))
        if window.workspace.canAddTab {
            window.workspace.openLocal()
            window.navigation.page = .terminal
        }
        present(window)
    }

    /// AppKit screen coordinates also cover displays to the left of or above the main screen.
    func finishDrag(_ id: UUID, from source: UnifiedWorkspaceWindow, at point: NSPoint) -> Bool {
        guard source.workspace.tabs.contains(where: { $0.id == id }), source.attachedSheet == nil else { return false }
        let target: UnifiedWorkspaceWindow
        let index: Int
        let drop = source.tabDrop(at: point)
        switch drop {
        case .source: return false
        case .unavailable: return true
        case let .insert(window, offset):
            target = window
            index = offset
        case .desktop:
            target = siblingWindow(of: source, topLeft: NSPoint(x: point.x - 90, y: point.y + 16))
            index = 0
        }
        if source.workspace.transferTab(id, to: target.workspace, at: index) {
            target.navigation.page = .terminal
            if !source.workspace.hasTabs { source.performClose(nil) }
            present(target)
        } else if case .desktop = drop { target.close() }
        return true
    }

    @objc func openHomePage() {
        let window = currentWorkspaceWindow ?? unifiedWindow()
        if window.attachedSheet == nil { window.navigation.page = .home }
        present(window)
    }

    @objc func openTerminalWindow() {
        let window = currentWorkspaceWindow ?? unifiedWindow()
        if window.attachedSheet == nil {
            if window.workspace.selectedDisplay == nil {
                if let shell = window.workspace.tabs.first(where: { $0.tool == nil }) {
                    window.workspace.selectTab(shell.id)
                } else { window.workspace.openLocal() }
            }
            window.navigation.page = .terminal
        }
        present(window)
    }

    @objc func openPreferences() {
        let window = currentWorkspaceWindow ?? unifiedWindow()
        if window.attachedSheet == nil, window.navigation.page != .settings {
            window.navigation.showPreferences(window.navigation.page == .terminal && window.workspace.selectedDisplay != nil ? .terminal : .connection)
        }
        present(window)
    }

    var commandWindow: NSWindow? {
        // A status-item menu or a foreground transition can temporarily leave AppKit without a key window.
        NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.orderedWindows.first {
            openWindows.contains($0) && $0.isVisible && !$0.isMiniaturized
        }
    }

    var activeTerminalWorkspace: TerminalWorkspace? {
        guard let window = commandWindow as? UnifiedWorkspaceWindow, window.delegate === self,
              window.attachedSheet == nil, window.navigation.page == .terminal else { return nil }
        return window.workspace
    }

    var canOpenNewTerminalTab: Bool {
        guard let window = currentWorkspaceWindow ?? mainWindow else { return true }
        return window.attachedSheet == nil && window.workspace.canRequestNewTab
    }

    @objc func newTerminalTab() {
        if let tabs = (commandWindow as? UnifiedWorkspaceWindow)?.selectedBrowser {
            tabs.addTab()
            return
        }
        guard canOpenNewTerminalTab else { return }
        let window = currentWorkspaceWindow ?? unifiedWindow()
        present(window)
        window.newShellTab()
    }

    private func present(_ window: NSWindow) {
        openWindows.insert(window)
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        if window.isMiniaturized { window.deminiaturize(nil) }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    private func workspace() -> TerminalWorkspace {
        if let terminalWorkspace { return terminalWorkspace }
        let workspace = TerminalWorkspace(model: sessionModel())
        terminalWorkspace = workspace
        return workspace
    }

    private func sessionModel() -> SessionModel {
        if let model { return model }
        let model = SessionModel(role: .mac)
        self.model = model
        return model
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard sender === mainWindow else { return true }
        sender.orderOut(nil)
        removeOpenWindow(sender)
        return false
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        if let source = window as? UnifiedWorkspaceWindow, let mainWindow, source !== mainWindow {
            source.workspace.returnTabsOnWindowClose(to: mainWindow.workspace)
        }
        removeOpenWindow(window)
    }

    private func removeOpenWindow(_ window: NSWindow) {
        guard openWindows.remove(window) != nil, openWindows.isEmpty else { return }
        NSApp.setActivationPolicy(.accessory)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !openWindows.contains(where: { $0.isVisible && !$0.isMiniaturized }) {
            openMainWindow()
            return false
        }
        return true
    }

    /// Log out, restart and shut down send a quit that carries a reason. Those must never wait for an answer.
    static func isSystemQuit(_ event: NSAppleEventDescriptor?) -> Bool {
        guard let event else { return false }
        let reason = AEKeyword(kAEQuitReason)
        return event.attributeDescriptor(forKeyword: reason) != nil || event.paramDescriptor(forKeyword: reason) != nil
    }

    static func needsQuitConfirmation(runningCommand: Bool, activeConnection: Bool, systemInitiated: Bool) -> Bool {
        !systemInitiated && (runningCommand || activeConnection)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Without a status item the app never finished launching (hosted tests): nothing here can be lost.
        guard statusItem != nil else { return .terminateNow }
        guard Self.needsQuitConfirmation(
            runningCommand: terminalWorkspace?.hasRunningCommand ?? false, activeConnection: hasActiveConnection,
            systemInitiated: Self.isSystemQuit(NSAppleEventManager.shared().currentAppleEvent)) else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = L(.quitConfirmTitle(JIKABrand.name))
        alert.informativeText = L("quit.confirm.hint")
        let cancel = alert.addButton(withTitle: L("action.cancel"))
        let quit = alert.addButton(withTitle: L(.menuQuitApp(JIKABrand.name)))
        quit.hasDestructiveAction = true
        cancel.keyEquivalent = "\u{1b}"
        alert.window.defaultButtonCell = cancel.cell as? NSButtonCell
        NSApp.activate()
        return alert.runModal() == .alertSecondButtonReturn ? .terminateNow : .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        ScreenMicrophoneHost.terminate()
        hotspotObservation?.cancel()
        hotspotAdvertiser.stop()
        MacDisplayAwakeController.shared.stop()
        GuestScreenInput.releaseHeldInput()
        MacScreenClipboard.discardUnreferencedStagedFiles()
        model?.stopPersonalDiscovery()
        model?.stopCloudListening()
        terminalWorkspace?.closeAll()
    }

    func application(_ application: NSApplication, didRegisterForRemoteNotificationsWithDeviceToken token: Data) {
        guard ConnectionRoute.apns.isEnabled(in: preferences) else { return }
        KeyExchangeBridge.localRegistration = (APNSGateway.hexToken(token), PushEnvironment.current, APNSGateway.macTopic)
        sessionModel().updatePushDeviceToken(token, environment: PushEnvironment.current)
    }

    func application(_ application: NSApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        guard ConnectionRoute.apns.isEnabled(in: preferences) else { return }
        KeyExchangeBridge.localRegistration = nil
        sessionModel().reportPushRegistrationFailure(error)
    }

    func application(_ application: NSApplication, didReceiveRemoteNotification info: [String: Any]) {
        receivePush(info)
    }

    func presentationOptions(for info: [AnyHashable: Any]) -> UNNotificationPresentationOptions {
        guard let notice = MacConnectionNotice(info: info), notice.isEnabled(in: preferences) else { return [] }
        receivePush(info)
        return [.banner, .list]
    }

    private func receivePush(_ info: [AnyHashable: Any]) {
        guard ConnectionRoute.apns.isEnabled(in: preferences) else { return }
        if KeyExchangeNotice(userInfo: info)?.mode == .guest, !ConnectionRoute.guest.isEnabled(in: preferences) { return }
        // A foreground alert can arrive through both AppKit and UserNotifications.
        // Match its encrypted payload briefly so a later, legitimate retry can still run.
        if let aps = info["aps"] as? [String: Any], aps["category"] != nil,
           let payload = (info["s"] ?? info["frame"]) as? String, payload.utf8.count <= 4096 {
            let now = ContinuousClock.now
            let digest = SHA256.hash(data: Data(payload.utf8))
            recentVisibleDeliveries.removeAll { now - $0.received > .seconds(2) }
            guard !recentVisibleDeliveries.contains(where: { $0.digest == digest }) else { return }
            if recentVisibleDeliveries.count >= 64 { recentVisibleDeliveries.removeFirst() }
            recentVisibleDeliveries.append((digest, now))
        }
        GuestDiagnostics.receivedPush(info)
        if KeyExchangeBridge.receive(info) { return }
        if let kind = info["kind"] as? String {
            if kind == "answer" || kind == "enrollment-reply" {
                Task { @MainActor in _ = await connections.registered.receivePushNotification(info) }
            }
            return
        }
        if let notice = KeyExchangeNotice(userInfo: info) {
            Task { @MainActor in
                switch notice.mode {
                case .registration: await sessionModel().receiveRegistrationNotice(notice)
                case .guest: _ = await guestReception.handleKeyExchange(notice, setup: sessionModel())
                }
            }
            return
        }
        guard let signal = info["s"] as? String else { return }
        GuestDiagnostics.record("push.offer.received")
        let receivedAt = Date()
        Task { @MainActor in _ = await sessionModel().receivePushSignal(signal, receivedAt: receivedAt) }
    }
}

extension JIKAAppDelegate: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === statusItem?.menu else { return }
        updateStatusMenu(menu, connections: connections.activeConnections(reception: guestReception))
    }
}

extension JIKAAppDelegate: UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        await MainActor.run {
            let request = notification.request
            if request.content.categoryIdentifier == MacTerminalNotifications.category {
                return MacTerminalNotifications.shared.handles(request.identifier) ? [.banner, .list, .sound] : []
            }
            return presentationOptions(for: request.content.userInfo)
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse) async {
        let request = response.notification.request
        if request.content.categoryIdentifier == MacTerminalNotifications.category {
            let id = request.identifier
            if response.actionIdentifier == UNNotificationDefaultActionIdentifier {
                await MacTerminalNotifications.shared.open(id)
            }
            return
        }
        guard let notice = MacConnectionNotice(info: request.content.userInfo) else { return }
        await handleConnectionAction(response.actionIdentifier, notice: notice)
    }

    func handleConnectionAction(_ action: String, notice: MacConnectionNotice) async {
        guard notice.isEnabled(in: preferences) else { return }
        switch action {
        case UNNotificationDefaultActionIdentifier, MacConnectionNotice.reviewID:
            GuestDiagnostics.record("push.alert.reviewed")
            let window = unifiedWindow()
            // A registration or guest confirmation can already be open in a sheet.
            if window.attachedSheet == nil {
                switch notice {
                case .connectionRequest(let signal): navigation.show(.incomingPush(signal))
                case .connectionReply(let session):
                    if let link = connections.registered.links.first(where: { $0.model.matchesOutgoingPush(session: session) }) {
                        navigation.show(.device(link.id))
                    } else {
                        navigation.showPermissions()
                    }
                case .registrationRequest, .registrationReply: navigation.showPermissions()
                case .guestRequest: navigation.show(.inviteGuest)
                case .guestReply: navigation.show(.connectGuest)
                }
            }
            present(window)
        case MacConnectionNotice.rejectID:
            guard case .connectionRequest(let signal) = notice else { return }
            GuestDiagnostics.record("push.alert.rejected")
            await sessionModel().rejectIncomingPushOffer(matching: signal)
        default:
            break
        }
    }
}

@MainActor
final class UnifiedWorkspaceWindow: NSWindow, TerminalGridWindow {
    let workspace: TerminalWorkspace
    let navigation: MacWorkspaceNavigation

    enum TabDrop {
        case source, desktop, unavailable
        case insert(UnifiedWorkspaceWindow, Int)
    }

    func tabDrop(at point: NSPoint) -> TabDrop {
        guard let hit = NSApp.orderedWindows.first(where: {
            !$0.ignoresMouseEvents && $0.isVisible && !$0.isMiniaturized && $0.frame.contains(point)
        }) else { return .desktop }
        if hit === self { return .source }
        guard let target = hit as? UnifiedWorkspaceWindow, target.delegate === delegate, target.attachedSheet == nil,
              point.y >= target.frame.maxY - 32 || target.workspace.sidebarContains(point) else { return .unavailable }
        return .insert(target, target.workspace.insertionIndex(at: point))
    }

    init<Content: View>(workspace: TerminalWorkspace, navigation: MacWorkspaceNavigation,
                        autosaveName: String = "JIKA.MainWindow", appearancePreferences: UserDefaults = .standard,
                        @ViewBuilder content: () -> Content) {
        self.workspace = workspace
        self.navigation = navigation
        let size = NSSize(width: 980, height: 620)
        super.init(contentRect: NSRect(origin: .zero, size: size),
                   styleMask: [.titled, .closable, .miniaturizable, .resizable],
                   backing: .buffered, defer: false)
        configureMainWindowChrome()
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            standardWindowButton(button)?.appearance = NSAppearance(named: .darkAqua)
        }
        tabbingMode = .disallowed
        isOpaque = false
        backgroundColor = .clear
        workspace.onRequestCloseTab = { [weak self] id in self?.requestCloseTab(id) }
        configureContent(content(), defaultSize: size, minimumSize: NSSize(width: 540, height: 380),
                         autosaveName: autosaveName, appearancePreferences: appearancePreferences)
        isReleasedWhenClosed = false
    }

    var selectedBrowser: RemoteBrowserTabs? {
        guard attachedSheet == nil, navigation.page == .terminal else { return nil }
        return workspace.selectedTab?.tool?.browserTabs
    }

    func newShellTab() {
        if workspace.hasRemoteTabChoices {
            workspace.showingNewTabDestinations = true
            return
        }
        guard workspace.canAddTab else { return }
        workspace.openLocal()
        navigation.page = .terminal
    }

    func closePage() {
        guard attachedSheet == nil else { return }
        switch navigation.page {
        case .terminal:
            if let browser = selectedBrowser, browser.tabs.count > 1 { browser.close(browser.selectedTab) }
            else if let id = workspace.selectedTabID { requestCloseTab(id) }
            else { navigation.page = .home }
        case .settings:
            navigation.closePreferences(hasShells: workspace.hasTabs)
        case .home:
            performClose(nil)
        }
    }

    func requestCloseTab(_ id: UUID) {
        guard attachedSheet == nil, let tab = workspace.tabs.first(where: { $0.id == id }) else { return }
        let alert = NSAlert()
        switch tab {
        case .tool:
            workspace.closeTab(id)
            if !workspace.hasTabs && navigation.page == .terminal { navigation.page = .home }
            return
        case .local(let terminal):
            alert.messageText = L(.terminalTabCloseConfirm(terminal.number, terminal.title))
            alert.informativeText = L("terminal.tab.close.shell.hint")
        case .remote(let tab):
            alert.messageText = L(.terminalTabConfirmCloseNamed(workspace.remoteTitle(tab)))
            alert.informativeText = L("terminal.control.disconnect.hint")
        }
        let cancel = alert.addButton(withTitle: L("action.cancel"))
        let close = alert.addButton(withTitle: L("terminal.tab.close"))
        close.hasDestructiveAction = true
        cancel.keyEquivalent = "\u{1b}"
        let sheet = alert.window
        sheet.defaultButtonCell = cancel.cell as? NSButtonCell
        let tabRemoved = workspace.$tabs.first { tabs in !tabs.contains { $0.id == id } }
            .sink { [weak self, weak sheet] _ in
                guard let self, let sheet, sheet.sheetParent === self else { return }
                endSheet(sheet, returnCode: .cancel)
            }
        alert.beginSheetModal(for: self) { [weak self] response in
            tabRemoved.cancel()
            guard response == .alertSecondButtonReturn, let self else { return }
            workspace.closeTab(id)
            if !workspace.hasTabs && navigation.page == .terminal { navigation.page = .home }
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        guard attachedSheet == nil, event.type == .keyDown, modifiers == .command else {
            return super.performKeyEquivalent(with: event)
        }
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        switch key {
        case "t":
            if !event.isARepeat {
                if let browser = selectedBrowser { browser.addTab() }
                else { newShellTab() }
            }
        case "w":
            if !event.isARepeat { closePage() }
        default:
            guard let position = Int(key), (1...9).contains(position),
                  position <= workspace.tabs.count else { return super.performKeyEquivalent(with: event) }
            workspace.selectTab(workspace.tabs[position - 1].id)
            navigation.page = .terminal
        }
        return true
    }

    override func sendEvent(_ event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if attachedSheet == nil, navigation.page == .terminal, event.type == .keyDown,
           modifiers == .control || modifiers == [.control, .shift],
           let key = event.charactersIgnoringModifiers, key == "\t" || key == "\u{19}" {
            workspace.selectAdjacentTab(forward: !modifiers.contains(.shift))
            return
        }
        super.sendEvent(event)
    }
}

@MainActor
private struct MacAppearanceRoot<Content: View>: View {
    @AppStorage(JIKAStyle.appearancePreferenceKey) private var appearance = JIKAAppearance.system
    let content: Content
    let apply: (JIKAAppearance) -> Void

    var body: some View {
        content
            .onChange(of: appearance, initial: true) { _, selected in apply(selected) }
    }
}

extension NSWindow {
    @MainActor
    func configureMainWindowChrome() {
        title = JIKABrand.name
        styleMask.insert(.fullSizeContentView)
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        titlebarSeparatorStyle = .none
        // The full-size title bar contains tab controls. Only its explicit drag view moves the window.
        isMovable = false
    }

    @MainActor
    func configureContent<Content: View>(_ content: Content, defaultSize: NSSize, minimumSize: NSSize,
                                         autosaveName: String, appearancePreferences: UserDefaults = .standard) {
        let selected = appearancePreferences.string(forKey: JIKAStyle.appearancePreferenceKey)
            .flatMap(JIKAAppearance.init(rawValue:)) ?? .system
        applyJIKAAppearance(selected)
        let root = MacAppearanceRoot(content: content) { [weak self] in self?.applyJIKAAppearance($0) }
            .defaultAppStorage(appearancePreferences)
        let controller = NSHostingController(rootView: root)
        // The unified tab bar is interactive all the way into the transparent title bar.
        if styleMask.contains(.fullSizeContentView), titlebarAppearsTransparent {
            controller.safeAreaRegions.remove(.container)
        }
        // Scroll views and terminal panes fill the window; their intrinsic size must not resize it.
        controller.sizingOptions = []
        contentViewController = controller
        contentMinSize = minimumSize

        let currentName = autosaveName + ".v2"
        let restored = setFrameUsingName(currentName)
        let restoredLegacy = !restored && setFrameUsingName(autosaveName)
        let restoredSize = contentRect(forFrameRect: frame).size
        let titleBarHeight = frame.height - restoredSize.height
        // Older hosting views could save a compact frame within one title bar of the minimum.
        let wasCollapsed = restoredSize.width < defaultSize.width && restoredSize.height < defaultSize.height &&
            (restoredSize.width <= minimumSize.width + titleBarHeight ||
             restoredSize.height <= minimumSize.height + titleBarHeight)
        let useDefault = !restored && (!restoredLegacy || wasCollapsed)
        let savedScreen = (restored || restoredLegacy) ? screen : nil
        let targetScreen = savedScreen ?? NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        let desired = useDefault ? defaultSize : restoredSize
        setFrameAutosaveName(currentName)
        if let visible = targetScreen?.visibleFrame {
            let available = contentRect(forFrameRect: visible).size
            setContentSize(NSSize(width: min(desired.width, available.width), height: min(desired.height, available.height)))
            if useDefault || savedScreen == nil {
                setFrameOrigin(NSPoint(x: (visible.midX - frame.width / 2).rounded(),
                                       y: (visible.midY - frame.height / 2).rounded()))
            } else {
                setFrame(constrainFrameRect(frame, to: targetScreen), display: false)
            }
        } else {
            setContentSize(desired)
        }
        saveFrame(usingName: currentName)
    }

    @MainActor
    private func applyJIKAAppearance(_ selected: JIKAAppearance) {
        switch selected {
        case .system: appearance = nil
        case .light: appearance = NSAppearance(named: .aqua)
        case .dark: appearance = NSAppearance(named: .darkAqua)
        }
        for sheet in sheets { sheet.appearance = appearance }
    }
}
