import Combine
import SwiftUI

@MainActor
final class MacPeerToolTab: ObservableObject, Identifiable {
    enum Kind: CaseIterable {
        case screen, browser, files

        var icon: String {
            switch self {
            case .browser: "globe"
            case .files: "folder"
            case .screen: "display"
            }
        }

        var openTitle: String {
            switch self {
            case .browser: L("browser.open.action")
            case .files: L("files.sharing.open")
            case .screen: L("screen.sharing.open")
            }
        }

        var title: String {
            switch self {
            case .browser: L("browser.title")
            case .files: L("files.sharing.title")
            case .screen: L("screen.sharing.title")
            }
        }
    }

    let id = UUID()
    let kind: Kind
    let peer: TerminalWorkspace.RemotePeer
    var guest: GuestConnectionModel? { peer.guest }
    let browserTabs: RemoteBrowserTabs?
    @Published var fileOpening: SharedFolderLocation?
    var grantObservation: AnyCancellable?
    private(set) var closed = false

    func close() {
        closed = true
        browserTabs?.stop()
        if kind == .screen, let guest {
            // The guest connection outlives the tab. Its clipboard sync ends with the screen.
            guest.setClipboardEnabled(false)
        } else if kind == .screen, let screen = peer.session.registeredScreen {
            peer.session.closeRegisteredScreen(screen)
        }
    }

    init(kind: Kind, peer: TerminalWorkspace.RemotePeer) {
        self.kind = kind
        self.peer = peer
        browserTabs = kind == .browser ? RemoteBrowserTabs(session: peer.session.browser) : nil
    }

    var label: String { "\(kind.title), \(peer.name)" }
}

@MainActor
struct MacPeerToolPane: View {
    @ObservedObject var tab: MacPeerToolTab
    let isSelected: Bool
    let close: () -> Void

    @ViewBuilder var body: some View {
        switch tab.kind {
        case .browser:
            if let tabs = tab.browserTabs {
                RemoteBrowserView(session: tab.peer.session.browser, tabs: tabs, workspaceSelected: isSelected, onBack: close)
            }
        case .files:
            RemoteFileBrowser(model: tab.peer.session, opening: tab.fileOpening, inWorkspace: true,
                              isSelected: isSelected, keepOnDisappear: { [weak tab] in tab?.closed == false })
        case .screen:
            if let guest = tab.guest {
                if isSelected { ScreenStreamView(model: guest) }
            } else {
                RegisteredPeerScreenContent(model: tab.peer.session, keepOnDisappear: { [weak tab] in tab?.closed == false },
                                            isVisible: isSelected)
            }
        }
    }
}

/// Each window owns a mount point. The tool's SwiftUI state belongs to the tab across moves.
struct MacPeerToolMount: NSViewRepresentable {
    let workspace: TerminalWorkspace
    let tab: MacPeerToolTab
    let selected: Bool

    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ container: NSView, context: Context) {
        workspace.mountTool(tab, in: container, selected: selected)
    }
}
