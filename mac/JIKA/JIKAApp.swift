import AppKit
import CloudKit
import Combine
import CryptoKit
import SwiftUI
import UserNotifications

@main
enum JIKAApp {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        let delegate = JIKAAppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
final class JIKAAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let cloudInvitationInbox = CloudInvitationInbox()
    private var statusItem: NSStatusItem?
    private var statusConnectionObservation: AnyCancellable?
    private let hotspotAdvertiser = HotspotSignaling.Advertiser()
    private var hotspotObservation: AnyCancellable?
    private var mainWindow: UnifiedWorkspaceWindow?
    private let navigation = MacWorkspaceNavigation()
    // Minimized or hidden windows still belong in the Dock until the user closes them.
    private var openWindows: Set<NSWindow> = []
    private var terminalWorkspace: TerminalWorkspace?
    private var model: SessionModel?
    private let windowAutosaveName: String
    private let preferences: UserDefaults
    private let guestReception = MacGuestReception()
    private lazy var connections = MacConnections(setup: sessionModel(), terminalWorkspace: workspace())
    private var recentVisibleDeliveries: [(digest: SHA256.Digest, received: ContinuousClock.Instant)] = []

    init(model: SessionModel? = nil, windowAutosaveName: String = "JIKA.MainWindow",
         preferences: UserDefaults = .standard) {
        self.model = model
        self.windowAutosaveName = windowAutosaveName
        self.preferences = preferences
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
        MacDisplayAwakeController.shared.start()
        installMainMenu()
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.toolTip = JIKABrand.name
        item.button?.setAccessibilityLabel(JIKABrand.name)

        item.menu = makeStatusMenu()
        statusItem = item
        statusConnectionObservation = connections.objectWillChange
            .merge(with: guestReception.objectWillChange)
            .receive(on: DispatchQueue.main)
            .map { [weak self] _ in self?.hasActiveConnection == true }
            .prepend(hasActiveConnection)
            .removeDuplicates()
            .sink { [weak self] connected in self?.statusItem?.button?.image = MenuBarIcon.makeImage(connected: connected) }
        let model = sessionModel()
        GuestDiagnostics.record("push.receiver.started")
        model.pushProgress.recordRegistration(.requestingToken)
        MacConnectionNotice.registerForPush(from: .startup)
        if MacConnectionNotice.enabled {
            Task {
                do {
                    let allowed = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert])
                    GuestDiagnostics.record(allowed ? "push.alert.authorized" : "push.alert.denied")
                } catch {
                    GuestDiagnostics.record("push.alert.authorization-failed")
                }
            }
        }
        model.onIncomingPersonalPairing = { [weak self] in self?.presentInvitationWindow() }
        model.onPrepareLocalTerminal = { [weak self] in self?.workspace().ensureLocalTerminalForPeer() }
        model.onCreateLocalTerminal = { [weak self] in self?.workspace().createLocalTerminalForPeer() }
        model.onCloseLocalTerminal = { [weak self] id in self?.workspace().closeTab(id) }
        model.enableConcurrentRegisteredReception()
        observeHotspotReception(model)
        model.enableAutomaticCloudListening()
        model.startPersonalDiscovery(deviceName: DeviceDisplayName.current)
    }

    private func observeHotspotReception(_ model: SessionModel) {
        let preferenceChanges = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification, object: preferences)
            .map { _ in () }
            .prepend(())
        hotspotObservation = model.$ownFingerprint.combineLatest(preferenceChanges)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] (state: (String, Void)) in
                self?.updateLocalReception(fingerprint: state.0, model: model)
            }
    }

    private func updateLocalReception(fingerprint: String, model: SessionModel) {
        guard !fingerprint.isEmpty else {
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

    func makeStatusMenu(hasLid: Bool = MacDisplayAwakeController.hasLid) -> NSMenu {
        let menu = NSMenu()
        let open = NSMenuItem(title: L(.menuOpenApp(JIKABrand.name)), action: #selector(openMainWindow), keyEquivalent: "")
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
        return menu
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
        else if preferences.bool(forKey: MacLaunchPreferences.skipShellOnLaunchKey) { openHomePage() }
        else { openTerminalWindow() }
    }

    private func presentInvitationWindow() { present(unifiedWindow()) }

    private func unifiedWindow() -> UnifiedWorkspaceWindow {
        if let mainWindow { return mainWindow }
        let content = MacUnifiedView(cloudInvitationInbox: cloudInvitationInbox, model: sessionModel(),
                                     connections: connections, guestReception: guestReception, navigation: navigation,
                                     openTerminal: { [weak self] peer, name in
            guard let self, self.workspace().openRemote(peer, name: name) else { return }
            self.navigation.page = .terminal
        })
        let window = UnifiedWorkspaceWindow(workspace: workspace(), navigation: navigation, autosaveName: windowAutosaveName,
                                            appearancePreferences: preferences) { content }
        window.delegate = self
        mainWindow = window
        return window
    }

    @objc func openHomePage() {
        let window = unifiedWindow()
        if window.attachedSheet == nil { navigation.page = .home }
        present(window)
    }

    @objc func openTerminalWindow() {
        let window = unifiedWindow()
        if window.attachedSheet == nil {
            if !window.workspace.hasTabs { window.workspace.openLocal() }
            navigation.page = .terminal
        }
        present(window)
    }

    @objc func openPreferences() {
        let window = unifiedWindow()
        if window.attachedSheet == nil, navigation.page != .settings {
            navigation.showPreferences(navigation.page == .terminal ? .terminal : .connection)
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
        guard let window = commandWindow as? UnifiedWorkspaceWindow, window === mainWindow,
              window.attachedSheet == nil, navigation.page == .terminal else { return nil }
        return window.workspace
    }

    var canOpenNewTerminalTab: Bool { mainWindow?.attachedSheet == nil && (terminalWorkspace?.canAddTab ?? true) }

    @objc func newTerminalTab() {
        let active = commandWindow
        if let browser = active as? MacBrowserWindow ?? active?.sheetParent as? MacBrowserWindow {
            if browser.attachedSheet == nil { browser.browserTabs.addTab() }
            return
        }
        guard canOpenNewTerminalTab else { return }
        let window = unifiedWindow()
        window.newShellTab()
        present(window)
    }

    func presentPeerWindow(_ window: NSWindow) { present(window) }
    func peerWindowDidClose(_ window: NSWindow) { removeOpenWindow(window) }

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
        removeOpenWindow(window)
    }

    private func removeOpenWindow(_ window: NSWindow) {
        guard openWindows.remove(window) != nil, openWindows.isEmpty else { return }
        NSApp.setActivationPolicy(.accessory)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if mainWindow?.isVisible != true || mainWindow?.isMiniaturized == true {
            openMainWindow()
            return false
        }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        hotspotObservation?.cancel()
        hotspotAdvertiser.stop()
        MacDisplayAwakeController.shared.stop()
        GuestScreenInput.releaseHeldInput()
        model?.stopPersonalDiscovery()
        model?.stopCloudListening()
        terminalWorkspace?.closeAll()
    }

    func application(_ application: NSApplication, userDidAcceptCloudKitShareWith metadata: CKShare.Metadata) {
        cloudInvitationInbox.enqueue(metadata)
        presentInvitationWindow()
    }

    func application(_ application: NSApplication, didRegisterForRemoteNotificationsWithDeviceToken token: Data) {
        KeyExchangeBridge.localRegistration = (APNSGateway.hexToken(token), PushEnvironment.current, APNSGateway.macTopic)
        sessionModel().updatePushDeviceToken(token, environment: PushEnvironment.current)
    }

    func application(_ application: NSApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        KeyExchangeBridge.localRegistration = nil
        sessionModel().reportPushRegistrationFailure(error)
    }

    func application(_ application: NSApplication, didReceiveRemoteNotification info: [String: Any]) {
        receivePush(info)
    }

    func presentationOptions(for info: [AnyHashable: Any]) -> UNNotificationPresentationOptions {
        guard MacConnectionNotice(info: info) != nil else { return [] }
        receivePush(info)
        return [.banner, .list]
    }

    private func receivePush(_ info: [AnyHashable: Any]) {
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

extension JIKAAppDelegate: UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        await MainActor.run { presentationOptions(for: notification.request.content.userInfo) }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse) async {
        guard let notice = MacConnectionNotice(info: response.notification.request.content.userInfo) else { return }
        await handleConnectionAction(response.actionIdentifier, notice: notice)
    }

    func handleConnectionAction(_ action: String, notice: MacConnectionNotice) async {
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

    func newShellTab() {
        guard workspace.canAddTab else { return }
        workspace.openLocal()
        navigation.page = .terminal
    }

    func closePage() {
        guard attachedSheet == nil else { return }
        switch navigation.page {
        case .terminal:
            if let id = workspace.selectedTabID { requestCloseTab(id) }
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
        case .local(let terminal):
            alert.messageText = L(.terminalTabCloseConfirm(terminal.number, terminal.title))
            alert.informativeText = L("terminal.tab.close.shell.hint")
        case .remote(_, _, let name):
            alert.messageText = L(.terminalTabConfirmCloseNamed(name))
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
            if !event.isARepeat { newShellTab() }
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
