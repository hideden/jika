import AppKit
import Combine
import SwiftUI

/// A viewer belongs to its peer connection for as long as that peer grants screen sharing.
@MainActor
final class MacPeerScreenWindows: NSObject, NSWindowDelegate {
    private struct Viewer {
        let window: NSWindow
        let observation: AnyCancellable
    }

    private var viewers: [ObjectIdentifier: Viewer] = [:]

    @discardableResult
    func show(model: SessionModel, guest: GuestConnectionModel?, name: String) -> NSWindow? {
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

        let id = ObjectIdentifier(model)
        if let existing = viewers[id] {
            present(existing.window)
            return existing.window
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 580),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = L("\(name) — 画面共有")
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.delegate = self
        window.appearance = NSAppearance(named: .darkAqua)
        let viewer = Group {
            if let guest {
                ScreenStreamView(model: guest)
            } else {
                RegisteredPeerScreenContent(model: model)
            }
        }
        let controller = NSHostingController(rootView: viewer)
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
            app.presentScreenWindow(window)
        } else {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        }
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              let id = viewers.first(where: { $0.value.window === window })?.key else { return }
        viewers.removeValue(forKey: id)
        window.contentViewController = nil
        (NSApp.delegate as? JIKAAppDelegate)?.screenWindowDidClose(window)
    }
}
