import SwiftUI

@MainActor
struct PhoneTerminalTabStrip<SplitControl: View>: View {
    @ObservedObject var model: SessionModel
    let selectedTab: UUID?
    let leftPaneTab: UUID?
    let rightPaneTab: UUID?
    let select: (UUID) -> Void
    let add: () -> Void
    let splitControl: SplitControl?
    var navigation = PhoneTerminalTabNavigation()
    @Environment(\.displayScale) private var displayScale
    @Environment(\.viewerCameraEdge) private var cameraEdge
    @Environment(\.dynamicTypeSize) private var typeSize

    @ScaledMetric(relativeTo: .subheadline) private var singleLineHeight: CGFloat = 36
    @ScaledMetric(relativeTo: .subheadline) private var twoLineHeight: CGFloat = 44
    @ScaledMetric(relativeTo: .caption2) private var minTabWidth: CGFloat = 90
    @ScaledMetric(relativeTo: .caption2) private var shortcutWidth: CGFloat = 60
    private let actionWidth: CGFloat = 44
    @State private var editing: PhoneTerminalTabItem?
    @State private var name = ""
    @State private var alignedTab: UUID?

    var body: some View {
        let tabs = model.remoteTerminalTabs
        let detailed = tabs.contains { $0.status != nil || navigation.item($0, in: model).program != nil }
        let height = detailed ? max(44, twoLineHeight) : max(36, singleLineHeight)
        let showAdd = tabs.count <= 2 && PhoneTerminalAddTabButton.isShown(model)
        if !tabs.isEmpty || showAdd || splitControl != nil {
            GeometryReader { area in
                let buttons = (showAdd ? actionWidth : 0) + (splitControl == nil ? 0 : actionWidth)
                HStack(spacing: 0) {
                    if !tabs.isEmpty {
                        strip(tabs, width: max(0, area.size.width - buttons - actionWidth),
                              height: height, detailed: detailed)
                    } else {
                        Spacer(minLength: 0)
                    }
                    if showAdd { PhoneTerminalAddTabButton(model: model, height: height, add: add) }
                    splitControl
                }
            }
            .frame(height: height)
            .overlay(alignment: .bottom) {
                Rectangle().fill(JIKAStyle.separator).frame(height: 1 / displayScale).allowsHitTesting(false)
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("terminal.tabs.strip")
            // The system intercepts the top 20 points of the outer display.
            .padding(.top, cameraEdge.isEmpty ? 0 : 20)
            .background(JIKAStyle.sessionToolbar, ignoresSafeAreaEdges: cameraEdge.union(.top))
            .alert("terminal.tabs.rename", isPresented: Binding(
                get: { editing != nil }, set: { if !$0 { editing = nil } }
            ), presenting: editing) { item in
                TextField(item.details?.title ?? item.details?.folderName ?? item.tab.title, text: $name)
                    .onChange(of: name) { _, value in
                        let limit = PhoneTerminalTabNavigation.aliasLength
                        if value.count > limit { name = String(value.prefix(limit)) }
                    }
                Button("action.cancel", role: .cancel) {}
                Button("action.save") {
                    if model.remoteTerminalTabs.contains(where: { $0.id == item.id }) {
                        navigation.rename(item.id, to: name)
                    }
                }
            } message: { _ in
                Text("terminal.tabs.rename.hint")
            }
        }
    }

    private func strip(_ tabs: [TerminalTabInfo], width: CGFloat, height: CGFloat, detailed: Bool) -> some View {
        @Bindable var navigation = navigation
        let reserved = min(shortcutWidth, max(44, width * 0.36))
        let capacity = PhoneTerminalTabWindow.capacity(width: width, minimum: minTabWidth,
                                                      shortcut: reserved, count: tabs.count)
        let window = PhoneTerminalTabWindow(tabs: tabs, first: navigation.firstID, capacity: capacity,
                                           returnTo: navigation.returnTo)
        let viewport = max(0, width - (window.shortcut == nil ? 0 : reserved))
        let cellWidth = viewport / CGFloat(capacity)
        let showClose = tabs.count == 1 && model.canCloseRemoteTerminalTab(tabs[0].id)
        return HStack(spacing: 0) {
            ScrollView(.horizontal) {
                HStack(spacing: 0) {
                    ForEach(tabs) { tab in
                        tabItem(navigation.item(tab, in: model), height: height, detailed: detailed, close: showClose)
                            .frame(width: max(cellWidth, showClose && typeSize.isAccessibilitySize ? minTabWidth * 2 : 0))
                            .id(tab.id)
                    }
                }
                .scrollTargetLayout()
                // A scroll made by UIKit, including accessibility scrolling,
                // can leave scrollPosition pointing at the previous page.
                .onGeometryChange(for: UUID?.self) { geometry in
                    let frame = geometry.frame(in: .scrollView(axis: .horizontal))
                    let step = frame.width / CGFloat(tabs.count)
                    guard step > 0 else { return nil }
                    let index = Int((-frame.minX / step).rounded())
                    guard tabs.indices.contains(index), abs(frame.minX + CGFloat(index) * step) < 1 else { return nil }
                    return tabs[index].id
                } action: { alignedTab = $0 }
            }
            .scrollIndicators(.hidden)
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            .scrollTargetBehavior(.viewAligned)
            .scrollPosition(id: $navigation.firstID, anchor: .leading)
            .frame(width: viewport)
            .task(id: alignedTab) {
                guard let alignedTab, alignedTab != navigation.firstID else { return }
                // Avoid snapping back if a drag just traverses a cell boundary.
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                navigation.firstID = alignedTab
            }
            .onChange(of: selectedTab, initial: true) { _, id in
                navigation.selectionChanged(id)
                navigation.firstID = window.leadingTab(revealing: id, in: tabs)
            }
            .onChange(of: capacity) { _, _ in
                navigation.firstID = window.leadingTab(revealing: selectedTab, in: tabs)
            }
            .onChange(of: tabs) { old, new in
                if old.map(\.id) != new.map(\.id) {
                    navigation.firstID = window.leadingTab(revealing: selectedTab, in: new)
                }
                navigation.catalogChanged(from: old, to: new, window: window, selected: selectedTab)
            }
            .onChange(of: window.visible) { _, visible in
                if let notice = navigation.notice, visible.contains(notice.id) { navigation.notice = nil }
            }
            if let shortcut = window.shortcut {
                shortcutButton(shortcut, width: reserved, height: height)
            }
            listButton(count: tabs.count, window: window, height: height)
        }
    }

    private func tabItem(_ item: PhoneTerminalTabItem, height: CGFloat, detailed: Bool, close: Bool) -> some View {
        let tab = item.tab
        let selected = selectedTab == item.id
        return HStack(spacing: 0) {
            Button {
                if selected {
                    navigation.showsList ? navigation.dismiss() : navigation.showList()
                } else {
                    navigation.open(tab, from: selectedTab, select: select)
                }
            } label: {
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 4) {
                        if item.id == leftPaneTab || item.id == rightPaneTab {
                            Image(systemName: item.id == leftPaneTab ? "rectangle.lefthalf.inset.filled" : "rectangle.righthalf.inset.filled")
                                .font(.caption2)
                        }
                        Text(verbatim: String(tab.number))
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(selected ? JIKAStyle.brandGreen : JIKAStyle.muted)
                            .lineLimit(1).minimumScaleFactor(0.7)
                        Text(verbatim: item.name)
                            .font(.footnote.weight(selected ? .bold : .semibold))
                            .lineLimit(1)
                    }
                    if detailed && (tab.status != nil || item.program != nil) {
                        subtitle(item)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 6)
                .frame(height: height)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(JIKAStyle.ink)
            .accessibilityLabel(Text(verbatim: item.label))
            .accessibilityValue(tab.elapsedAccessibilityValue)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier("terminal.tabs.select." + item.id.uuidString)
            .contextMenu {
                Button("terminal.tabs.overview", systemImage: "square.on.square") { navigation.showList() }
                Button("terminal.tabs.rename", systemImage: "pencil") {
                    name = item.alias ?? ""
                    editing = item
                }
            } preview: {
                PhoneTerminalTabPreview(item: item)
            }
            if close {
                TerminalTabCloseButton(tab: tab, height: height) { model.closeRemoteTerminalTab(item.id) }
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

    @ViewBuilder
    private func subtitle(_ item: PhoneTerminalTabItem) -> some View {
        if let status = item.tab.status {
            item.statusLine(status) { badge in
                ViewThatFits(in: .horizontal) {
                    if let program = item.program {
                        let process = Text(verbatim: program).font(.caption2.monospaced())
                            .tracking(-0.4).foregroundStyle(JIKAStyle.muted)
                        HStack(spacing: 3) {
                            process
                            badge.label(.compact)
                        }.fixedSize()
                        if status.tabActionPriority == nil {
                            HStack(spacing: 4) {
                                process
                                badge.label(.compactText)
                            }.fixedSize()
                        }
                    }
                    badge.label(.compact).fixedSize()
                    if badge.elapsed != nil { badge.label(.compactText).fixedSize() }
                    badge.label(.textOnly).minimumScaleFactor(0.8)
                }
            }
        } else if let program = item.program {
            Text(verbatim: program).font(.caption2.monospaced()).foregroundStyle(JIKAStyle.muted).lineLimit(1)
        }
    }

    private func shortcutButton(_ shortcut: PhoneTerminalTabWindow.Shortcut, width: CGFloat, height: CGFloat) -> some View {
        let item = navigation.item(shortcut.tab, in: model)
        let status = shortcut.direction == nil ? nil : item.tab.status
        let color = status?.tabTint ?? JIKAStyle.ink
        let description = switch shortcut.direction {
        case .left: L("terminal.tabs.offscreen.left")
        case .right: L("terminal.tabs.offscreen.right")
        case nil: L("terminal.tabs.return")
        }
        return Button {
            navigation.open(item.tab, from: selectedTab, select: select)
        } label: {
            VStack(spacing: 1) {
                HStack(spacing: 3) {
                    if shortcut.direction == .left { Image(systemName: "chevron.left").font(.caption2.bold()) }
                    Image(systemName: status?.symbol ?? "arrow.uturn.backward")
                    Text(verbatim: String(item.tab.number)).monospacedDigit()
                    if shortcut.direction == .right { Image(systemName: "chevron.right").font(.caption2.bold()) }
                }
                .font(.footnote.bold())
                Text(verbatim: status?.label ?? L("action.back")).font(.caption2.weight(.semibold))
            }
            .lineLimit(1).minimumScaleFactor(0.7)
            .padding(.horizontal, 2)
            .frame(width: width, height: height)
            .foregroundStyle(color)
            .background(color.opacity(status == nil ? 0.065 : 0.14))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: description + ", " + item.label))
        .accessibilityValue(item.tab.elapsedAccessibilityValue)
        .accessibilityIdentifier(shortcut.direction == nil ? "terminal.tabs.return" : "terminal.tabs.attention")
        .contextMenu {
            Button("action.open", systemImage: "terminal") { navigation.open(item.tab, from: selectedTab, select: select) }
        } preview: { PhoneTerminalTabPreview(item: item) }
    }

    private func listButton(count: Int, window: PhoneTerminalTabWindow, height: CGFloat) -> some View {
        let offscreen = window.offscreenCount
        let total = count == 1 ? L("terminal.tab.single") : L(.terminalTabsCount(count))
        return Button {
            navigation.showsList ? navigation.dismiss() : navigation.showList()
        } label: {
            ZStack(alignment: .topTrailing) {
                ZStack {
                    RoundedRectangle(cornerRadius: 4).stroke(lineWidth: 1.5).offset(x: -3, y: -3)
                    RoundedRectangle(cornerRadius: 4).fill(JIKAStyle.sessionToolbar)
                        .stroke(.foreground, lineWidth: 1.5)
                    Text(verbatim: String(count)).font(.system(size: 12, weight: .bold).monospacedDigit())
                        .lineLimit(1).minimumScaleFactor(0.6)
                }
                .foregroundStyle(navigation.showsList ? JIKAStyle.brandGreen : JIKAStyle.ink)
                .frame(width: 20, height: 20).offset(x: 1, y: 1)
                .frame(width: actionWidth, height: height)
                if offscreen > 1 {
                    Text(verbatim: String(offscreen))
                        .font(.system(size: 11, weight: .bold).monospacedDigit())
                        .padding(.horizontal, 3).frame(minWidth: 16, minHeight: 16)
                        .foregroundStyle(JIKAStyle.sessionToolbar)
                        .background(window.shortcut?.tab.status?.tabTint ?? JIKAStyle.ink, in: Capsule())
                        .padding(2)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("terminal.tabs.overview")
        .accessibilityValue(Text(verbatim: offscreen > 0
            ? total + ", " + L(.terminalTabsOffscreenCount(offscreen)) : total))
        .accessibilityIdentifier("terminal.tabs.overview")
    }
}

@MainActor
struct PhoneTerminalAddTabButton: View {
    @ObservedObject var model: SessionModel
    let height: CGFloat
    let add: () -> Void

    static func isShown(_ model: SessionModel) -> Bool {
        model.canCreateRemoteTerminalTab || (model.creatingRemoteTerminalTab && model.remoteTerminalInputAllowed)
    }

    var body: some View {
        Button(action: add) {
            Group {
                if model.creatingRemoteTerminalTab {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "plus").font(.body.weight(.medium))
                }
            }
            .frame(width: 44, height: height)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(JIKAStyle.ink)
        .disabled(!model.canCreateRemoteTerminalTab)
        .accessibilityLabel(Text(verbatim: model.creatingRemoteTerminalTab ? L("terminal.tab.creating") : L("terminal.tab.new")))
        .accessibilityIdentifier("terminal.tabs.add")
    }
}
