import AppKit
import Combine
import SwiftUI

enum MacWorkspaceTabLayout: String {
    case top, sidebar

    static let key = "mac.workspace.tabLayout"
    static let widthKey = "mac.workspace.sidebarWidth"
    static let defaultWidth = 244.0

    static func width(_ preferred: Double, available: CGFloat) -> CGFloat {
        let maximum = min(360, available * 0.42, available - 360)
        return max(180, min(maximum, preferred.isFinite ? preferred : defaultWidth)).rounded()
    }
}

/// Settings and the contextual menus share the same selection and labels.
struct MacTabLayoutSelector: View {
    @AppStorage(MacWorkspaceTabLayout.key) private var layout = MacWorkspaceTabLayout.top

    var body: some View {
        Picker("workspace.tabs.layout", selection: $layout) {
            Text("workspace.tabs.top").tag(MacWorkspaceTabLayout.top)
            Text("workspace.tabs.sidebar").tag(MacWorkspaceTabLayout.sidebar)
        }
    }
}

extension View {
    func workspaceTabLayoutMenu(for tab: TerminalWorkspace.Tab? = nil) -> some View {
        contentShape(Rectangle())
            .contextMenu {
                MacTabLayoutSelector().pickerStyle(.inline)
                if case .local(let shell) = tab {
                    CommandApprovalMenuItem(shell: shell)
                }
            }
    }
}

/// Revoking CLI trust belongs to one live PTY. It never revokes an MCP connection.
private struct CommandApprovalMenuItem: View {
    @ObservedObject var shell: LocalTerminalSession

    var body: some View {
        if shell.automaticallyApprovesCommands {
            Divider()
            Button("terminal.tab.revoke.commands") { shell.revokeCommandApproval() }
                .accessibilityIdentifier("terminal.tab.revoke.commands")
        }
    }
}

/// The position matches the window's ⌘1…9 shortcuts in both layouts.
struct MacSidebarTab {
    let position: Int
    let icon: String
    let title: String
    let detail: String
    let program: String?
    let status: TerminalProgramStatus?
    let statusStartedAt: TimeInterval?
    let completionViewed: Bool
    private let location: String

    @MainActor init(tab: TerminalWorkspace.Tab, position: Int, path: String? = nil, remoteTitle: String? = nil) {
        self.position = position
        switch tab {
        case .local(let terminal):
            icon = "terminal"
            let directory = path ?? terminal.directory.path
            location = directory
            detail = LocalTerminalSession.displayDirectory(directory)
            title = terminal.sidebarTitle ?? (directory as NSString).lastPathComponent
            program = terminal.tabTitle
            status = terminal.programStatus
            statusStartedAt = terminal.statusStartedAt
            completionViewed = terminal.completionViewed
        case .remote(let remote):
            icon = "cloud"
            location = remote.peer.name
            title = remote.shell.map { remoteTitle ?? $0.title } ?? L("terminal.title")
            detail = remote.peer.name
            program = remote.shell == nil ? nil : L("terminal.title")
            status = remote.shell?.status
            statusStartedAt = remote.shell?.statusStartedAt
            completionViewed = remote.completionViewed
        case .tool(let tool):
            icon = tool.kind.icon
            title = tool.kind.title
            detail = tool.peer.name
            location = tool.peer.name
            program = nil
            status = nil
            statusStartedAt = nil
            completionViewed = false
        }
    }

    var label: String {
        [title, location, program, status?.accessibleLabel(viewed: completionViewed), position <= 9 ? "⌘\(position)" : nil]
            .compactMap { $0 }.joined(separator: ", ")
    }
}

/// Subscribe only while a sidebar is mounted. Idle shells need no timer.
/// A burst of PTY output triggers at most two directory lookups a second.
@MainActor
private final class SidebarShellObserver: ObservableObject {
    @Published private(set) var paths: [UUID: String] = [:]
    private var subscriptions = Set<AnyCancellable>()

    func observe(_ terminals: [LocalTerminalSession]) {
        subscriptions.removeAll()
        let ids = Set(terminals.map(\.id))
        paths = paths.filter { ids.contains($0.key) }
        for terminal in terminals {
            terminal.objectWillChange.sink { [weak self] in
                self?.objectWillChange.send()
            }.store(in: &subscriptions)
            let id = terminal.id
            terminal.directoryChanges.sink { [weak self] path in
                if self?.paths[id] != path { self?.paths[id] = path }
            }.store(in: &subscriptions)
        }
    }
}

