import AppKit
import Combine
import SwiftUI

@MainActor
final class TerminalWorkspace: ObservableObject {
    enum Tab: Identifiable {
        case local(LocalTerminalSession)
        case remote(id: UUID, session: SessionModel, name: String)

        var id: UUID {
            switch self {
            case let .local(terminal): return terminal.id
            case let .remote(id, _, _): return id
            }
        }

        var tooltip: String {
            switch self {
            case let .local(terminal): return terminal.directory.path
            case let .remote(_, _, name): return name
            }
        }
    }

    let model: SessionModel
    var onRequestCloseTab: ((UUID) -> Void)?
    private var remotePermissions: [UUID: AnyCancellable] = [:]
    @Published private(set) var tabs: [Tab] = []
    @Published private(set) var selectedTabID: UUID?

    init(model: SessionModel) { self.model = model }

    var hasTabs: Bool { !tabs.isEmpty }
    var canAddTab: Bool { tabs.count < TerminalTabInfo.maximumOpenTabs }
    var selectedTab: Tab? { tabs.first { $0.id == selectedTabID } }
    var selectedDisplay: TerminalDisplay? {
        switch selectedTab {
        case let .local(session): session.display
        case let .remote(_, session, _): session.terminalDisplay
        case nil: nil
        }
    }
    var localTerminals: [LocalTerminalSession] {
        tabs.compactMap { tab in
            if case let .local(terminal) = tab { return terminal }
            return nil
        }
    }

    func openLocal() { openLocal(in: FileManager.default.homeDirectoryForCurrentUser) }

    func openLocal(in directory: URL) {
        openLocal(in: directory, environment: nil, forPeer: false)
    }

    func ensureLocalTerminalForPeer(in directory: URL = FileManager.default.homeDirectoryForCurrentUser,
                                    environment: [String: String]? = nil) {
        guard !localTerminals.contains(where: { $0.state == .active }) else { return }
        _ = createLocalTerminalForPeer(in: directory, environment: environment)
    }

    func createLocalTerminalForPeer(in directory: URL = FileManager.default.homeDirectoryForCurrentUser,
                                    environment: [String: String]? = nil) -> UUID? {
        openLocal(in: directory, environment: environment, forPeer: true)
    }

    @discardableResult
    private func openLocal(in directory: URL, environment: [String: String]?, forPeer: Bool) -> UUID? {
        guard canAddTab else { return nil }
        let terminal = LocalTerminalSession(directory: directory)
        let id = terminal.id
        terminal.onShellExit = { [weak self] in self?.closeTab(id) }
        terminal.start(environment: environment)
        guard !forPeer || terminal.state == .active else { return nil }
        tabs.append(.local(terminal))
        if !forPeer || selectedTabID == nil { selectedTabID = terminal.id }
        publishLocalTerminals()
        return terminal.id
    }

    @discardableResult
    func openRemote(_ peer: SessionModel, name: String) -> Bool {
        guard peer.canOpenRemoteTerminal, peer.remoteTerminalAllowed, peer.terminalChannelReady else { return false }
        if let existing = remoteTab(for: peer) {
            selectedTabID = existing.id
        } else {
            guard canAddTab else { return false }
            let id = UUID()
            tabs.append(.remote(id: id, session: peer, name: name))
            selectedTabID = id
            remotePermissions[id] = peer.$remoteTerminalAllowed
                .filter { !$0 }.prefix(1)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.closeTab(id) }
            publishLocalTerminals()
        }
        if peer.terminalState != .opening && peer.terminalState != .active {
            peer.openTerminal(columns: 80, rows: 24)
        }
        return true
    }

    func hasRoomToOpenRemote(_ peer: SessionModel) -> Bool {
        canAddTab || remoteTab(for: peer) != nil
    }

    private func remoteTab(for peer: SessionModel) -> Tab? {
        tabs.first { tab in
            if case let .remote(_, session, _) = tab { return session === peer }
            return false
        }
    }

    private func publishLocalTerminals() {
        model.setLocalTerminals(localTerminals, workspaceHasCapacity: canAddTab)
    }

    func selectTab(_ id: UUID) {
        guard tabs.contains(where: { $0.id == id }) else { return }
        selectedTabID = id
    }

    func selectAdjacentTab(forward: Bool) {
        guard let index = tabs.firstIndex(where: { $0.id == selectedTabID }), tabs.count > 1 else { return }
        let offset = forward ? 1 : tabs.count - 1
        selectedTabID = tabs[(index + offset) % tabs.count].id
    }

    func closeTab(_ id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        let tab = tabs.remove(at: index)
        if selectedTabID == id {
            selectedTabID = tabs.isEmpty ? nil : tabs[min(index, tabs.count - 1)].id
        }
        publishLocalTerminals()
        end(tab)
    }

    func closeAll() {
        let closing = tabs
        tabs.removeAll()
        selectedTabID = nil
        publishLocalTerminals()
        closing.forEach { end($0) }
    }

    private func end(_ tab: Tab) {
        switch tab {
        case let .local(terminal):
            terminal.onShellExit = nil
            terminal.close()
        case let .remote(id, session, _):
            remotePermissions.removeValue(forKey: id)
            session.closeTerminal()
        }
    }
}

