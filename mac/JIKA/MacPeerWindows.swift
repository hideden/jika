import AppKit
import Combine
import SwiftUI

@MainActor
final class MacBrowserWindow: NSWindow {
    let browserTabs: RemoteBrowserTabs

    init(session: BrowserTunnelSession) {
        browserTabs = RemoteBrowserTabs(session: session)
        super.init(contentRect: .zero, styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                   backing: .buffered, defer: false)
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        titlebarSeparatorStyle = .none
        collectionBehavior.insert(.fullScreenPrimary)
    }
}

/// Each viewer window belongs to a single tool and connection until the peer withdraws its grant.
@MainActor
final class MacPeerWindows: NSObject, NSWindowDelegate {
    private enum ViewerID: Hashable {
        case screen(ObjectIdentifier), browser(ObjectIdentifier)
    }
    private struct Viewer {
        let window: NSWindow
        let observation: AnyCancellable
    }

    private var viewers: [ViewerID: Viewer] = [:]

    @discardableResult
    func showScreen(model: SessionModel, guest: GuestConnectionModel?, name: String) -> NSWindow? {
        let available: AnyPublisher<Bool, Never>
        if let guest {
            guard guest.phase == .connected, !guest.isHost, guest.remoteScreenAvailable else { return nil }
            available = guest.$phase.combineLatest(guest.$remoteScreenAvailable)
                .map { $0 == .connected && $1 }.eraseToAnyPublisher()
        } else {
            guard model.remoteScreenAvailable else { return nil }
            available = model.objectWillChange.receive(on: DispatchQueue.main)
                .map { [weak model] in model?.remoteScreenAvailable == true }.eraseToAnyPublisher()
        }

        let id = ViewerID.screen(ObjectIdentifier(model))
        if let existing = presentExisting(id) { return existing }
        let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = L(.screenSharingWindowTitle(name))
        window.appearance = NSAppearance(named: .darkAqua)
        let viewer = Group {
            if let guest {
                ScreenStreamView(model: guest)
            } else {
                RegisteredPeerScreenContent(model: model)
            }
        }
        return open(window, id: id, available: available, content: viewer)
    }

    @discardableResult
    func showBrowser(session: BrowserTunnelSession, name: String) -> NSWindow? {
        guard session.allowed else { return nil }
        let id = ViewerID.browser(ObjectIdentifier(session))
        if let existing = presentExisting(id) { return existing }
        let origin = NSApp.keyWindow
        let window = MacBrowserWindow(session: session)
        window.title = name
        window.appearance = origin?.appearance
        let viewer = RemoteBrowserView(session: session, peerName: name, tabs: window.browserTabs) { [weak window, weak origin] in
            guard let window, window.isVisible else { return }
            let returnToOrigin = window.isKeyWindow || window.attachedSheet?.isKeyWindow == true
            window.close()
            if returnToOrigin, let origin, origin.isVisible { origin.makeKeyAndOrderFront(nil) }
        }
        return open(window, id: id, available: session.$allowed.eraseToAnyPublisher(), content: viewer)
    }

    private func presentExisting(_ id: ViewerID) -> NSWindow? {
        guard let existing = viewers[id] else { return nil }
        present(existing.window)
        return existing.window
    }

    private func open<Content: View>(_ window: NSWindow, id: ViewerID, available: AnyPublisher<Bool, Never>,
                                     content: Content) -> NSWindow {
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.delegate = self
        let controller = NSHostingController(rootView: content)
        controller.sizingOptions = []
        window.contentViewController = controller
        window.contentMinSize = NSSize(width: 420, height: 280)
        let screen = NSApp.keyWindow?.screen ?? NSScreen.main
        let visible = screen?.visibleFrame.size ?? NSSize(width: 900, height: 580)
        window.setContentSize(NSSize(width: min(900, visible.width * 0.90), height: min(580, visible.height * 0.90)))
        window.center()

        let observation = available.removeDuplicates().filter { !$0 }.first()
            .receive(on: DispatchQueue.main)
            .sink { [weak window] _ in window?.close() }
        viewers[id] = Viewer(window: window, observation: observation)
        present(window)
        return window
    }

    private func present(_ window: NSWindow) {
        if let app = NSApp.delegate as? JIKAAppDelegate {
            app.presentPeerWindow(window)
        } else {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        }
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              let id = viewers.first(where: { $0.value.window === window })?.key else { return }
        viewers.removeValue(forKey: id)
        (window as? MacBrowserWindow)?.browserTabs.stop()
        window.contentViewController = nil
        (NSApp.delegate as? JIKAAppDelegate)?.peerWindowDidClose(window)
    }
}