@MainActor
struct MacWorkspaceSidebar: View {
    @Environment(\.displayScale) private var displayScale
    @ObservedObject var workspace: TerminalWorkspace
    let page: MacWorkspacePage
    let availableWidth: CGFloat
    let openHome: () -> Void
    let openSettings: () -> Void
    let openTab: (UUID) -> Void
    let newTab: () -> Void
    @StateObject private var shells = SidebarShellObserver()
    @AppStorage(MacWorkspaceTabLayout.widthKey) private var preferredWidth = MacWorkspaceTabLayout.defaultWidth
    @State private var liveWidth: CGFloat?

    private var rows: [UUID: MacSidebarTab] {
        Dictionary(uniqueKeysWithValues: workspace.tabs.enumerated().map { index, tab in
            let row = MacSidebarTab(tab: tab, position: index + 1, path: shells.paths[tab.id],
                                    remoteTitle: tab.remote.map { workspace.remoteTitle($0) })
            return (tab.id, row)
        })
    }

    var body: some View {
        let width = MacWorkspaceTabLayout.width(liveWidth ?? preferredWidth, available: availableWidth)
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                SidebarNavigationButton(label: "home.title", identifier: "mac.workspace.home",
                                        selected: page == .home, action: openHome) {
                    JIKAMark().frame(width: 15, height: 15)
                }
                SidebarNavigationButton(label: "settings.title", identifier: "mac.workspace.settings",
                                        selected: page == .settings, action: openSettings) {
                    Image(systemName: "gearshape").font(.system(size: 14, weight: .medium))
                }
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 6)
            .overlay(alignment: .bottom) {
                Rectangle().fill(JIKAStyle.separatorStrong).frame(height: 1 / displayScale)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
            MacWorkspaceTabList(workspace: workspace, page: page, openTab: openTab, newTab: newTab, sidebar: rows)
                .padding(.vertical, 2)
        }
        .frame(width: width)
        .background(JIKAStyle.sessionToolbar)
        .overlay(alignment: .trailing) { divider(width: width) }
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("mac.workspace.sidebar")
        .onChange(of: workspace.localTerminals.map(\.id), initial: true) { _, _ in
            shells.observe(workspace.localTerminals)
        }
    }

    private func divider(width: CGFloat) -> some View {
        SidebarResizeHandle(width: width) { proposed, finished in
            liveWidth = finished ? nil : proposed
            if finished {
                preferredWidth = proposed.map { MacWorkspaceTabLayout.width($0, available: availableWidth) }
                    ?? MacWorkspaceTabLayout.defaultWidth
            }
        }
        .frame(width: 6)
        .background(alignment: .trailing) { Rectangle().fill(JIKAStyle.separatorStrong).frame(width: 1) }
        .accessibilityElement()
        .accessibilityLabel("workspace.tabs.resize")
        .accessibilityValue(Text(verbatim: "\(Int(width))"))
        .accessibilityAdjustableAction { direction in
            preferredWidth = MacWorkspaceTabLayout.width(width + (direction == .increment ? 16 : -16),
                                                       available: availableWidth)
        }
    }
}

/// Pinned navigation does not take a tab number or participate in reordering.
private struct SidebarNavigationButton<Icon: View>: View {
    let label: LocalizedStringKey
    let identifier: String
    let selected: Bool
    let action: () -> Void
    @ViewBuilder let icon: () -> Icon
    @State private var hovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        Button(action: action) {
            HStack(spacing: 6) {
                icon().frame(width: 16)
                    .foregroundStyle(selected ? JIKAStyle.brandGreen : hovered ? JIKAStyle.ink : JIKAStyle.muted)
                Text(label).font(.system(size: 12, weight: .medium))
                    .lineLimit(1).minimumScaleFactor(0.9)
                    .foregroundStyle(JIKAStyle.ink)
            }
            .frame(minWidth: 0, maxWidth: .infinity)
            .frame(height: 32)
            .background(selected ? JIKAStyle.accentSoft : Color.white.opacity(hovered ? 0.10 : 0.045), in: shape)
            .overlay { shape.strokeBorder(selected ? JIKAStyle.accentLine : Color.white.opacity(0.08)) }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .accessibilityLabel(Text(label))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(identifier)
        .help(Text(label))
    }
}

/// Track against the window, not the moving divider. The NSView also owns
/// the cursor rect and keeps scroll views on either side out of the drag.
private struct SidebarResizeHandle: NSViewRepresentable {
    let width: CGFloat
    let resize: (CGFloat?, Bool) -> Void