enum MacWorkspacePage {
    case home, terminal, settings
}

@MainActor
struct MacWorkspaceBar<Incoming: View>: View {
    @Environment(\.displayScale) private var displayScale
    @ObservedObject var workspace: TerminalWorkspace
    let page: MacWorkspacePage
    let openHome: () -> Void
    let openSettings: () -> Void
    let openTab: (UUID) -> Void
    let newTab: () -> Void
    @ViewBuilder let incoming: () -> Incoming
    private let buttonWidth: CGFloat = 30

    var body: some View {
        HStack(spacing: 4) {
            barButton(L("home.title"), icon: "house", selected: page == .home,
                      id: "mac.workspace.home", tint: JIKAStyle.brandGreen, action: openHome)
            barButton(L("settings.title"), icon: "gearshape", selected: page == .settings,
                      id: "mac.workspace.settings", action: openSettings)
            Rectangle().fill(Color.white.opacity(0.14))
                .frame(width: 1 / displayScale, height: 16).padding(.horizontal, 5)
                .accessibilityHidden(true)
            tabStrip
            incoming()
        }
        .padding(.leading, 78)
        .padding(.trailing, 10)
        .frame(height: 32)
        .background { WorkspaceTitleBarDragRegion().background(JIKAStyle.sessionToolbar) }
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color.white.opacity(0.10)).frame(height: 1 / displayScale).allowsHitTesting(false)
        }
        .environment(\.colorScheme, .dark)
    }

    private var tabStrip: some View {
        GeometryReader { area in
            let spacing: CGFloat = 4
            HStack(spacing: spacing) {
                if workspace.hasTabs {
                    let availableWidth = max(0, area.size.width - buttonWidth - spacing)
                    let count = CGFloat(workspace.tabs.count)
                    let tabWidth = min(184, max(108, availableWidth / count))
                    ScrollViewReader { proxy in
                        ScrollView(.horizontal) {
                            HStack(spacing: 0) { tabs(width: tabWidth) }.frame(height: area.size.height)
                        }
                        .frame(width: min(availableWidth, tabWidth * count))
                        .scrollIndicators(.hidden)
                        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                        .onChange(of: workspace.selectedTabID, initial: true) { _, id in
                            if let id { proxy.scrollTo(id) }
                        }
                        .onChange(of: availableWidth) { _, _ in
                            if let id = workspace.selectedTabID { proxy.scrollTo(id) }
                        }
                    }
                }
                barButton(L("terminal.tab.open.new"), icon: "plus", selected: false, id: "terminal.workspace.new",
                          help: workspace.canAddTab ? L("terminal.tab.open.on.mac") : L(.terminalTabLimit(TerminalTabInfo.maximumOpenTabs)),
                          action: newTab)
                    .fixedSize()
                    .disabled(!workspace.canAddTab)
            }
            .frame(height: area.size.height)
        }
    }

    private func tabs(width: CGFloat) -> some View {
        ForEach(Array(workspace.tabs.enumerated()), id: \.element.id) { index, tab in
            MacWorkspaceShellTab(tab: tab, position: index + 1,
                                 selected: page == .terminal && workspace.selectedTabID == tab.id,
                                 activate: { openTab(tab.id) }, close: { workspace.onRequestCloseTab?(tab.id) })
                .frame(width: width)
                .overlay(alignment: .trailing) {
                    if index < workspace.tabs.count - 1 {
                        Rectangle().fill(Color.white.opacity(0.16))
                            .frame(width: 1 / displayScale, height: 16)
                            .allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
                .id(tab.id)
        }
    }

    private func barButton(_ name: String, icon: String, selected: Bool, id: String,
                           tint: Color? = nil, help: String? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: selected ? .medium : .regular))
                .frame(width: buttonWidth, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(WorkspaceIconStyle(selected: selected, tint: tint))
        .accessibilityLabel(Text(name))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(id)
        .help(help ?? name)
    }
}

/// Let the free space between tabs and controls behave like the native title bar.
private struct WorkspaceTitleBarDragRegion: NSViewRepresentable {
    final class DragView: NSView {
        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 {
                window?.performZoom(nil)
            } else {
                window?.performDrag(with: event)
            }
        }
    }

    func makeNSView(context: Context) -> DragView { DragView() }
    func updateNSView(_ view: DragView, context: Context) {}
}

private struct WorkspaceIconStyle: ButtonStyle {
    let selected: Bool
    let tint: Color?
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(tint ?? (selected ? JIKAStyle.ink : JIKAStyle.muted))
            .background(Color.white.opacity(configuration.isPressed ? 0.17 : selected ? 0.11 : 0),
                        in: RoundedRectangle(cornerRadius: 6))
            .opacity(enabled ? 1 : 0.4)
    }
}

@MainActor
private struct MacWorkspaceShellTab: View {
    let tab: TerminalWorkspace.Tab
    let position: Int
    let selected: Bool
    let activate: () -> Void
    let close: () -> Void
    @State private var hovered = false

