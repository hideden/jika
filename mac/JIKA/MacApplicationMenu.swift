import AppKit
import UniformTypeIdentifiers
import WebKit

extension Notification.Name {
    static let terminalSearchAction = Notification.Name("JIKA.terminalSearchAction")
}

@MainActor
extension JIKAAppDelegate: NSMenuItemValidation {
    func installMainMenu() {
        let bar = NSMenu()
        let application = bar.submenu("\(JIKABrand.name)")
        application.command(.menuAboutApp(JIKABrand.name), #selector(NSApplication.orderFrontStandardAboutPanel(_:)), target: NSApp)
        application.addItem(.separator())
        application.command("menu.settings", #selector(openPreferences), ",", target: self)
        application.addItem(.separator())
        NSApp.servicesMenu = application.submenu("menu.services")
        application.addItem(.separator())
        application.command(.menuHideApp(JIKABrand.name), #selector(NSApplication.hide(_:)), "h", target: NSApp)
        application.command("menu.app.hide.others", #selector(NSApplication.hideOtherApplications(_:)), "h",
                            modifiers: [.option, .command], target: NSApp)
        application.command("menu.app.show.all", #selector(NSApplication.unhideAllApplications(_:)), target: NSApp)
        application.addItem(.separator())
        application.command(.menuQuitApp(JIKABrand.name), #selector(NSApplication.terminate(_:)), "q", target: NSApp)

        let shell = bar.submenu("terminal.shell")
        shell.command("menu.window.new", #selector(newWorkspaceWindow), "n", target: self)
        shell.command("terminal.tab.new.terminal", #selector(newTerminalTab), "t", target: self)
        shell.command("terminal.tab.close", #selector(closeTabOrWindow), "w", target: self)
        shell.command("menu.window.close", #selector(NSWindow.performClose(_:)), "w", modifiers: [.shift, .command])
        shell.addItem(.separator())
        shell.command("terminal.tab.show.next", #selector(nextTab), "\t", modifiers: [.control], target: self)
        shell.command("terminal.tab.show.previous", #selector(previousTab), "\t", modifiers: [.control, .shift], target: self)

        let edit = bar.submenu("action.edit")
        edit.command("action.undo", Selector(("undo:")), "z")
        edit.command("menu.edit.redo", Selector(("redo:")), "z", modifiers: [.command, .shift])
        edit.addItem(.separator())
        edit.command("action.cut", #selector(NSText.cut(_:)), "x")
        edit.command("action.copy", #selector(copyFromSelection(_:)), "c", target: self)
        edit.command("action.paste", #selector(pasteIntoSelection(_:)), "v", target: self)
        edit.command("menu.edit.select.all", #selector(selectAllText(_:)), "a", target: self)
        edit.addItem(.separator())
        edit.command("search.find", #selector(showFind), "f", target: self)
        edit.command("search.next", #selector(findNext), "g", target: self)
        edit.command("search.previous", #selector(findPrevious), "g", modifiers: [.command, .shift], target: self)
        edit.addItem(.separator())
        edit.command("terminal.clear", #selector(clearTerminalDisplay), "k", target: self)

        let view = bar.submenu("menu.view")
        view.command("terminal.text.larger", #selector(enlargeText), "+", target: self)
        view.command("terminal.text.smaller", #selector(reduceText), "-", target: self)
        view.command("terminal.text.actual.size", #selector(resetTextSize), "0", target: self)
        view.addItem(.separator())
        view.command("terminal.scroll.top", #selector(scrollToTerminalTop), target: self)
        view.command("terminal.scroll.bottom", #selector(scrollToTerminalBottom), target: self)
        view.addItem(.separator())
        view.command("menu.window.enter.full.screen", #selector(NSWindow.toggleFullScreen(_:)), "f", modifiers: [.command, .control])

        let windows = bar.submenu("menu.window.title")
        windows.command("menu.window.minimize", #selector(NSWindow.performMiniaturize(_:)), "m")
        windows.command("menu.window.zoom", #selector(NSWindow.performZoom(_:)))
        windows.addItem(.separator())
        windows.command("home.open", #selector(openHomePage), target: self)
        windows.command("terminal.open", #selector(openTerminalWindow), target: self)
        windows.command("menu.window.bring.all.to.front", #selector(NSApplication.arrangeInFront(_:)), target: NSApp)

        let help = bar.submenu("menu.help")
        help.command("about.support", #selector(openSupportSite), target: self)
        help.command("about.privacy", #selector(openPrivacyPolicy), target: self)
        help.command("about.licenses", #selector(openOpenSourceLicenses), target: self)
        NSApp.mainMenu = bar
        NSApp.windowsMenu = windows
        NSApp.helpMenu = help
    }

    @objc private func openSupportSite() { NSWorkspace.shared.open(JIKALinks.docs()) }
    @objc private func openPrivacyPolicy() { NSWorkspace.shared.open(JIKALinks.privacy()) }
    @objc private func openOpenSourceLicenses() { MacOpenSourceLicensesWindow.shared.show() }

    private var selectedDisplay: TerminalDisplay? {
        activeTerminalWorkspace?.selectedDisplay
    }

    // Native text controls (including the search field) keep their normal responder-chain editing.
    private var focusedTerminal: TerminalDisplay? {
        guard let display = selectedDisplay, let view = display.desktopWebView,
              let responder = commandWindow?.firstResponder as? NSView,
              responder === view || responder.isDescendant(of: view) else { return nil }
        return display
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        let window = commandWindow
        let browser = (window as? UnifiedWorkspaceWindow)?.selectedBrowser
        switch item.action {
        case #selector(toggleScreenLockPrevention(_:)):
            item.state = isScreenLockPreventionEnabled ? .on : .off
            return true
        case #selector(toggleKeepAwakeWithLidClosed(_:)):
            item.state = isKeepAwakeWithLidClosedEnabled ? .on : .off
            return isScreenLockPreventionEnabled
        case #selector(newTerminalTab):
            item.title = browser == nil ? L("terminal.tab.new.terminal") : L("browser.tab.new")
            if browser != nil { return true }
            return canOpenNewTerminalTab
        case #selector(closeTabOrWindow):
            if let browser {
                item.title = browser.tabs.count > 1 ? L("browser.tab.close") : L("action.close")
                return true
            }
            item.title = activeTerminalWorkspace?.hasTabs == true ? L("terminal.tab.close") : L("action.close")
            guard let window, window.attachedSheet == nil, window.sheetParent == nil else { return false }
            return window.styleMask.contains(.closable)
        case #selector(nextTab), #selector(previousTab): return (activeTerminalWorkspace?.tabs.count ?? 0) > 1
        case #selector(copyFromSelection(_:)):
            return focusedTerminal?.hasTextSelection ?? hasTarget(for: #selector(NSText.copy(_:)), sender: item)
        case #selector(pasteIntoSelection(_:)):
            if let terminal = focusedTerminal {
                guard terminal.canPaste else { return false }
                if MacTerminalClipboard.imageType(in: terminalPasteboard) != nil {
                    switch activeTerminalWorkspace?.selectedTab {
                    case .local: return terminal.canInsertImagePath && !terminal.uploadingTerminalImage
                    case let .remote(tab): return tab.peer.session.terminalImagePasteTarget(for: terminal) != nil
                    case .tool, nil: return false
                    }
                }
                return terminalPasteboard.availableType(from: [.string]) != nil
            }
            return hasTarget(for: #selector(NSText.paste(_:)), sender: item)
        case #selector(selectAllText(_:)):
            return focusedTerminal != nil || hasTarget(for: #selector(NSText.selectAll(_:)), sender: item)
        case #selector(enlargeText):
            return selectedDisplay != nil && TerminalProfileStore.shared.profile.fontSize < TerminalAppearance.fontSizeRange.upperBound
        case #selector(reduceText):
            return selectedDisplay != nil && TerminalProfileStore.shared.profile.fontSize > TerminalAppearance.fontSizeRange.lowerBound
        case #selector(showFind), #selector(findNext), #selector(findPrevious):
            if let browser { return browser.selectedTab.url != nil }
            return selectedDisplay != nil
        case #selector(resetTextSize), #selector(scrollToTerminalTop), #selector(scrollToTerminalBottom), #selector(clearTerminalDisplay):
            return selectedDisplay != nil
        default: return true
        }
    }

    private func hasTarget(for action: Selector, sender: NSMenuItem) -> Bool {
        NSApp.target(forAction: action, to: nil, from: sender) != nil
    }

    @objc private func closeTabOrWindow() {
        guard let window = commandWindow else { return }
        guard window.attachedSheet == nil, window.sheetParent == nil else { return }
        if let workspaceWindow = window as? UnifiedWorkspaceWindow { workspaceWindow.closePage() }
        else { window.performClose(nil) }
    }

    @objc private func nextTab() { activeTerminalWorkspace?.selectAdjacentTab(forward: true) }
    @objc private func previousTab() { activeTerminalWorkspace?.selectAdjacentTab(forward: false) }

    @objc private func copyFromSelection(_ sender: Any?) {
        guard let web = focusedTerminal?.desktopWebView else {
            NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: sender)
            return
        }
        web.copyTerminalSelection()
    }

    @objc private func pasteIntoSelection(_ sender: Any?) {
        guard let display = focusedTerminal, let tab = activeTerminalWorkspace?.selectedTab else {
            NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: sender)
            return
        }
        guard display.canPaste else { return }
        guard let type = MacTerminalClipboard.imageType(in: terminalPasteboard) else {
            display.desktopWebView?.pasteIntoTerminal(from: terminalPasteboard)
            return
        }

        let revision = display.revision
        switch tab {
        case .tool: return
        case .local:
            guard display.canInsertImagePath, !display.uploadingTerminalImage else { return }
            let encoded = terminalPasteboard.data(forType: type)
            display.imagePasteError = nil
            display.beginImageUpload { [weak self, weak display] in
                do {
                    let file = try await Task.detached(priority: .userInitiated) {
                        try MacTerminalClipboard.saveLocalImage(encoded)
                    }.value
                    guard let display, await display.pasteImageFilePath(file.path, into: revision,
                        isCurrent: { self?.focusedTerminal === display }) else {
                        try? FileManager.default.removeItem(at: file)
                        return
                    }
                } catch {
                    if !Task.isCancelled, let display, self?.focusedTerminal === display, display.revision == revision {
                        display.imagePasteError = error.localizedDescription
                    }
                }
            }
        case let .remote(tab):
            let session = tab.peer.session
            guard let target = session.terminalImagePasteTarget(for: display) else { return }
            let encoded = terminalPasteboard.data(forType: type)
            Task { [weak self, weak display, weak session] in
                let result = await Task.detached(priority: .userInitiated) {
                    Result { try MacTerminalClipboard.png(encoded) }
                }.value
                guard let display, self?.focusedTerminal === display, display.revision == revision else { return }
                session?.pasteTerminalImage(result, into: target)
            }
        }
    }

    @objc private func selectAllText(_ sender: Any?) {
        if let web = focusedTerminal?.desktopWebView { web.evaluateJavaScript("peerTerminal.selectAll()") }
        else { NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: sender) }
    }

    @objc private func clearTerminalDisplay() { selectedDisplay?.desktopWebView?.evaluateJavaScript("peerTerminal.clearDisplay()") }
    @objc private func scrollToTerminalTop() { selectedDisplay?.desktopWebView?.evaluateJavaScript("peerTerminal.scrollToTop()") }
    @objc private func scrollToTerminalBottom() { selectedDisplay?.desktopWebView?.evaluateJavaScript("peerTerminal.scrollToBottom()") }

    private func search(_ action: String) {
        if let browser = (commandWindow as? UnifiedWorkspaceWindow)?.selectedBrowser {
            guard browser.selectedTab.url != nil else { return }
            NotificationCenter.default.post(name: .browserFindAction, object: browser, userInfo: ["action": action])
            return
        }
        guard let workspace = activeTerminalWorkspace, workspace.selectedDisplay != nil else { return }
        NotificationCenter.default.post(name: .terminalSearchAction, object: workspace, userInfo: ["action": action])
    }

    @objc private func showFind() { search("show") }
    @objc private func findNext() { search("next") }
    @objc private func findPrevious() { search("previous") }

    @objc private func enlargeText() { setTextSize(TerminalProfileStore.shared.profile.fontSize + 1) }
    @objc private func reduceText() { setTextSize(TerminalProfileStore.shared.profile.fontSize - 1) }
    @objc private func resetTextSize() { setTextSize(TerminalAppearance.standard.fontSize) }

    private func setTextSize(_ size: Int) {
        let store = TerminalProfileStore.shared
        var profile = store.profile
        profile.fontSize = min(max(TerminalAppearance.fontSizeRange.lowerBound, size), TerminalAppearance.fontSizeRange.upperBound)
        store.save(profile)
    }
}

extension WKWebView {
    func copyTerminalSelection() {
        evaluateJavaScript("peerTerminal.selectedText()") { value, _ in
            if let value = value as? String { _ = CopyButton.copyToClipboard(value) }
        }
    }

    func pasteIntoTerminal(from pasteboard: NSPasteboard = .general) {
        guard let text = pasteboard.string(forType: .string) else { return }
        callAsyncJavaScript("peerTerminal.paste(text)", arguments: ["text": text], in: nil, in: .page) { _ in }
    }
}

enum MacTerminalClipboard {
    @MainActor
    static func imageType(in pasteboard: NSPasteboard) -> NSPasteboard.PasteboardType? {
        pasteboard.availableType(from: [.png, .tiff]) ?? pasteboard.types?.first {
            UTType($0.rawValue)?.conforms(to: .image) == true
        }
    }

    static func png(_ encoded: Data?) throws -> Data {
        guard let encoded else { throw CocoaError(.fileReadCorruptFile) }
        return try TerminalClipboardImage.png(from: encoded)
    }

    static func imageDirectory() throws -> URL {
        let manager = FileManager.default
        let cache = try manager.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let folder = cache.appendingPathComponent(Bundle.main.bundleIdentifier ?? "JIKA", isDirectory: true)
            .appendingPathComponent("TerminalImages", isDirectory: true)
        try manager.createDirectory(at: folder, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
        return folder
    }

    static func saveLocalImage(_ encoded: Data?) throws -> URL {
        let data = try png(encoded)
        let file = try imageDirectory().appendingPathComponent("JIKA-\(UUID().uuidString).png")
        try data.write(to: file, options: .withoutOverwriting)
        return file
    }
}

private extension NSMenu {
    func submenu(_ key: LocalizedStringResource) -> NSMenu {
        let title = L(key)
        let menu = NSMenu(title: title)
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = menu
        addItem(item)
        return menu
    }

    func command(_ title: LocalizedStringResource, _ action: Selector, _ key: String = "",
                 modifiers: NSEvent.ModifierFlags = .command, target: AnyObject? = nil) {
        let item = NSMenuItem(title: L(title), action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers
        item.target = target
        addItem(item)
    }
}
