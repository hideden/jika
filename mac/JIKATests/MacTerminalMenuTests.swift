import AppKit
import CryptoKit
import XCTest
@testable import JIKA

@MainActor
final class MacTerminalMenuTests: XCTestCase {
    func testCommandVPastesCopiedImageIntoLocalShellAsOnePathWithoutReturn() async throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 3, pixelsHigh: 2,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 32))
        let tiff = try XCTUnwrap(bitmap.tiffRepresentation)
        pasteboard.setData(tiff, forType: .tiff)
        let originalChange = pasteboard.changeCount
        let delegate = try isolatedDelegate(terminalPasteboard: pasteboard)
        let previousMenu = NSApp.mainMenu, previousWindows = NSApp.windowsMenu, previousServices = NSApp.servicesMenu
        let previousPolicy = NSApp.activationPolicy()
        defer {
            NSApp.windowsMenu = previousWindows
            NSApp.servicesMenu = previousServices
            NSApp.mainMenu = previousMenu
            NSApp.setActivationPolicy(previousPolicy)
        }
        delegate.installMainMenu()
        delegate.openTerminalWindow()
        let window = try workspaceWindow(of: delegate)
        defer { window.workspace.closeAll(); window.close() }
        let display = try XCTUnwrap(window.workspace.selectedDisplay)
        let deadline = ContinuousClock.now + .seconds(12)
        while !display.canPaste, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(30)) }
        let web = try XCTUnwrap(display.desktopWebView)
        window.makeFirstResponder(web)
        let bar = try XCTUnwrap(NSApp.mainMenu)
        let paste = try XCTUnwrap(bar.item(withTitle: L("action.edit"))?.submenu?.item(withTitle: L("action.paste")))
        XCTAssertTrue(delegate.validateMenuItem(paste))
        var input = Data()
        display.onInput = { input.append($0) }
        let shortcut = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "v",
            charactersIgnoringModifiers: "v", isARepeat: false, keyCode: 9))
        NSApp.sendEvent(shortcut)
        let pasted = ContinuousClock.now + .seconds(8)
        while input.isEmpty, display.imagePasteError == nil, ContinuousClock.now < pasted {
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertNil(display.imagePasteError)
        let argument = String(decoding: input, as: UTF8.self)
            .replacingOccurrences(of: "\u{1b}[200~", with: "").replacingOccurrences(of: "\u{1b}[201~", with: "")
        let path = argument.trimmingCharacters(in: CharacterSet(charactersIn: "'"))
        XCTAssertTrue(path.hasPrefix("/"))
        XCTAssertFalse(path.contains("\n") || path.contains("\r"))
        let saved = URL(fileURLWithPath: path)
        XCTAssertEqual(saved.pathExtension, "png")
        XCTAssertTrue(saved.lastPathComponent.hasPrefix("JIKA-"))
        XCTAssertEqual(saved.deletingLastPathComponent(), try MacTerminalClipboard.imageDirectory())
        let image = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: saved)))
        defer { try? FileManager.default.removeItem(at: saved) }
        XCTAssertEqual(image.pixelsWide, 3)
        XCTAssertEqual(image.pixelsHigh, 2)
        XCTAssertEqual(pasteboard.changeCount, originalChange)
        XCTAssertEqual(pasteboard.data(forType: .tiff), tiff)
    }

    func testFinderImageDropInsertsTheOriginalQuotedPathIntoTheSelectedShell() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = folder.appendingPathComponent("It's $5.png")
        let text = folder.appendingPathComponent("notes.txt")
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 3, pixelsHigh: 2,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 32))
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: image)
        try Data().write(to: text)
        let previousPolicy = NSApp.activationPolicy()
        defer { NSApp.setActivationPolicy(previousPolicy) }
        let delegate = try isolatedDelegate()
        delegate.openTerminalWindow()
        let window = try workspaceWindow(of: delegate)
        defer { window.workspace.closeAll(); window.close() }
        let display = try XCTUnwrap(window.workspace.selectedDisplay)
        let ready = ContinuousClock.now + .seconds(12)
        while !display.canInsertImagePath, ContinuousClock.now < ready { try await Task.sleep(for: .milliseconds(30)) }
        XCTAssertTrue(display.canInsertImagePath)
        let web = try XCTUnwrap(display.desktopWebView)
        XCTAssertTrue(web.registeredDraggedTypes.contains(.fileURL))

        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let drag = TerminalTestDrag(pasteboard: pasteboard)
        for files in [[text], [image, text]] {
            pasteboard.clearContents()
            XCTAssertTrue(pasteboard.writeObjects(files.map { $0 as NSURL }))
            XCTAssertTrue(web.draggingEntered(drag).isEmpty)
            XCTAssertFalse(web.prepareForDragOperation(drag))
            web.draggingExited(drag)
        }

        var input = Data()
        display.onInput = { input.append($0) }
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.writeObjects([image as NSURL]))
        XCTAssertEqual(web.draggingEntered(drag), .copy)
        XCTAssertTrue(web.prepareForDragOperation(drag))
        XCTAssertTrue(web.performDragOperation(drag))
        let pasted = ContinuousClock.now + .seconds(8)
        while input.isEmpty, ContinuousClock.now < pasted { try await Task.sleep(for: .milliseconds(30)) }
        let argument = String(decoding: input, as: UTF8.self)
            .replacingOccurrences(of: "\u{1b}[200~", with: "").replacingOccurrences(of: "\u{1b}[201~", with: "")
        XCTAssertEqual(argument, "'\(folder.path)/It'\\''s $5.png'")
        XCTAssertEqual(try Data(contentsOf: image), png)

        delegate.openHomePage()
        let hidden = ContinuousClock.now + .seconds(3)
        while display.canInsertImagePath, ContinuousClock.now < hidden { try await Task.sleep(for: .milliseconds(30)) }
        XCTAssertTrue(web.draggingEntered(drag).isEmpty)
    }

    func testStatusMenuOpensHomeAndKeepsTheExistingShell() throws {
        let oldPolicy = NSApp.activationPolicy()
        defer { NSApp.setActivationPolicy(oldPolicy) }
        let delegate = try isolatedDelegate()
        let menu = delegate.makeStatusMenu()
        let open = try XCTUnwrap(menu.item(withTitle: L(.menuOpenApp(JIKABrand.name))))
        let action = try XCTUnwrap(open.action)

        XCTAssertTrue(NSApp.sendAction(action, to: open.target, from: open))
        let window = try workspaceWindow(of: delegate)
        defer { window.workspace.closeAll(); window.close() }
        XCTAssertEqual(window.navigation.page, .home)
        XCTAssertFalse(window.workspace.hasTabs)

        delegate.openTerminalWindow()
        let shell = try XCTUnwrap(window.workspace.localTerminals.first)
        XCTAssertEqual(window.navigation.page, .terminal)
        window.performClose(nil)
        XCTAssertFalse(window.isVisible)

        XCTAssertTrue(NSApp.sendAction(action, to: open.target, from: open))
        XCTAssertTrue(try workspaceWindow(of: delegate) === window)
        XCTAssertEqual(window.navigation.page, .home)
        XCTAssertEqual(window.workspace.tabs.map(\.id), [shell.id])
        XCTAssertEqual(shell.state, .active)
    }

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

    func testStatusMenuStartsWithConnectedDevicesWhatTheyUseAndDisconnect() throws {
        let delegate = try isolatedDelegate()
        let menu = delegate.makeStatusMenu(hasLid: false)
        let open = try XCTUnwrap(menu.item(withTitle: L(.menuOpenApp(JIKABrand.name))))
        let fixed = Array(menu.items[menu.index(of: open)...])
        func section() -> [NSMenuItem] { Array(menu.items[..<menu.index(of: open)]) }
        // What a device uses is a subtitle where the system has one, and part of the title before that.
        func shown(_ item: NSMenuItem) -> String {
            if #available(macOS 14.4, *), let usage = item.subtitle, !usage.isEmpty { return "\(item.title) — \(usage)" }
            return item.title
        }

        XCTAssertEqual(section().map(\.title), [L("menu.status.none"), ""])
        let none = try XCTUnwrap(section().first)
        XCTAssertNil(none.action)
        XCTAssertFalse(none.isEnabled)
        XCTAssertFalse(none.hasSubmenu)
        XCTAssertEqual(section().last?.isSeparatorItem, true)

        let phone = MacConnections.ActiveConnection(id: .registered("phone"), incoming: true, name: "Test iPhone",
                                                    symbol: "iphone", uses: [.screenControl, .terminal])
        let guest = MacConnections.ActiveConnection(id: .receivedGuest(7), incoming: true, name: "Guest", symbol: "person")
        let mac = MacConnections.ActiveConnection(id: .link("mac"), incoming: false, name: "Test Mac",
                                                  symbol: "laptopcomputer", uses: [.terminal, .tool(.files)])
        delegate.updateStatusMenu(menu, connections: [phone, guest, mac])
        let listed = section()
        XCTAssertEqual(listed.map { shown($0) }, [
            L("connection.incoming.mac.badge"),
            "Test iPhone — \(L("menu.status.screen.controlling")) · \(L("terminal.title"))",
            "Guest",
            L("connection.outgoing.mac.badge"),
            "Test Mac — \(L("terminal.title")) · \(L("files.sharing.title"))",
            L("menu.status.disconnect.all"),
            "",
        ])
        guard listed.count == 7 else { return }
        XCTAssertTrue(listed[0].isSectionHeader)
        XCTAssertTrue(listed[3].isSectionHeader)
        XCTAssertNotNil(listed[1].image)
        for (row, connection) in [(listed[1], phone), (listed[2], guest), (listed[4], mac)] {
            XCTAssertEqual(row.submenu?.items.count, 1)
            let disconnect = try XCTUnwrap(row.submenu?.items.first)
            XCTAssertEqual(disconnect.title, L("menu.status.disconnect.device"))
            XCTAssertEqual(disconnect.representedObject as? MacConnections.ActiveConnection.ID, connection.id)
            XCTAssertTrue(disconnect.target === delegate)
            XCTAssertNotNil(disconnect.action)
            XCTAssertTrue(delegate.validateMenuItem(disconnect))
        }
        XCTAssertTrue(listed[5].target === delegate)
        XCTAssertNotNil(listed[5].action)
        XCTAssertTrue(delegate.validateMenuItem(listed[5]))
        XCTAssertTrue(menu.items.dropFirst(listed.count).elementsEqual(fixed) { $0 === $1 })

        // Each update replaces the section and leaves the rest of the menu alone.
        delegate.updateStatusMenu(menu, connections: [mac])
        XCTAssertEqual(section().map(\.title).first, L("connection.outgoing.mac.badge"))
        XCTAssertEqual(section().count, 4)
        delegate.updateStatusMenu(menu, connections: [])
        XCTAssertEqual(section().map(\.title), [L("menu.status.none"), ""])
        XCTAssertTrue(menu.items.dropFirst(2).elementsEqual(fixed) { $0 === $1 })
    }

    func testQuitIsConfirmedOnlyWhenSomethingWouldBeLostAndNeverForASystemQuit() throws {
        for running in [false, true] {
            for connected in [false, true] {
                XCTAssertEqual(JIKAAppDelegate.needsQuitConfirmation(runningCommand: running, activeConnection: connected,
                                                                     systemInitiated: false), running || connected)
                XCTAssertFalse(JIKAAppDelegate.needsQuitConfirmation(runningCommand: running, activeConnection: connected,
                                                                     systemInitiated: true))
            }
        }

        func quitEvent() -> NSAppleEventDescriptor {
            NSAppleEventDescriptor(eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEQuitApplication),
                                   targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID),
                                   transactionID: AETransactionID(kAnyTransactionID))
        }
        XCTAssertFalse(JIKAAppDelegate.isSystemQuit(nil))
        XCTAssertFalse(JIKAAppDelegate.isSystemQuit(quitEvent()))
        // The system says why when it quits the app to log out, restart or shut down. A quit from the menu or the Dock does not.
        for why in [kAEReallyLogOut, kAERestart, kAEShutDown, kAEQuitAll] {
            let attribute = quitEvent(), parameter = quitEvent()
            attribute.setAttribute(NSAppleEventDescriptor(enumCode: OSType(why)), forKeyword: AEKeyword(kAEQuitReason))
            parameter.setParam(NSAppleEventDescriptor(enumCode: OSType(why)), forKeyword: AEKeyword(kAEQuitReason))
            XCTAssertTrue(JIKAAppDelegate.isSystemQuit(attribute))
            XCTAssertTrue(JIKAAppDelegate.isSystemQuit(parameter))
        }

        // A delegate that never showed its menu bar item is not running as the app, which is how every hosted test runs.
        XCTAssertEqual(try isolatedDelegate().applicationShouldTerminate(NSApp), .terminateNow)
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

    func testCommandNAndDraggingLiveTabBetweenWindowsAndOntoDesktop() async throws {
        let oldMenu = NSApp.mainMenu, oldWindows = NSApp.windowsMenu, oldServices = NSApp.servicesMenu
        let oldPolicy = NSApp.activationPolicy()
        let delegate = try isolatedDelegate()
        func windows() -> [UnifiedWorkspaceWindow] {
            NSApp.orderedWindows.compactMap { $0 as? UnifiedWorkspaceWindow }.filter { $0.delegate === delegate && $0.isVisible }
        }
        defer {
            delegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
            windows().forEach { $0.close() }
            NSApp.windowsMenu = oldWindows
            NSApp.servicesMenu = oldServices
            NSApp.mainMenu = oldMenu
            NSApp.setActivationPolicy(oldPolicy)
        }
        func wait(_ predicate: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while !predicate() {
                guard ContinuousClock.now < deadline else { throw CocoaError(.coderValueNotFound) }
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        delegate.installMainMenu()
        delegate.openTerminalWindow()
        let main = try XCTUnwrap(windows().first)
        delegate.newTerminalTab()
        let shell = try XCTUnwrap(main.workspace.localTerminals.last)
        let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: 0, windowNumber: main.windowNumber, context: nil, characters: "n",
            charactersIgnoringModifiers: "n", isARepeat: false, keyCode: 45))
        NSApp.sendEvent(key)
        try await wait { windows().count == 2 }
        let sibling = try XCTUnwrap(windows().first { $0 !== main })
        XCTAssertTrue(delegate.activeTerminalWorkspace === sibling.workspace)
        XCTAssertEqual(sibling.workspace.localTerminals.count, 1)
        let area = try XCTUnwrap(main.screen).visibleFrame
        main.setFrame(NSRect(x: area.minX, y: area.maxY - 420, width: 560, height: 400), display: true)
        sibling.setFrame(NSRect(x: area.maxX - 560, y: area.minY + 10, width: 560, height: 400), display: true)

        func drag(_ tabID: UUID, from window: UnifiedWorkspaceWindow, to screen: NSPoint,
                  destination: UnifiedWorkspaceWindow? = nil, cancel: Bool = false) async throws {
            window.makeKeyAndOrderFront(nil)
            try await wait { window.workspace.stripAnchor?.window === window }
            window.contentView?.layoutSubtreeIfNeeded()
            let anchor = try XCTUnwrap(window.workspace.stripAnchor)
            let index = try XCTUnwrap(window.workspace.tabs.firstIndex { $0.id == tabID })
            let width = window.workspace.tabSlotWidth
            let start = anchor.convert(NSPoint(x: (CGFloat(index) + 0.35) * width, y: 16), to: nil)
            let end = window.convertPoint(fromScreen: screen)
            func event(_ type: NSEvent.EventType, _ p: NSPoint) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: type, location: p, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            }
            for step in 1...8 {
                let f = CGFloat(step) / 8
                NSApp.postEvent(try event(.leftMouseDragged, .init(x: start.x + f * (end.x - start.x),
                                                                    y: start.y + f * (end.y - start.y))), atStart: false)
            }
            let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: end, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                isARepeat: false, keyCode: 53))
            let up = try event(.leftMouseUp, end)
            // Keep the mouse down over the destination for a frame before inspecting the actual windows.
            var inspected = false
            let inspectAndRelease: @MainActor () -> Void = {
                if let panel = NSApp.windows.compactMap({ $0 as? MacWorkspaceTabDragPanel })
                    .first(where: { $0.isVisible && $0.tabID == tabID }) {
                    XCTAssertTrue(panel.ignoresMouseEvents)
                    XCTAssertFalse(panel.isKeyWindow)
                    XCTAssertEqual(panel.frame.minX, screen.x - (0.35 * width - 4), accuracy: 2)
                    XCTAssertEqual(panel.frame.maxY, screen.y + 18, accuracy: 2)
                } else { XCTFail("The dragged tab must float under the pointer until release") }
                XCTAssertTrue(window.workspace.tabs.contains { $0.id == tabID })
                if let destination {
                    XCTAssertEqual(destination.workspace.incomingTabInsertion, destination.workspace.insertionIndex(at: screen))
                }
                inspected = true
                if cancel { NSApp.postEvent(escape, atStart: false) }
                NSApp.postEvent(up, atStart: false)
            }
            let release = Timer(timeInterval: 0.15, repeats: false) { _ in
                MainActor.assumeIsolated { inspectAndRelease() }
            }
            RunLoop.main.add(release, forMode: .common)
            window.sendEvent(try event(.leftMouseDown, start))
            try await wait { inspected }
            try await wait { !NSApp.windows.contains { $0 is MacWorkspaceTabDragPanel && $0.isVisible } }
            XCTAssertNil(destination?.workspace.incomingTabInsertion)
        }

        let drop = NSPoint(x: sibling.frame.maxX - 70, y: sibling.frame.maxY - 16)
        try await drag(shell.id, from: main, to: drop, destination: sibling, cancel: true)
        XCTAssertTrue(main.workspace.localTerminals.last === shell)
        XCTAssertEqual(sibling.workspace.tabs.count, 1)
        try await drag(shell.id, from: main, to: drop, destination: sibling)
        try await wait { sibling.workspace.selectedTabID == shell.id && shell.display.desktopWebView?.window === sibling }
        XCTAssertEqual(main.workspace.tabs.count, 1)
        XCTAssertEqual(sibling.workspace.tabs.count, 2)
        let desktop = NSPoint(x: area.minX + 4, y: area.minY + 3)
        try await drag(shell.id, from: sibling, to: desktop)
        try await wait { windows().count == 3 }
        let detached = try XCTUnwrap(windows().first { $0 !== sibling && $0 !== main })
        try await wait { shell.display.desktopWebView?.window === detached }
        XCTAssertTrue(detached.workspace.localTerminals.first === shell)
        XCTAssertEqual(sibling.workspace.tabs.count, 1)
        detached.performClose(nil)
        try await wait { windows().count == 2 && shell.display.desktopWebView?.window === main }
        XCTAssertTrue(main.workspace.localTerminals.last === shell)
        XCTAssertEqual(shell.state, .active)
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

    func testNewInstallsStartOnHomeAndExistingInstallsKeepTheirStartupShell() throws {
        let key = MacLaunchPreferences.skipShellOnLaunchKey
        func defaults() throws -> (UserDefaults, String) {
            let suite = "JIKA.LaunchPreferenceTest." + UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            addTeardownBlock { @MainActor in defaults.removePersistentDomain(forName: suite) }
            return (defaults, suite)
        }

        let (fresh, freshSuite) = try defaults()
        XCTAssertTrue(MacLaunchPreferences.skipsShellOnLaunch(in: fresh))
        MacLaunchPreferences.settleSkipShellOnLaunch(in: fresh, domain: freshSuite)
        XCTAssertEqual(fresh.object(forKey: key) as? Bool, true)

        // An install that has run before but never changed the setting.
        let (existing, existingSuite) = try defaults()
        existing.set(true, forKey: MacScreenSharingPreferences.displayAwakeEnabledKey)
        MacLaunchPreferences.settleSkipShellOnLaunch(in: existing, domain: existingSuite)
        XCTAssertEqual(existing.object(forKey: key) as? Bool, false)
        XCTAssertFalse(MacLaunchPreferences.skipsShellOnLaunch(in: existing))

        // A saved choice is never replaced.
        existing.set(true, forKey: key)
        fresh.set(false, forKey: key)
        MacLaunchPreferences.settleSkipShellOnLaunch(in: existing, domain: existingSuite)
        MacLaunchPreferences.settleSkipShellOnLaunch(in: fresh, domain: freshSuite)
        XCTAssertEqual(existing.object(forKey: key) as? Bool, true)
        XCTAssertEqual(fresh.object(forKey: key) as? Bool, false)
    }

    private func workspaceWindow(of delegate: JIKAAppDelegate) throws -> UnifiedWorkspaceWindow {
        let windows = NSApp.windows.compactMap { $0 as? UnifiedWorkspaceWindow }.filter { $0.delegate === delegate && $0.isVisible }
        XCTAssertEqual(windows.count, 1)
        return try XCTUnwrap(windows.first)
    }

    private func isolatedDelegate(paired: Bool = false, skipShellOnLaunch: Bool = false,
                                  terminalPasteboard: NSPasteboard = .general) throws -> JIKAAppDelegate {
        let suite = "JIKA.WorkspaceMenuTest." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(skipShellOnLaunch, forKey: MacLaunchPreferences.skipShellOnLaunchKey)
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
        return JIKAAppDelegate(model: model, windowAutosaveName: suite, preferences: defaults,
                               terminalPasteboard: terminalPasteboard)
    }
}

@MainActor
final class TerminalTestDrag: NSObject, NSDraggingInfo {
    let draggingPasteboard: NSPasteboard
    let draggingDestinationWindow: NSWindow? = nil
    let draggingSourceOperationMask: NSDragOperation = .copy
    let draggingLocation = NSPoint.zero
    let draggedImageLocation = NSPoint.zero
    nonisolated var draggedImage: NSImage? { nil }
    let draggingSource: Any? = nil
    let draggingSequenceNumber = 1
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 0
    let springLoadingHighlight: NSSpringLoadingHighlight = .none

    init(pasteboard: NSPasteboard) { draggingPasteboard = pasteboard }

    func slideDraggedImage(to screenPoint: NSPoint) {}
    func resetSpringLoading() {}
    func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass],
                                searchOptions: [NSPasteboard.ReadingOptionKey: Any],
                                using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
}
