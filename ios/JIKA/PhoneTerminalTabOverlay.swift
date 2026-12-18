import SwiftUI

/// An in-place sheet above the active keyboard. Presenting it never resizes
/// the underlying PTY or replaces the web view that owns keyboard focus.
@MainActor
struct PhoneTerminalTabOverlay: View {
    @ObservedObject var model: SessionModel
    @ObservedObject var display: TerminalDisplay
    let navigation: PhoneTerminalTabNavigation
    let selectedTab: UUID?
    let leftPaneTab: UUID?
    let rightPaneTab: UUID?
    let peerName: String
    let viewOnly: Bool
    let splitKeyboardHeight: CGFloat?
    let select: (UUID) -> Void
    let add: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .footnote) private var cardHeight: CGFloat = 91
    @GestureState private var drag: CGFloat = 0

    var body: some View {
        GeometryReader { area in
            let keyboard = splitKeyboardHeight ?? display.keyboardControlsHeight
            // With a very short landscape viewport, cover just enough of the
            // keyboard for a header and one scrollable row to remain usable.
            let inset = min(keyboard, max(0, area.size.height - 178))
            ZStack(alignment: .topTrailing) {
                if navigation.showsList {
                    Color.black.opacity(0.43)
                        .ignoresSafeArea(.container, edges: .bottom)
                        .onTapGesture { navigation.dismiss() }
                        .accessibilityHidden(true)
                    list(width: area.size.width, available: area.size.height - inset)
                        .offset(y: drag)
                        .transition(reduceMotion ? .opacity : .move(edge: .bottom))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                        .clipped()
                        .padding(.bottom, inset)
                } else if let notice = navigation.notice,
                          let tab = model.remoteTerminalTabs.first(where: { $0.id == notice.id && $0.status == notice.status }) {
                    banner(navigation.item(tab, in: model), status: notice.status)
                        .id(notice)
                        .transition(.opacity)
                        .padding(8)
                        .task(id: notice) {
                            do { try await Task.sleep(for: .seconds(4)) } catch { return }
                            if navigation.notice == notice { navigation.notice = nil }
                        }
                } else if viewOnly {
                    TerminalViewOnlyChip().padding(8)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: navigation.showsList)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: navigation.notice)
        }
        .foregroundStyle(JIKAStyle.ink)
    }

    private func banner(_ item: PhoneTerminalTabItem, status: TerminalProgramStatus) -> some View {
        HStack(spacing: 0) {
            Button {
                navigation.open(item.tab, from: selectedTab, select: select)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: status.symbol)
                    Text(verbatim: String(item.tab.number)).monospacedDigit()
                    Text(verbatim: item.name).foregroundStyle(JIKAStyle.ink)
                    Text(verbatim: status.label).layoutPriority(1)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").font(.caption.bold())
                }
                .font(.footnote.weight(.semibold))
                .lineLimit(1).minimumScaleFactor(0.8)
                .padding(.leading, 12)
                .frame(minHeight: 46)
                .contentShape(Rectangle())
            }
            .accessibilityLabel(Text(verbatim: item.label))
            .accessibilityIdentifier("terminal.tabs.notice.open")
            Button { navigation.notice = nil } label: {
                Image(systemName: "xmark").font(.footnote.weight(.medium))
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("action.close")
            .accessibilityIdentifier("terminal.tabs.notice.dismiss")
        }
        .buttonStyle(.plain)
        .foregroundStyle(status.tabTint)
        .background(status.tabTint.opacity(0.13))
        .background(JIKAStyle.surface)
        .clipShape(RoundedRectangle(cornerRadius: 15))
        .overlay { RoundedRectangle(cornerRadius: 15).stroke(status.tabTint.opacity(0.4)) }
        .shadow(color: .black.opacity(0.28), radius: 8, y: 4)
        .onAppear { UIAccessibility.post(notification: .announcement, argument: item.label) }
    }

    private func list(width: CGFloat, available: CGFloat) -> some View {
        let tabs = PhoneTerminalTabWindow.ordered(model.remoteTerminalTabs)
        let pending = tabs.prefix { $0.status?.tabActionPriority != nil }.count
        let compact = width < 356
        let columns = typeSize.isAccessibilitySize || width < 290 ? 1 : min(4, max(2, Int(width / 185)))
        let rows = (tabs.count + columns - 1) / columns
        let hasFolders = model.remoteTerminalTabDetails.values.contains { $0.directory != nil }
        let compactCards = compact && !typeSize.isAccessibilitySize
        let rowHeight = max(60, cardHeight * (hasFolders ? 1 : 0.75) * (compactCards ? 0.78 : 1))
        let height = min(max(0, available - 8), 66 + CGFloat(rows) * (rowHeight + 8))
        return VStack(spacing: 0) {
            header(count: tabs.count, pending: pending, tint: tabs.first?.status?.tabTint ?? JIKAStyle.ink)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 6)
                    .updating($drag) { value, amount, _ in amount = max(0, value.translation.height) }
                    .onEnded { value in
                        if value.translation.height > 36 || value.predictedEndTranslation.height > 110 {
                            navigation.dismiss()
                        }
                    })
            ScrollView {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: columns), spacing: 8) {
                    ForEach(tabs) { tab in
                        card(navigation.item(tab, in: model), compact: compactCards, height: rowHeight)
                    }
                }
                .padding(.horizontal, compact ? 8 : 12)
                .padding(.bottom, 10)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .frame(height: height)
        .background(JIKAStyle.raised)
        .clipShape(UnevenRoundedRectangle(topLeadingRadius: 22, topTrailingRadius: 22))
        .overlay {
            UnevenRoundedRectangle(topLeadingRadius: 22, topTrailingRadius: 22)
                .strokeBorder(JIKAStyle.separator).allowsHitTesting(false)
        }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .accessibilityIdentifier("terminal.tabs.list")
        .accessibilityAction(.escape) { navigation.dismiss() }
    }

    private func header(count: Int, pending: Int, tint: Color) -> some View {
        VStack(spacing: 0) {
            Capsule().fill(JIKAStyle.muted.opacity(0.65)).frame(width: 36, height: 4).padding(.top, 7)
            HStack(spacing: 8) {
                Text(verbatim: count == 1 ? L("terminal.tab.single") : L(.terminalTabsCount(count)))
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                if pending > 0 {
                    Text(.terminalTabsAttentionCount(pending))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(tint)
                        .accessibilityIdentifier("terminal.tabs.attention.count")
                } else {
                    Text(verbatim: viewOnly ? L("control.view.only") : peerName)
                        .font(.caption).foregroundStyle(JIKAStyle.muted)
                }
                Spacer(minLength: 0)
                if PhoneTerminalAddTabButton.isShown(model) {
                    PhoneTerminalAddTabButton(model: model, height: 44) {
                        navigation.dismiss()
                        add()
                    }
                }
                Button { navigation.dismiss() } label: {
                    Image(systemName: "xmark").font(.caption.bold())
                        .frame(width: 28, height: 28)
                        .background(Color.white.opacity(0.1), in: Circle())
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("action.close")
                .accessibilityIdentifier("terminal.tabs.list.dismiss")
            }
            .lineLimit(1).minimumScaleFactor(0.75)
            .frame(height: 48)
            .padding(.leading, 16).padding(.trailing, 6)
        }
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    }

    private func card(_ item: PhoneTerminalTabItem, compact: Bool, height: CGFloat) -> some View {
        let selected = item.id == selectedTab
        let close = selected && model.canCloseRemoteTerminalTab(item.id)
        let pending = item.tab.status?.tabActionPriority != nil
        let tint = selected ? JIKAStyle.brandGreen : pending ? item.tab.status?.tabTint ?? JIKAStyle.ink : JIKAStyle.ink
        return Button {
            navigation.open(item.tab, from: selectedTab, select: select)
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(verbatim: String(item.tab.number))
                        .font(.caption.monospacedDigit().bold())
                        .foregroundStyle(selected ? JIKAStyle.sessionToolbar : tint)
                        .padding(.horizontal, 4)
                        .frame(minWidth: 21, minHeight: 21)
                        .background(tint.opacity(selected ? 1 : 0.15), in: RoundedRectangle(cornerRadius: 6))
                    Text(verbatim: item.name)
                        .font(.footnote.weight(.semibold))
                        .minimumScaleFactor(0.9)
                    Spacer(minLength: 0)
                    if selected && !(compact && close) {
                        Image(systemName: "checkmark").font(.caption2.bold()).foregroundStyle(tint)
                    } else if item.id == leftPaneTab || item.id == rightPaneTab {
                        Image(systemName: item.id == leftPaneTab ? "rectangle.lefthalf.inset.filled" : "rectangle.righthalf.inset.filled")
                            .font(.caption).foregroundStyle(JIKAStyle.muted)
                    }
                }
                .padding(.trailing, close ? 31 : 0)
                Spacer(minLength: 0)
                if let directory = item.details?.directory {
                    HStack(spacing: 4) {
                        Image(systemName: "folder")
                        Text(verbatim: directory).truncationMode(.middle)
                    }
                    .font(.caption2).foregroundStyle(JIKAStyle.muted)
                    Spacer(minLength: 0)
                }
                if let status = item.tab.status {
                    item.statusLine(status) { badge in
                        badge.withProgram(item.program, font: .caption2.monospaced(), spread: true)
                    }
                } else if let program = item.program {
                    Text(verbatim: program).font(.caption2.monospaced()).foregroundStyle(JIKAStyle.muted)
                }
            }
            .lineLimit(1)
            .padding(.horizontal, compact ? 8 : 10)
            .padding(.vertical, compact ? 6 : 10)
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .background(tint.opacity(selected || pending ? 0.1 : 0.045), in: RoundedRectangle(cornerRadius: 14))
            .overlay {
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(tint.opacity(selected ? 0.65 : pending ? 0.4 : 0.05), lineWidth: selected ? 1.5 : 1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: item.label))
        .accessibilityValue(item.tab.elapsedAccessibilityValue)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("terminal.tabs.list.select." + item.id.uuidString)
        .overlay(alignment: .topTrailing) {
            if close {
                TerminalTabCloseButton(tab: item.tab, height: 44) { model.closeRemoteTerminalTab(item.id) }
                    .foregroundStyle(JIKAStyle.muted)
            }
        }
    }
}

struct PhoneTerminalTabPreview: View {
    let item: PhoneTerminalTabItem

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: L(.terminalTabNumberTitle(item.tab.number, item.name))).font(.headline).lineLimit(3)
            if let path = item.details?.directory {
                Label { Text(verbatim: path).lineLimit(3).truncationMode(.middle) } icon: { Image(systemName: "folder") }
                    .font(.caption).foregroundStyle(JIKAStyle.muted)
            }
            if item.program != nil || item.tab.status != nil {
                HStack {
                    if let program = item.program { Text(verbatim: program).font(.caption.monospaced()).lineLimit(1) }
                    if let status = item.tab.status { item.statusLine(status) { $0.label() } }
                }
            }
        }
        .padding(14)
        .frame(width: 280, alignment: .leading)
        .foregroundStyle(JIKAStyle.ink)
        .background(JIKAStyle.raised)
        .environment(\.colorScheme, .dark)
    }
}
