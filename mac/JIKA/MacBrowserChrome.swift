import SwiftUI

@MainActor
func macBrowserIconButton(_ title: LocalizedStringKey, _ icon: String, id: String,
                          action: @escaping () -> Void) -> some View {
    Button(action: action) {
        Label(title, systemImage: icon)
            .labelStyle(.iconOnly)
            .frame(width: 28, height: 24)
            .contentShape(Rectangle())
    }
    .buttonStyle(.borderless)
    .help(title)
    .accessibilityIdentifier(id)
}

@MainActor
struct MacBrowserToolbar: View {
    @ObservedObject var tabs: RemoteBrowserTabs
    @ObservedObject var tab: RemoteBrowserTab
    @FocusState private var addressFocused: Bool
    @State private var editing = false
    @State private var draft = ""

    var body: some View {
        GeometryReader { area in
            let controlsEnd: CGFloat = 74
            let newTabSpace: CGFloat = 46
            let addressWidth = max(0, min(510, area.size.width - controlsEnd - newTabSpace))
            let addressCenter = max(area.size.width / 2, controlsEnd + addressWidth / 2)

            ZStack {
                HStack(spacing: 2) {
                    macBrowserIconButton("browser.page.back", "chevron.backward", id: "browser.page.back") {
                        tab.traverse(forward: false)
                    }
                    .disabled(!tab.canGoBack)
                    macBrowserIconButton("browser.forward", "chevron.forward", id: "browser.forward") {
                        tab.traverse(forward: true)
                    }
                    .disabled(!tab.canGoForward)
                    Spacer(minLength: 0)
                    macBrowserIconButton("browser.tab.new", "plus", id: "browser.tab.add") { tabs.addTab() }
                }
                .padding(.leading, 8)
                .padding(.trailing, 10)
                addressBar
                    .frame(width: addressWidth, height: 24)
                    .position(x: addressCenter, y: area.size.height / 2)
            }
        }
        .frame(height: 32)
        .background(JIKAStyle.canvas)
        .overlay(alignment: .bottom) { Divider().allowsHitTesting(false) }
    }