    final class Handle: NSView {
        var width: CGFloat = 0
        var resize: ((CGFloat?, Bool) -> Void)?
        private var origin: CGFloat?
        private var dragged = false

        override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeLeftRight) }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            dragged = false
            if event.clickCount == 2 {
                origin = nil
                resize?(nil, true)
            } else {
                origin = width - event.locationInWindow.x
            }
        }

        override func mouseDragged(with event: NSEvent) {
            dragged = true
            if let origin { resize?(origin + event.locationInWindow.x, false) }
        }

        override func mouseUp(with event: NSEvent) {
            if dragged, let origin { resize?(origin + event.locationInWindow.x, true) }
            origin = nil
        }
    }

    func makeNSView(context: Context) -> Handle { Handle() }
    func updateNSView(_ view: Handle, context: Context) {
        view.width = width
        view.resize = resize
    }
}

extension MacSidebarTab {
    // Keep ten rows and their trailing add control visible at the default window height.
    static func rowHeight(count: Int, available: CGFloat) -> CGFloat {
        min(78, max(50, floor(available / CGFloat(max(1, count)))))
    }
}

@MainActor
struct MacSidebarRow<Reorder: Gesture>: View {
    let row: MacSidebarTab
    let compact: Bool
    let selected: Bool
    let lifted: Bool
    let hovered: Bool
    let activate: () -> Void
    let close: () -> Void
    let reorder: Reorder

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        Button(action: activate) {
            VStack(alignment: .leading, spacing: compact ? 0 : 2) {
                HStack(spacing: 6) {
                    Image(systemName: row.icon)
                        .font(.system(size: 12, weight: .medium))
                        .frame(width: 16)
                        .foregroundStyle(selected ? JIKAStyle.brandGreen : JIKAStyle.muted)
                    Text(verbatim: row.title)
                        .font(.system(size: compact ? 12 : 13, weight: .semibold))
                        .foregroundStyle(JIKAStyle.ink)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text(verbatim: row.position <= 9 ? "⌘\(row.position)" : "\(row.position)")
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(JIKAStyle.muted)
                        .fixedSize()
                        .frame(minWidth: 18, alignment: .trailing)
                        .opacity(hovered ? 0 : 1)
                }
                Text(verbatim: row.detail)
                    .truncationMode(.middle)
                    .font(.system(size: compact ? 11 : 11.5))
                    .padding(.leading, 22)
                if let program = row.program {
                    let font = Font.system(size: compact ? 11 : 11.5, weight: .medium, design: .monospaced)
                    Group {
                        if let status = row.status {
                            TerminalStatusLine(status: status, startedAt: row.statusStartedAt, viewed: row.completionViewed) {
                                $0.withProgram(program, font: font, spread: false)
                            }
                        } else {
                            Text(verbatim: program).font(font)
                        }
                    }
                    .padding(.leading, 22)
                    .padding(.trailing, row.icon == "terminal" ? 24 : 0)
                }
            }
            .lineLimit(1)
            .foregroundStyle(JIKAStyle.muted)
            .padding(.horizontal, 11)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .opacity(lifted ? 0 : 1)
            .background(lifted ? Color.clear : selected ? JIKAStyle.accentSoft : .white.opacity(hovered ? 0.06 : 0), in: shape)
            .overlay {
                if lifted {
                    shape.strokeBorder(.white.opacity(0.20), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                } else if selected {
                    shape.strokeBorder(JIKAStyle.accentLine)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .simultaneousGesture(reorder)
        .accessibilityLabel(Text(verbatim: row.label))
        .accessibilityValue(row.status?.elapsedAccessibilityValue(startedAt: row.statusStartedAt) ?? Text(verbatim: ""))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityAction(named: Text("terminal.tab.close"), close)
        .accessibilityIdentifier("terminal.workspace.tab.\(row.position)")
        .help(Text(verbatim: row.label))
        .overlay(alignment: .topTrailing) {
            if hovered && !lifted {
                Button(action: close) {
                    Image(systemName: "xmark").font(.system(size: 10, weight: .semibold))
                        .frame(width: 24, height: 24)
                        .background(.white.opacity(0.08), in: Circle())
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(JIKAStyle.ink)
                .accessibilityLabel(Text(.terminalTabCloseNamed(row.title)))
                .accessibilityIdentifier("terminal.workspace.tab.\(row.position).close")
                .help("terminal.tab.close")
                .padding(.trailing, 7)
                .padding(.top, compact ? 0 : 7)
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
    }
}
