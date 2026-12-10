import SwiftUI

@MainActor
struct PhoneTerminalTabStrip<SplitControl: View>: View {
    @ObservedObject var model: SessionModel
    let selectedTab: UUID?
    let leftPaneTab: UUID?
    let rightPaneTab: UUID?
    var viewOnly = false
    let select: (UUID) -> Void
    let add: () -> Void
    let splitControl: SplitControl?
    @Environment(\.displayScale) private var displayScale
    @Environment(\.viewerCameraEdge) private var cameraEdge

    @ScaledMetric(relativeTo: .subheadline) private var rowHeight: CGFloat = 36
    // A tab is as wide as its title, within these limits, so more of them fit on a phone.
    @ScaledMetric(relativeTo: .subheadline) private var minTabWidth: CGFloat = 88
    @ScaledMetric(relativeTo: .subheadline) private var tabWidth: CGFloat = 152
    private let actionWidth: CGFloat = 44
    @State private var viewOnlyWidth: CGFloat = 0

    var body: some View {
        let tabs = model.remoteTerminalTabs
        let showAdd = model.canCreateRemoteTerminalTab ||
            (model.creatingRemoteTerminalTab && model.remoteTerminalInputAllowed)
        if !tabs.isEmpty || showAdd || splitControl != nil {
            GeometryReader { area in
                let controlsWidth = (showAdd ? actionWidth : 0) + (splitControl == nil ? 0 : actionWidth) +
                    (viewOnly ? viewOnlyWidth : 0)
                let availableWidth = max(0, area.size.width - controlsWidth)
                HStack(spacing: 0) {
                    if !tabs.isEmpty {
                        ScrollViewReader { proxy in
                            ScrollView(.horizontal) {
                                HStack(spacing: 0) {
                                    ForEach(tabs) { tab in
                                        tabItem(tab)
                                            .frame(minWidth: minTabWidth, maxWidth: tabWidth)
                                            .id(tab.id)
                                    }
                                }
                            }
                            .scrollIndicators(.hidden)
                            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                            .frame(width: availableWidth)
                            .onChange(of: selectedTab, initial: true) { _, id in
                                if let id { proxy.scrollTo(id) }
                            }
                            .onChange(of: availableWidth) { _, _ in
                                if let id = selectedTab { proxy.scrollTo(id) }
                            }
                            .onChange(of: tabs.map(\.id)) { _, _ in
                                if let id = selectedTab { proxy.scrollTo(id) }
                            }
                        }
                    } else {
                        Spacer(minLength: 0)
                    }
                    if viewOnly {
                        TerminalViewOnlyChip()
                            .padding(.horizontal, 8)
                            .frame(height: rowHeight)
                            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { viewOnlyWidth = $0 }
                    }
                    if showAdd { addButton }
                    splitControl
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
        let selected = selectedTab == tab.id
        return HStack(spacing: 0) {
            Button { select(tab.id) } label: {
                HStack(spacing: 6) {
                    if tab.id == leftPaneTab || tab.id == rightPaneTab {
                        Image(systemName: tab.id == leftPaneTab ? "rectangle.lefthalf.inset.filled" : "rectangle.righthalf.inset.filled")
                            .font(.caption)
                            .accessibilityHidden(true)
                    }
                    Text(verbatim: String(tab.number))
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(selected ? JIKAStyle.brandGreen : JIKAStyle.muted)
                        .fixedSize()
                    Text(verbatim: tab.title)
                        .font(.subheadline.weight(selected ? .semibold : .regular))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .padding(.horizontal, 12)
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
        .overlay(alignment: .bottom) {
            if selected {
                Rectangle().fill(JIKAStyle.brandGreen).frame(height: 2).allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .overlay(alignment: .trailing) {
            Rectangle().fill(JIKAStyle.separator).frame(width: 1 / displayScale).allowsHitTesting(false)
        }
    }

    private var addButton: some View {
        Button(action: add) {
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
