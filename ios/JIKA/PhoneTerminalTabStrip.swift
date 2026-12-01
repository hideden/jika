import SwiftUI

@MainActor
struct PhoneTerminalTabStrip: View {
    @ObservedObject var model: SessionModel
    @Environment(\.displayScale) private var displayScale
    @Environment(\.terminalCameraEdge) private var cameraEdge

    @ScaledMetric(relativeTo: .subheadline) private var rowHeight: CGFloat = 32
    @ScaledMetric(relativeTo: .subheadline) private var tabWidth: CGFloat = 152
    private let actionWidth: CGFloat = 44

    var body: some View {
        let tabs = model.remoteTerminalTabs
        let showAdd = model.canCreateRemoteTerminalTab ||
            (model.creatingRemoteTerminalTab && model.remoteTerminalInputAllowed)
        if !tabs.isEmpty || showAdd {
            GeometryReader { area in
                let availableWidth = max(0, area.size.width - (showAdd ? actionWidth : 0))
                HStack(spacing: 0) {
                    if !tabs.isEmpty {
                        ScrollViewReader { proxy in
                            ScrollView(.horizontal) {
                                HStack(spacing: 0) {
                                    ForEach(tabs) { tab in
                                        tabItem(tab)
                                            .frame(width: tabWidth)
                                            .id(tab.id)
                                    }
                                }
                            }
                            .scrollIndicators(.hidden)
                            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                            .frame(width: availableWidth)
                            .onChange(of: model.selectedRemoteTerminalTabID, initial: true) { _, id in
                                if let id { proxy.scrollTo(id) }
                            }
                            .onChange(of: availableWidth) { _, _ in
                                if let id = model.selectedRemoteTerminalTabID { proxy.scrollTo(id) }
                            }
                            .onChange(of: tabs.map(\.id)) { _, _ in
                                if let id = model.selectedRemoteTerminalTabID { proxy.scrollTo(id) }
                            }
                        }
                    } else {
                        Spacer(minLength: 0)
                    }
                    if showAdd { addButton }
                }
            }
            .frame(height: rowHeight)
            .overlay(alignment: .bottom) {
                Rectangle().fill(JIKAStyle.separator).frame(height: 1 / displayScale).allowsHitTesting(false)
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("terminal.tabs.strip")
            // The system intercepts the top 20 points of the outer display.
            .padding(.top, cameraEdge.isEmpty ? 0 : 20)
            .background(JIKAStyle.sessionToolbar, ignoresSafeAreaEdges: cameraEdge)
        }
    }

    private func tabItem(_ tab: TerminalTabInfo) -> some View {
        let selected = model.selectedRemoteTerminalTabID == tab.id
        return HStack(spacing: 0) {
            Button { model.selectRemoteTerminalTab(tab.id) } label: {
                HStack(spacing: 6) {
                    Text(verbatim: String(tab.number))
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(JIKAStyle.muted)
                        .fixedSize()
                    Text(verbatim: tab.title)
                        .font(.subheadline.weight(selected ? .semibold : .regular))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .padding(.horizontal, 6)
                .frame(maxWidth: .infinity)
                .frame(height: rowHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(selected ? JIKAStyle.ink : JIKAStyle.muted)
            .accessibilityLabel(L(.terminalTabNumberTitle(tab.number, tab.title)))
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier("terminal.tabs.select." + tab.id.uuidString)
            if selected && model.canCloseRemoteTerminalTab(tab.id) {
                TerminalTabCloseButton(tab: tab, height: rowHeight) {
                    model.closeRemoteTerminalTab(tab.id)
                }
                .foregroundStyle(JIKAStyle.muted)
            }
        }
        .background(Color.white.opacity(selected ? 0.095 : 0), ignoresSafeAreaEdges: [])
        .overlay(alignment: .trailing) {
            Rectangle().fill(JIKAStyle.separator).frame(width: 1 / displayScale).allowsHitTesting(false)
        }
    }

    private var addButton: some View {
        Button { model.createRemoteTerminalTab() } label: {
            Group {
                if model.creatingRemoteTerminalTab {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "plus").font(.subheadline.weight(.medium))
                }
            }
            .frame(width: actionWidth, height: rowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(JIKAStyle.ink)
        .disabled(!model.canCreateRemoteTerminalTab)
        .accessibilityLabel(Text(verbatim: model.creatingRemoteTerminalTab ? L("terminal.tab.creating") : L("terminal.tab.new")))
        .accessibilityIdentifier("terminal.tabs.add")
    }
}

extension EnvironmentValues {
    var terminalCameraEdge: Edge.Set {
        guard #available(iOS 27.1, *), let edge = toolbarVerticalEdge else { return [] }
        return edge == .trailing ? .trailing : .leading
    }
}