    private var trailingTitleInset: CGFloat {
        if selected, case .remote = tab { return 48 }
        return 26
    }

    var body: some View {
        Button(action: activate) {
            HStack(spacing: 7) {
                if case .remote = tab {
                    Circle().fill(JIKAStyle.accent).frame(width: 6, height: 6).accessibilityHidden(true)
                }
                title.lineLimit(1).truncationMode(.tail)
            }
            .padding(.leading, 8)
            .padding(.trailing, trailingTitleInset)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityAction(named: Text("terminal.tab.close"), close)
        .accessibilityIdentifier("terminal.workspace.tab.\(position)")
        .help(position <= 9 ? L(.terminalTabPositionShortcut(tab.tooltip, position, position)) : tab.tooltip)
        .overlay(alignment: .trailing) {
            HStack(spacing: 2) {
                if selected, case let .remote(_, session, name) = tab {
                    WorkspaceRemoteTabs(model: session, name: name)
                }
                if hovered {
                    Button(action: close) {
                        Image(systemName: "xmark").font(.system(size: 9, weight: .semibold))
                            .frame(width: 20, height: 24).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(JIKAStyle.muted)
                    .accessibilityLabel(closeLabel)
                    .accessibilityIdentifier("terminal.workspace.tab.\(position).close")
                    .help("terminal.tab.close")
                } else {
                    Color.clear.frame(width: 20, height: 24).allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .padding(.trailing, 4)
        }
        .font(.system(size: 12, weight: selected ? .medium : .regular))
        .foregroundStyle(selected ? JIKAStyle.ink : JIKAStyle.muted)
        .background(Color.white.opacity(selected ? 0.095 : hovered ? 0.05 : 0))
        .onHover { hovered = $0 }
    }

    private var closeLabel: Text {
        switch tab {
        case let .local(terminal): Text(.terminalTabCloseNumber(terminal.number))
        case let .remote(_, _, name): Text(.terminalTabCloseNamed(name))
        }
    }

    @ViewBuilder private var title: some View {
        switch tab {
        case let .local(terminal):
            LocalProcessTitle(terminal: terminal)
        case let .remote(_, session, name):
            RemoteProcessTitle(model: session, name: name)
        }
    }
}


@MainActor
struct TerminalWorkspaceView: View {
    @ObservedObject var workspace: TerminalWorkspace
    let isVisible: Bool
    @ObservedObject private var profiles: TerminalProfileStore

    init(workspace: TerminalWorkspace, isVisible: Bool = true, profiles: TerminalProfileStore? = nil) {
        self.workspace = workspace
        self.isVisible = isVisible
        self.profiles = profiles ?? .shared
    }

    var body: some View {
        ZStack {
            ForEach(workspace.tabs) { tab in
                let selected = isVisible && workspace.selectedTabID == tab.id
                pane(tab, isSelected: selected)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .opacity(selected ? 1 : 0)
                    .allowsHitTesting(selected)
                    .accessibilityHidden(!selected)
                    .zIndex(selected ? 1 : 0)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(terminalHex: profiles.profile.background).opacity(Double(profiles.profile.backgroundOpacity) / 100))
        .overlay(alignment: .topTrailing) {
            if isVisible { MacTerminalFindBar(workspace: workspace) }
        }
    }

    @ViewBuilder
    private func pane(_ tab: TerminalWorkspace.Tab, isSelected: Bool) -> some View {
        switch tab {
        case let .local(terminal):
            ShellTerminalPane(terminal: terminal, isSelected: isSelected)
        case let .remote(_, session, _):
            RemoteTerminalPane(model: session, isSelected: isSelected, showsTabBar: false)
        }
    }
}

private struct WorkspaceRemoteTabs: View {
    @ObservedObject var model: SessionModel
    let name: String

    var body: some View {
        if model.remoteTerminalTabsAvailable {
            Menu {
                ForEach(model.remoteTerminalTabs) { tab in
                    Button {
                        model.selectRemoteTerminalTab(tab.id)
                    } label: {
                        if tab.id == model.selectedRemoteTerminalTabID {
                            Label("\(tab.number)  \(tab.title)", systemImage: "checkmark")
                        } else { Text(verbatim: "\(tab.number)  \(tab.title)") }
                    }
                }
                if model.remoteTerminalInputAllowed {
                    Divider()
                    Button("terminal.tab.add.remote", action: model.createRemoteTerminalTab)
                        .disabled(!model.canCreateRemoteTerminalTab)
                }
            } label: { Image(systemName: "chevron.down").frame(width: 18, height: 24) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel(L(.terminalTabChooseOn(name)))
        }
    }
}

private struct RemoteProcessTitle: View {
    @ObservedObject var model: SessionModel
    let name: String

    var body: some View {
        let selected = model.remoteTerminalTabs.first { $0.id == model.selectedRemoteTerminalTabID }
        Text(verbatim: selected.map { "\(name) · \($0.number)  \($0.title)" } ?? name)
    }
}

private struct LocalProcessTitle: View {
    @ObservedObject var terminal: LocalTerminalSession

    var body: some View { Text(verbatim: "\(terminal.number)  \(terminal.title)") }
}
