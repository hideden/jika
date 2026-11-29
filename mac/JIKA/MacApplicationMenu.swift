import AppKit
import WebKit

extension Notification.Name {
    static let terminalSearchAction = Notification.Name("JIKA.terminalSearchAction")
}

@MainActor
extension JIKAAppDelegate: NSMenuItemValidation {
    func installMainMenu() {
        let bar = NSMenu()
        let application = bar.submenu("\(JIKABrand.name)")
        application.command("\(JIKABrand.name)について", #selector(NSApplication.orderFrontStandardAboutPanel(_:)), target: NSApp)
        application.addItem(.separator())
        application.command("設定…", #selector(openPreferences), ",", target: self)
        application.addItem(.separator())
        NSApp.servicesMenu = application.submenu("サービス")
        application.addItem(.separator())
        application.command("\(JIKABrand.name)を隠す", #selector(NSApplication.hide(_:)), "h", target: NSApp)
        application.command("ほかを隠す", #selector(NSApplication.hideOtherApplications(_:)), "h",
                            modifiers: [.option, .command], target: NSApp)
        application.command("すべてを表示", #selector(NSApplication.unhideAllApplications(_:)), target: NSApp)
        application.addItem(.separator())
        application.command("\(JIKABrand.name)を終了", #selector(NSApplication.terminate(_:)), "q", target: NSApp)

        let shell = bar.submenu("シェル")
        shell.command("新しいターミナルタブ", #selector(newTerminalTab), "t", target: self)
        shell.command("タブを閉じる", #selector(closeTabOrWindow), "w", target: self)
        shell.command("ウインドウを閉じる", #selector(NSWindow.performClose(_:)), "w", modifiers: [.shift, .command])
        shell.addItem(.separator())
        shell.command("次のタブを表示", #selector(nextTab), "\t", modifiers: [.control], target: self)
        shell.command("前のタブを表示", #selector(previousTab), "\t", modifiers: [.control, .shift], target: self)

        let edit = bar.submenu("編集")
        edit.command("取り消す", Selector(("undo:")), "z")
        edit.command("やり直す", Selector(("redo:")), "z", modifiers: [.command, .shift])
        edit.addItem(.separator())
        edit.command("カット", #selector(NSText.cut(_:)), "x")
        edit.command("コピー", #selector(copyFromSelection(_:)), "c", target: self)
        edit.command("ペースト", #selector(pasteIntoSelection(_:)), "v", target: self)
        edit.command("すべてを選択", #selector(selectAllText(_:)), "a", target: self)
        edit.addItem(.separator())
        edit.command("検索…", #selector(showTerminalSearch), "f", target: self)
        edit.command("次を検索", #selector(findNext), "g", target: self)
        edit.command("前を検索", #selector(findPrevious), "g", modifiers: [.command, .shift], target: self)
        edit.addItem(.separator())
        edit.command("ターミナルの表示を消去", #selector(clearTerminalDisplay), "k", target: self)

        let view = bar.submenu("表示")
        view.command("文字を大きくする", #selector(enlargeText), "+", target: self)
        view.command("文字を小さくする", #selector(reduceText), "-", target: self)
        view.command("文字を標準サイズに戻す", #selector(resetTextSize), "0", target: self)
        view.addItem(.separator())
        view.command("先頭までスクロール", #selector(scrollToTerminalTop), target: self)
        view.command("末尾までスクロール", #selector(scrollToTerminalBottom), target: self)
        view.addItem(.separator())
        view.command("フルスクリーンにする", #selector(NSWindow.toggleFullScreen(_:)), "f", modifiers: [.command, .control])

        let windows = bar.submenu("ウインドウ")
        windows.command("しまう", #selector(NSWindow.performMiniaturize(_:)), "m")
        windows.command("ズーム", #selector(NSWindow.performZoom(_:)))
        windows.addItem(.separator())
        windows.command("ホームを開く", #selector(openHomePage), target: self)
        windows.command("ターミナルを開く", #selector(openTerminalWindow), target: self)
        windows.command("すべてを手前に移動", #selector(NSApplication.arrangeInFront(_:)), target: NSApp)
        NSApp.mainMenu = bar
        NSApp.windowsMenu = windows
    }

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
        switch item.action {
        case #selector(toggleScreenLockPrevention(_:)):
            item.state = isScreenLockPreventionEnabled ? .on : .off
            return true
        case #selector(newTerminalTab): return canOpenNewTerminalTab
        case #selector(closeTabOrWindow):
            item.title = activeTerminalWorkspace?.hasTabs == true ? L("タブを閉じる") : L("閉じる")
            guard let window = commandWindow, window.attachedSheet == nil, window.sheetParent == nil else { return false }
            return window.styleMask.contains(.closable)
        case #selector(nextTab), #selector(previousTab): return (activeTerminalWorkspace?.tabs.count ?? 0) > 1
        case #selector(copyFromSelection(_:)):
            return focusedTerminal?.hasTextSelection ?? hasTarget(for: #selector(NSText.copy(_:)), sender: item)
        case #selector(pasteIntoSelection(_:)):
            if focusedTerminal != nil { return NSPasteboard.general.availableType(from: [.string]) != nil }
            return hasTarget(for: #selector(NSText.paste(_:)), sender: item)
        case #selector(selectAllText(_:)):
            return focusedTerminal != nil || hasTarget(for: #selector(NSText.selectAll(_:)), sender: item)
        case #selector(enlargeText):
            return selectedDisplay != nil && TerminalProfileStore.shared.profile.fontSize < TerminalAppearance.fontSizeRange.upperBound
        case #selector(reduceText):
            return selectedDisplay != nil && TerminalProfileStore.shared.profile.fontSize > TerminalAppearance.fontSizeRange.lowerBound
        case #selector(showTerminalSearch), #selector(findNext), #selector(findPrevious), #selector(resetTextSize),
             #selector(scrollToTerminalTop), #selector(scrollToTerminalBottom), #selector(clearTerminalDisplay):
            return selectedDisplay != nil
        default: return true
        }
    }

    private func hasTarget(for action: Selector, sender: NSMenuItem) -> Bool {
        NSApp.target(forAction: action, to: nil, from: sender) != nil
    }

    @objc private func closeTabOrWindow() {
        guard let window = commandWindow, window.attachedSheet == nil, window.sheetParent == nil else { return }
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
        guard let web = focusedTerminal?.desktopWebView else {
            NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: sender)
            return
        }
        web.pasteIntoTerminal()
    }

    @objc private func selectAllText(_ sender: Any?) {
        if let web = focusedTerminal?.desktopWebView { web.evaluateJavaScript("peerTerminal.selectAll()") }
        else { NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: sender) }
    }

    @objc private func clearTerminalDisplay() { selectedDisplay?.desktopWebView?.evaluateJavaScript("peerTerminal.clearDisplay()") }
    @objc private func scrollToTerminalTop() { selectedDisplay?.desktopWebView?.evaluateJavaScript("peerTerminal.scrollToTop()") }
    @objc private func scrollToTerminalBottom() { selectedDisplay?.desktopWebView?.evaluateJavaScript("peerTerminal.scrollToBottom()") }

    private func search(_ action: String) {
        guard let workspace = activeTerminalWorkspace, workspace.selectedDisplay != nil else { return }
        NotificationCenter.default.post(name: .terminalSearchAction, object: workspace, userInfo: ["action": action])
    }

    @objc private func showTerminalSearch() { search("show") }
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
            guard let value = value as? String, !value.isEmpty else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(value, forType: .string)
        }
    }

    func pasteIntoTerminal() {
        guard let text = NSPasteboard.general.string(forType: .string) else { return }
        callAsyncJavaScript("peerTerminal.paste(text)", arguments: ["text": text], in: nil, in: .page) { _ in }
    }
}

private extension NSMenu {
    func submenu(_ key: String.LocalizationValue) -> NSMenu {
        let title = L(key)
        let menu = NSMenu(title: title)
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = menu
        addItem(item)
        return menu
    }

    func command(_ title: String.LocalizationValue, _ action: Selector, _ key: String = "",
                 modifiers: NSEvent.ModifierFlags = .command, target: AnyObject? = nil) {
        let item = NSMenuItem(title: L(title), action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers
        item.target = target
        addItem(item)
    }
}