    private var addressBar: some View {
        HStack(spacing: 0) {
            if editing {
                TextField("browser.url.placeholder", text: $draft)
                    .textFieldStyle(.plain)
                    .autocorrectionDisabled()
                    .focused($addressFocused)
                    .onAppear { addressFocused = true }
                    .onSubmit {
                        guard !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                        tab.navigate(draft)
                        endEditing()
                    }
                    .onExitCommand(perform: endEditing)
                    .padding(.leading, 8)
                    .accessibilityIdentifier("browser.address")
            } else {
                // Match the width of the action on the right to center the displayed address.
                Color.clear.frame(width: 28)
                Button {
                    if tab.pageError?.keepsTypedAddress != true || draft.isEmpty { draft = tab.addressURL?.absoluteString ?? "" }
                    editing = true
                } label: {
                    Group {
                        if let url = tab.addressURL {
                            BrowserAddressLabel(url: url, display: tab.addressDisplay)
                        } else {
                            Label("browser.url.placeholder", systemImage: "magnifyingglass")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .font(.callout)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, minHeight: 24)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut("l", modifiers: .command)
                .help(Text(verbatim: addressHelp))
                .accessibilityValue(Text(verbatim: tab.addressURL?.absoluteString ?? ""))
                .accessibilityIdentifier("browser.address.display")
                .browserAddressSwipe(selectNeighbor)
            }

            if tab.loading {
                macBrowserIconButton("browser.stop.loading", "xmark", id: "browser.stop.loading") { tab.stopLoading() }
            } else {
                macBrowserIconButton("browser.reload", "arrow.clockwise", id: "browser.reload") { tab.reload() }
                    .keyboardShortcut("r", modifiers: .command)
                    .disabled(tab.addressURL == nil)
            }
        }
        .background(JIKAStyle.raised, in: RoundedRectangle(cornerRadius: JIKAStyle.insetRadius))
        .overlay {
            RoundedRectangle(cornerRadius: JIKAStyle.insetRadius)
                .strokeBorder(addressFocused ? JIKAStyle.accentText : JIKAStyle.separator)
                .allowsHitTesting(false)
        }
        .overlay(alignment: .bottom) {
            if tab.loading {
                ProgressView(value: tab.progress)
                    .controlSize(.mini)
                    .tint(JIKAStyle.accentText)
                    .padding(.horizontal, 6)
                    .allowsHitTesting(false)
            }
        }
        .onChange(of: addressFocused) { wasFocused, focused in
            if wasFocused && !focused { editing = false }
        }
    }

    // The bar shows only the host. Hovering gives the whole address and what the icon means.
    private var addressHelp: String {
        guard let url = tab.addressURL else { return "" }
        let connection = tab.addressDisplay?.connection.label.map { L($0) }
        return [connection, url.absoluteString].compactMap { $0 }.joined(separator: "\n")
    }

    private func endEditing() {
        addressFocused = false
        editing = false
    }

    private func selectNeighbor(_ offset: Int) {
        guard !editing, let index = tabs.tabs.firstIndex(where: { $0 === tab }),
              tabs.tabs.indices.contains(index + offset) else { return }
        tabs.select(tabs.tabs[index + offset])
    }
}

@MainActor
struct MacBrowserTabBar<Trailing: View>: View {
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var tabs: RemoteBrowserTabs
    @Binding var showsBookmarks: Bool
    @ViewBuilder let trailing: () -> Trailing
    @GestureState private var tabDrag: MacTabDrag?
    private let spacing: CGFloat = 4

    var body: some View {
        HStack(spacing: 6) {
            macBrowserIconButton("browser.bookmarks.title", "sidebar.left", id: "browser.bookmarks.toggle") {
                showsBookmarks.toggle()
            }
            .background(showsBookmarks ? JIKAStyle.accentSoft : Color.clear,
                        in: RoundedRectangle(cornerRadius: JIKAStyle.insetRadius))
            .accessibilityAddTraits(showsBookmarks ? .isSelected : [])
            Divider().frame(height: 16)
            tabStrip
            trailing()
        }
        .padding(.horizontal, 8)
        .frame(height: 34)
        .background(JIKAStyle.canvas)
        .overlay(alignment: .bottom) { Divider().allowsHitTesting(false) }
    }

    private var tabStrip: some View {
        GeometryReader { area in
            let count = tabs.tabs.count
            let slotWidth = min(214, max(126, area.size.width / CGFloat(max(1, count))))
            let rowHeight = area.size.height
            let order = previewOrder(slotWidth: slotWidth, rowHeight: rowHeight)
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(spacing: 0) {
                        ForEach(order) { tab in
                            MacBrowserTab(tab: tab, selected: tab === tabs.selectedTab,
                                          select: { tabs.select(tab) }, pin: { tabs.togglePinned(tab) }, close: { tabs.close(tab) },
                                          reorder: reorderGesture(for: tab.id, slotWidth: slotWidth, rowHeight: rowHeight, proxy: proxy))
                                .opacity(tabDrag?.source == tab.id ? 0 : 1)
                                .padding(.trailing, spacing)
                                .frame(width: slotWidth)
                                .id(tab.id)
                        }
                    }
                    .frame(height: rowHeight)
                    .animation(reduceMotion || tabDrag == nil ? nil : .easeOut(duration: 0.14), value: order.map(\.id))
                    .overlay(alignment: .topLeading) {
                        floatingTab(slotWidth: slotWidth, contentWidth: slotWidth * CGFloat(count), rowHeight: rowHeight)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                    .coordinateSpace(name: "browser.tabStrip")
                }
                .scrollIndicators(.hidden)
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                .onChange(of: tabs.selectedTab.id, initial: true) { _, id in proxy.scrollTo(id) }
                .onChange(of: area.size.width) { _, _ in proxy.scrollTo(tabs.selectedTab.id) }
            }
        }
    }

    private func previewOrder(slotWidth: CGFloat, rowHeight: CGFloat) -> [RemoteBrowserTab] {
        var order = tabs.tabs
        guard let drag = tabDrag, let source = order.firstIndex(where: { $0.id == drag.source }),
              let insertion = MacTabInsertion(at: drag.location, slotWidth: slotWidth, rowHeight: rowHeight, count: order.count) else { return order }
        order.move(fromOffsets: IndexSet(integer: source), toOffset: insertion.offset)
        return order
    }

    @ViewBuilder private func floatingTab(slotWidth: CGFloat, contentWidth: CGFloat, rowHeight: CGFloat) -> some View {
        if let drag = tabDrag, let tab = tabs.tabs.first(where: { $0.id == drag.source }) {
            let inset = slotWidth / 2
            let center = min(contentWidth - inset, max(inset, drag.location.x - drag.grabOffset)) - spacing / 2
            let shape = RoundedRectangle(cornerRadius: JIKAStyle.insetRadius)
            HStack(spacing: 6) {
                MacBrowserTabTitle(tab: tab, selected: true)
                if tab.isPinned { Image(systemName: "pin.fill").font(.caption).foregroundStyle(JIKAStyle.accentText) }
            }
            .padding(.horizontal, 8)
            .frame(width: slotWidth - spacing - 4, height: 27)
            .background(JIKAStyle.raised, in: shape)
            .overlay { shape.strokeBorder(JIKAStyle.separatorStrong, lineWidth: 1 / displayScale) }
            .shadow(color: .black.opacity(0.35), radius: 3, y: 1)
            .position(x: center, y: rowHeight / 2 - 1)
        }
    }

    private func reorderGesture(for id: UUID, slotWidth: CGFloat, rowHeight: CGFloat, proxy: ScrollViewProxy) -> some Gesture {
        DragGesture(minimumDistance: 5, coordinateSpace: .named("browser.tabStrip"))
            .updating($tabDrag) { value, drag, _ in
                guard let index = tabs.tabs.firstIndex(where: { $0.id == id }) else { return }
                let center = (CGFloat(index) + 0.5) * slotWidth
                let grabOffset = drag?.grabOffset ?? value.startLocation.x - center
                drag = MacTabDrag(source: id, location: value.location, grabOffset: grabOffset)
            }
            .onChanged { value in
                let direction: CGFloat = value.translation.width < 0 ? -1 : 1
                let point = CGPoint(x: value.location.x + direction * slotWidth / 2, y: value.location.y)
                if let neighbor = MacTabInsertion(at: point, slotWidth: slotWidth, rowHeight: rowHeight, count: tabs.tabs.count) {
                    proxy.scrollTo(tabs.tabs[neighbor.index].id)
                }
            }
            .onEnded { value in
                if let insertion = MacTabInsertion(at: value.location, slotWidth: slotWidth, rowHeight: rowHeight, count: tabs.tabs.count) {
                    tabs.moveTab(id, toOffset: insertion.offset)
                }
            }
    }
}

@MainActor
private struct MacBrowserTab<Reorder: Gesture>: View {
    @ObservedObject var tab: RemoteBrowserTab
    let selected: Bool
    let select: () -> Void
    let pin: () -> Void
    let close: () -> Void
    let reorder: Reorder

