import AppKit
import CryptoKit
import XCTest
@testable import JIKA

@MainActor
final class MacTerminalMenuTests: XCTestCase {
    func testStatusMenuTogglesSavedDisplayAwakeModeAndReflectsSettings() throws {
        let suite = "JIKA.AwakeMenu." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let delegate = JIKAAppDelegate(preferences: defaults)
        let menu = delegate.makeStatusMenu()
        let item = try XCTUnwrap(menu.item(withTitle: L("screen.lock.prevent")))
        let action = try XCTUnwrap(item.action)

        for legacy in [nil, "system", "whileSharing", "whileRunning"] {
            defaults.removePersistentDomain(forName: suite)
            defaults.set(legacy, forKey: MacScreenSharingPreferences.displayAwakeModeKey)
            MacScreenSharingPreferences.migrateDisplayAwakePreference(in: defaults)
            let wasEnabled = legacy == "whileSharing" || legacy == "whileRunning"
            XCTAssertFalse(defaults.bool(forKey: MacScreenSharingPreferences.keepAwakeWithLidClosedKey))
            XCTAssertTrue(delegate.validateMenuItem(item))
            XCTAssertEqual(item.state, wasEnabled ? .on : .off)
            XCTAssertEqual(MacScreenSharingPreferences.displayAwakeMode(in: defaults),
                           legacy == "whileSharing" ? .whileSharing : .whileRunning)
        }

        MacScreenSharingPreferences.setDisplayAwakeEnabled(false, in: defaults)
        MacScreenSharingPreferences.saveDisplayAwakeMode(.whileSharing, in: defaults)
        MacScreenSharingPreferences.setKeepAwakeWithLidClosed(true, in: defaults)
        XCTAssertTrue(delegate.validateMenuItem(item))
        XCTAssertEqual(item.state, .off)
        XCTAssertTrue(NSApp.sendAction(action, to: item.target, from: item))
        XCTAssertEqual(item.state, .on)
        XCTAssertTrue(NSApp.sendAction(action, to: item.target, from: item))
        XCTAssertEqual(item.state, .off)
        MacScreenSharingPreferences.migrateDisplayAwakePreference(in: defaults)
        XCTAssertFalse(delegate.isScreenLockPreventionEnabled)
        XCTAssertTrue(defaults.bool(forKey: MacScreenSharingPreferences.keepAwakeWithLidClosedKey))
        XCTAssertEqual(MacScreenSharingPreferences.displayAwakeMode(in: defaults), .whileSharing)
    }

    func testStatusMenuClosedLidOptionFollowsParentAndSavedPreference() throws {
        let suite = "JIKA.LidMenu." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let delegate = JIKAAppDelegate(preferences: defaults)
        let title = L("screen.lock.closed.lid")
        XCTAssertNil(delegate.makeStatusMenu(hasLid: false).item(withTitle: title))

        let menu = delegate.makeStatusMenu(hasLid: true)
        let parent = try XCTUnwrap(menu.item(withTitle: L("screen.lock.prevent")))
        let child = try XCTUnwrap(menu.item(withTitle: title))
        let action = try XCTUnwrap(child.action)
        XCTAssertEqual(menu.index(of: child), menu.index(of: parent) + 1)
        XCTAssertEqual(child.indentationLevel, parent.indentationLevel + 1)
        XCTAssertFalse(child.isHidden)
        XCTAssertFalse(delegate.validateMenuItem(child))

        MacScreenSharingPreferences.setDisplayAwakeEnabled(true, in: defaults)
        XCTAssertTrue(delegate.validateMenuItem(child))
        XCTAssertEqual(child.state, .off)
        XCTAssertTrue(NSApp.sendAction(action, to: child.target, from: child))
        XCTAssertTrue(defaults.bool(forKey: MacScreenSharingPreferences.keepAwakeWithLidClosedKey))
        XCTAssertTrue(delegate.validateMenuItem(child))
        XCTAssertEqual(child.state, .on)

        MacScreenSharingPreferences.setDisplayAwakeEnabled(false, in: defaults)
        XCTAssertFalse(delegate.validateMenuItem(child))
        XCTAssertEqual(child.state, .off)
        XCTAssertTrue(defaults.bool(forKey: MacScreenSharingPreferences.keepAwakeWithLidClosedKey))
        MacScreenSharingPreferences.setDisplayAwakeEnabled(true, in: defaults)
        XCTAssertTrue(delegate.validateMenuItem(child))
        XCTAssertEqual(child.state, .on)
        XCTAssertTrue(NSApp.sendAction(action, to: child.target, from: child))
        XCTAssertFalse(defaults.bool(forKey: MacScreenSharingPreferences.keepAwakeWithLidClosedKey))
    }

    func testMenusSwitchPagesInOneWindowAndPreserveTheSelectedSettingsPane() async throws {
        let delegate = try isolatedDelegate()
        let oldMenu = NSApp.mainMenu
        let oldWindowsMenu = NSApp.windowsMenu
        let oldServicesMenu = NSApp.servicesMenu
        let oldPolicy = NSApp.activationPolicy()
        defer {
            NSApp.windowsMenu = oldWindowsMenu
            NSApp.servicesMenu = oldServicesMenu
            NSApp.mainMenu = oldMenu
            NSApp.setActivationPolicy(oldPolicy)
        }
        delegate.installMainMenu()
        let bar = try XCTUnwrap(NSApp.mainMenu)
        let application = try XCTUnwrap(bar.items.first?.submenu)
        let appName = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
        XCTAssertEqual(application.title, appName)
        XCTAssertNotNil(application.item(withTitle: L(.menuAboutApp(appName))))
        let preferences = try XCTUnwrap(application.item(withTitle: L("menu.settings")))
        XCTAssertEqual(preferences.keyEquivalent, ",")
        let shell = try XCTUnwrap(bar.item(withTitle: L("terminal.shell"))?.submenu)
        let newTab = try XCTUnwrap(shell.item(withTitle: L("terminal.tab.new.terminal")))
        XCTAssertEqual(newTab.keyEquivalent, "t")
        let view = try XCTUnwrap(bar.item(withTitle: L("menu.view"))?.submenu)
        XCTAssertEqual(view.item(withTitle: L("terminal.text.smaller"))?.keyEquivalent, "-")
        let edit = try XCTUnwrap(bar.item(withTitle: L("action.edit"))?.submenu)
        let search = try XCTUnwrap(edit.item(withTitle: L("search.find")))
        XCTAssertFalse(delegate.validateMenuItem(search))

        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(preferences.action), to: preferences.target, from: preferences))
        let window = try workspaceWindow(of: delegate)
        defer { window.close() }
        XCTAssertEqual(window.title, appName)
        XCTAssertTrue(window.isVisible)
        XCTAssertEqual(window.navigation.page, .settings)
        XCTAssertEqual(window.navigation.preferences, .connection)
        window.navigation.preferences = .screen
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(preferences.action), to: preferences.target, from: preferences))
        XCTAssertTrue(try workspaceWindow(of: delegate) === window)
        XCTAssertEqual(window.navigation.preferences, .screen)
        window.closePage()
        XCTAssertEqual(window.navigation.page, .home)
        XCTAssertTrue(window.isVisible)

        // The home and settings buttons sit within the native title area, next to the traffic lights.
        // Exercise their actual mouse targets; a title bar that swallows clicks can still look correct.
        try await Task.sleep(for: .milliseconds(100))
        let closeButton = try XCTUnwrap(window.standardWindowButton(.closeButton))
        let buttonCenterY = closeButton.convert(closeButton.bounds, to: nil).midY
        XCTAssertEqual(window.frame.height - buttonCenterY, 16, accuracy: 3)
        func clickBar(at x: CGFloat) async throws {
            let point = NSPoint(x: x, y: buttonCenterY)
            func event(_ type: NSEvent.EventType) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                                 timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: window.windowNumber, context: nil,
                                                 eventNumber: 1, clickCount: 1, pressure: 1))
            }
            NSApp.postEvent(try event(.leftMouseUp), atStart: true)
            window.sendEvent(try event(.leftMouseDown))
            try await Task.sleep(for: .milliseconds(100))
        }
        try await clickBar(at: 127)
        XCTAssertEqual(window.navigation.page, .settings)
        try await clickBar(at: 93)
        XCTAssertEqual(window.navigation.page, .home)
        // Create tabs through the localized Shell menu. The tab-strip tests exercise the moving plus button.
        XCTAssertFalse(window.workspace.hasTabs)
        defer { window.workspace.closeAll() }
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(newTab.action), to: newTab.target, from: newTab))
        XCTAssertEqual(window.navigation.page, .terminal)
        XCTAssertEqual(window.workspace.tabs.count, 1)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(newTab.action), to: newTab.target, from: newTab))
        let tabs = window.workspace.tabs
        XCTAssertEqual(tabs.count, 2)
        guard tabs.count == 2 else { return }
        await Task.yield()
        window.contentView?.layoutSubtreeIfNeeded()
        // The first two tabs stay next to Home and Settings, even in a wide window.
        try await clickBar(at: 250)
        XCTAssertEqual(window.workspace.selectedTabID, tabs[0].id)
        try await clickBar(at: 440)
        XCTAssertEqual(window.workspace.selectedTabID, tabs[1].id)
    }

    func testCommandCommaOpensTerminalSettingsAndClosingThemKeepsTheShell() async throws {
        let delegate = try isolatedDelegate()
        let oldMenu = NSApp.mainMenu
        let oldWindowsMenu = NSApp.windowsMenu
        let oldServicesMenu = NSApp.servicesMenu
        let oldPolicy = NSApp.activationPolicy()
        defer {
            NSApp.windowsMenu = oldWindowsMenu
            NSApp.servicesMenu = oldServicesMenu
            NSApp.mainMenu = oldMenu
            NSApp.setActivationPolicy(oldPolicy)
        }
        delegate.installMainMenu()
        delegate.newTerminalTab()
        let terminal = try workspaceWindow(of: delegate)
        defer {
            delegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
            terminal.close()
        }
        let workspace = try XCTUnwrap(delegate.activeTerminalWorkspace)
        let tab = try XCTUnwrap(workspace.selectedTabID)
        let display = try XCTUnwrap(workspace.selectedDisplay)
        display.append(Data("JIKA-search-probe\r\n".utf8))
        _ = try await display.snapshot()
        let commandF = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                                                      timestamp: 0, windowNumber: terminal.windowNumber, context: nil,
                                                      characters: "f", charactersIgnoringModifiers: "f",
                                                      isARepeat: false, keyCode: 3))
        XCTAssertTrue(try XCTUnwrap(NSApp.mainMenu).performKeyEquivalent(with: commandF))
        let fieldDeadline = ContinuousClock.now + .seconds(5)
        while !(terminal.firstResponder is NSTextView) && ContinuousClock.now < fieldDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let fieldEditor = try XCTUnwrap(terminal.firstResponder as? NSTextView,
                                        "Search field did not receive focus: \(String(describing: terminal.firstResponder))")
        fieldEditor.insertText("JIKA-search-probe", replacementRange: fieldEditor.selectedRange())
        let matchDeadline = ContinuousClock.now + .seconds(4)
        while !display.hasTextSelection && ContinuousClock.now < matchDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(fieldEditor.string, "JIKA-search-probe")
        XCTAssertTrue(display.hasTextSelection)
        let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                                    timestamp: 0, windowNumber: terminal.windowNumber, context: nil,
                                                    characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                                                    isARepeat: false, keyCode: 53))
        terminal.sendEvent(escape)
        let web = try XCTUnwrap(display.desktopWebView)
        func terminalHasFocus() -> Bool {
            guard let responder = terminal.firstResponder as? NSView else { return false }
            return responder === web || responder.isDescendant(of: web)
        }
        let closeDeadline = ContinuousClock.now + .seconds(3)
        while (display.hasTextSelection || !terminalHasFocus()) && ContinuousClock.now < closeDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(display.hasTextSelection)
        XCTAssertTrue(terminalHasFocus(), "Input target after closing search: \(String(describing: terminal.firstResponder))")
        let commandComma = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                                                         timestamp: 0, windowNumber: terminal.windowNumber, context: nil,
                                                         characters: ",", charactersIgnoringModifiers: ",",
                                                         isARepeat: false, keyCode: 43))
        XCTAssertTrue(try XCTUnwrap(NSApp.mainMenu).performKeyEquivalent(with: commandComma))
        XCTAssertTrue(try workspaceWindow(of: delegate) === terminal)
        XCTAssertEqual(terminal.navigation.page, .settings)
        XCTAssertEqual(terminal.navigation.preferences, .terminal)
        XCTAssertNil(delegate.activeTerminalWorkspace)
        terminal.closePage()
        XCTAssertTrue(terminal.isVisible)
        XCTAssertEqual(terminal.navigation.page, .terminal)
        XCTAssertEqual(workspace.selectedTabID, tab)
        XCTAssertEqual(workspace.localTerminals.first?.state, .active)
    }

    func testBrowserTabCommandsApplyToTheKeyWindow() throws {
        let delegate = try isolatedDelegate()
        let policy = NSApp.activationPolicy()
        defer { NSApp.setActivationPolicy(policy) }
        delegate.openHomePage()
        let home = try workspaceWindow(of: delegate)
        defer { home.close() }
        let window = MacBrowserWindow(session: home.workspace.model.browser)
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 500, height: 320))
        delegate.presentPeerWindow(window)
        defer {
            if window.isVisible { window.close() }
            delegate.peerWindowDidClose(window)
        }
        let newTab = NSMenuItem(title: "", action: #selector(delegate.newTerminalTab), keyEquivalent: "t")
        let close = NSMenuItem(title: "", action: NSSelectorFromString("closeTabOrWindow"), keyEquivalent: "w")
        func send(_ item: NSMenuItem) throws {
            XCTAssertTrue(delegate.validateMenuItem(item))
            XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: delegate, from: item))
        }

        let first = window.browserTabs.selectedTab
        try send(newTab)
        XCTAssertEqual(newTab.title, L("browser.tab.new"))
        XCTAssertEqual(window.browserTabs.tabs.count, 2)
        try send(close)
        XCTAssertEqual(close.title, L("browser.tab.close"))
        XCTAssertTrue(window.browserTabs.selectedTab === first)
        XCTAssertTrue(window.isVisible)
        try send(close)
        XCTAssertFalse(window.isVisible)
        XCTAssertFalse(home.workspace.hasTabs)
    }

    func testUserLaunchOpensOneLocalShellRegardlessOfPairingAndWindowCloseKeepsShells() async throws {
        let oldPolicy = NSApp.activationPolicy()
        defer { NSApp.setActivationPolicy(oldPolicy) }
        for paired in [false, true] {
            let delegate = try isolatedDelegate(paired: paired)
            XCTAssertTrue(delegate.applicationShouldOpenUntitledFile(NSApp))
            XCTAssertTrue(delegate.applicationOpenUntitledFile(NSApp))
            let window = try workspaceWindow(of: delegate)
            defer {
                window.close()
                delegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
            }
            XCTAssertEqual(window.navigation.page, .terminal)
            XCTAssertEqual(window.workspace.localTerminals.count, 1)
            XCTAssertTrue(delegate.applicationOpenUntitledFile(NSApp))
            delegate.openTerminalWindow()
            let shell = try XCTUnwrap(window.workspace.localTerminals.first)
            XCTAssertEqual(window.workspace.tabs.count, 1)
            delegate.newTerminalTab()
            XCTAssertEqual(window.workspace.tabs.count, 2)
            delegate.openHomePage()
            XCTAssertNil(delegate.activeTerminalWorkspace)
            delegate.openPreferences()
            let command1 = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                                                         timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                         characters: "1", charactersIgnoringModifiers: "1",
                                                         isARepeat: false, keyCode: 18))
            XCTAssertTrue(window.performKeyEquivalent(with: command1))
            XCTAssertEqual(window.navigation.page, .terminal)
            XCTAssertEqual(window.workspace.selectedTabID, shell.id)
            window.performClose(nil)
            XCTAssertFalse(window.isVisible)
            XCTAssertEqual(NSApp.activationPolicy(), .accessory)
            XCTAssertEqual(window.workspace.localTerminals.count, 2)
            XCTAssertEqual(shell.state, .active)
            XCTAssertFalse(delegate.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false))
            XCTAssertTrue(try workspaceWindow(of: delegate) === window)
            XCTAssertEqual(window.workspace.selectedTabID, shell.id)
            window.closePage()
            try await answerCloseConfirmation(in: window, confirm: true)
            XCTAssertEqual(window.workspace.tabs.count, 1)
            window.closePage()
            try await answerCloseConfirmation(in: window, confirm: true)
            XCTAssertEqual(window.navigation.page, .home)
            XCTAssertTrue(window.isVisible)
            window.performClose(nil)
            XCTAssertFalse(delegate.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false))
            XCTAssertEqual(window.navigation.page, .home)
            XCTAssertFalse(window.workspace.hasTabs)
        }
    }

    func testClosingATabCanBeCancelledAndNeverClosesANeighbourAfterShellExit() async throws {
        let oldPolicy = NSApp.activationPolicy()
        defer { NSApp.setActivationPolicy(oldPolicy) }
        let delegate = try isolatedDelegate()
        delegate.openTerminalWindow()
        let window = try workspaceWindow(of: delegate)
        defer {
            delegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
            window.close()
        }
        let background = try XCTUnwrap(window.workspace.localTerminals.first)
        delegate.newTerminalTab()
        let current = try XCTUnwrap(window.workspace.selectedTabID)
        let commandW = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                                                     timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                     characters: "w", charactersIgnoringModifiers: "w",
                                                     isARepeat: false, keyCode: 13))
        XCTAssertTrue(window.performKeyEquivalent(with: commandW))
        let confirmation = try XCTUnwrap(window.attachedSheet)
        window.requestCloseTab(background.id)
        XCTAssertTrue(window.attachedSheet === confirmation)
        XCTAssertEqual(window.workspace.tabs.count, 2)
        try await answerCloseConfirmation(in: window, confirm: false)
        XCTAssertEqual(window.workspace.tabs.count, 2)
        XCTAssertEqual(window.workspace.selectedTabID, current)

        window.requestCloseTab(background.id)
        background.sendInput(Data("exit\n".utf8))
        let deadline = ContinuousClock.now + .seconds(8)
        while (window.workspace.tabs.count == 2 || window.attachedSheet != nil), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNil(window.attachedSheet)
        XCTAssertEqual(window.workspace.tabs.map(\.id), [current])
        delegate.newTerminalTab()
        let newTab = try XCTUnwrap(window.workspace.selectedTabID)
        window.requestCloseTab(newTab)
        window.workspace.selectTab(current)
        try await answerCloseConfirmation(in: window, confirm: true)
        XCTAssertEqual(window.workspace.tabs.map(\.id), [current])
        XCTAssertEqual(window.workspace.selectedTabID, current)
        XCTAssertEqual(window.navigation.page, .terminal)
    }

    private func answerCloseConfirmation(in window: NSWindow, confirm: Bool) async throws {
        let sheet = try XCTUnwrap(window.attachedSheet)
        window.endSheet(sheet, returnCode: confirm ? .alertSecondButtonReturn : .alertFirstButtonReturn)
        let deadline = ContinuousClock.now + .seconds(4)
        while sheet.sheetParent != nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNil(sheet.sheetParent)
        await Task.yield()
    }

    func testLoginAndServiceEventsKeepTheWorkspaceInTheBackground() throws {
        let event = NSAppleEventDescriptor(eventClass: AEEventClass(kCoreEventClass),
                                           eventID: AEEventID(kAEOpenApplication), targetDescriptor: nil,
                                           returnID: AEReturnID(kAutoGenerateReturnID),
                                           transactionID: AETransactionID(kAnyTransactionID))
        XCTAssertTrue(JIKAAppDelegate.isUserOpen(event))
        for flag in [keyAELaunchedAsLogInItem, keyAELaunchedAsServiceItem] {
            event.setParam(NSAppleEventDescriptor(enumCode: OSType(flag)), forKeyword: AEKeyword(keyAEPropData))
            XCTAssertFalse(JIKAAppDelegate.isUserOpen(event))
        }
        let delegate = try isolatedDelegate(paired: true)
        delegate.application(NSApp, didReceiveRemoteNotification: [:])
        XCTAssertFalse(NSApp.windows.contains { $0.delegate === delegate })
    }

    func testSkippingTheStartupShellOpensHomeAndReopeningPreservesAnExplicitTerminal() throws {
        let oldPolicy = NSApp.activationPolicy()
        defer { NSApp.setActivationPolicy(oldPolicy) }
        let delegate = try isolatedDelegate(skipShellOnLaunch: true)
        XCTAssertTrue(delegate.applicationOpenUntitledFile(NSApp))
        let window = try workspaceWindow(of: delegate)
        defer {
            window.close()
            delegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        }
        XCTAssertEqual(window.navigation.page, .home)
        XCTAssertTrue(window.workspace.tabs.isEmpty)
        XCTAssertTrue(window.workspace.localTerminals.isEmpty)
        window.performClose(nil)
        XCTAssertFalse(delegate.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false))
        XCTAssertTrue(try workspaceWindow(of: delegate) === window)
        XCTAssertEqual(window.navigation.page, .home)
        XCTAssertTrue(window.workspace.tabs.isEmpty)

        delegate.openTerminalWindow()
        let terminal = try XCTUnwrap(window.workspace.localTerminals.first)
        XCTAssertEqual(window.navigation.page, .terminal)
        XCTAssertEqual(window.workspace.selectedTabID, terminal.id)
        window.performClose(nil)
        XCTAssertFalse(delegate.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false))
        XCTAssertTrue(try workspaceWindow(of: delegate) === window)
        XCTAssertEqual(window.navigation.page, .terminal)
        XCTAssertEqual(window.workspace.selectedTabID, terminal.id)
        XCTAssertEqual(window.workspace.localTerminals.count, 1)
    }

    private func workspaceWindow(of delegate: JIKAAppDelegate) throws -> UnifiedWorkspaceWindow {
        let windows = NSApp.windows.compactMap { $0 as? UnifiedWorkspaceWindow }.filter { $0.delegate === delegate && $0.isVisible }
        XCTAssertEqual(windows.count, 1)
        return try XCTUnwrap(windows.first)
    }

    private func isolatedDelegate(paired: Bool = false, skipShellOnLaunch: Bool = false) throws -> JIKAAppDelegate {
        let suite = "JIKA.WorkspaceMenuTest." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        if skipShellOnLaunch { defaults.set(true, forKey: MacLaunchPreferences.skipShellOnLaunchKey) }
        func identity() throws -> PairingIdentity {
            try PairingIdentity(keyMaterial: Curve25519.Signing.PrivateKey().rawRepresentation
                                + Curve25519.KeyAgreement.PrivateKey().rawRepresentation, defaults: defaults, now: Date.init)
        }
        let local = try identity()
        if paired { try local.pair(with: identity().pairingCode) }
        let model = SessionModel(role: .mac, identityProvider: { local }, cloudPreferences: defaults)
        addTeardownBlock { @MainActor in
            defaults.removePersistentDomain(forName: suite)
            NSWindow.removeFrame(usingName: suite + ".v2")
        }
        return JIKAAppDelegate(model: model, windowAutosaveName: suite, preferences: defaults)
    }
}