    var body: some View {
        let title = tab.title ?? tab.addressURL?.host() ?? L("browser.tab.new")
        HStack(spacing: 0) {
            Button(action: select) {
                MacBrowserTabTitle(tab: tab, selected: selected)
                    .padding(.leading, 8)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .simultaneousGesture(reorder)
            .help(title)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier("browser.tab.select")
            macBrowserIconButton(tab.isPinned ? "browser.tab.unpin" : "browser.tab.pin", tab.isPinned ? "pin.fill" : "pin",
                                 id: "browser.tab.pin", action: pin)
                .foregroundStyle(tab.isPinned ? JIKAStyle.accentText : JIKAStyle.muted)
                .font(.caption)
                .disabled(tab.url == nil)
            macBrowserIconButton("browser.tab.close", "xmark", id: "browser.tab.close", action: close)
                .font(.caption)
        }
        .background(selected ? JIKAStyle.accentSoft : JIKAStyle.raised, in: RoundedRectangle(cornerRadius: JIKAStyle.insetRadius))
    }
}

@MainActor
private struct MacBrowserTabTitle: View {
    @ObservedObject var tab: RemoteBrowserTab
    let selected: Bool

    var body: some View {
        Label {
            Text(verbatim: tab.title ?? tab.addressURL?.host() ?? L("browser.tab.new")).lineLimit(1)
        } icon: {
            Image(systemName: tab.addressURL == nil ? "doc" : "globe")
                .foregroundStyle(selected ? JIKAStyle.accentText : .secondary)
        }
        .font(.callout)
        .frame(maxWidth: .infinity, minHeight: 26, alignment: .leading)
    }
}
