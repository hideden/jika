import SwiftUI
import WebKit

@MainActor
struct RemoteBrowserView: View {
    @ObservedObject private var session: BrowserTunnelSession
    @StateObject private var tabs: RemoteBrowserTabs
    @StateObject private var bookmarks: BrowserBookmarks
    @Environment(\.dismiss) private var dismiss
    @State private var panel: Panel?
    @State private var headerHeight: CGFloat = 52
    @State private var dockHeight: CGFloat = 58
    let peerName: String
    private let onBack: (() -> Void)?

    private enum Panel: Identifiable {
        case tabs, bookmarks
        var id: Self { self }
    }

    init(session: BrowserTunnelSession, peerName: String, tabs: RemoteBrowserTabs? = nil,
         onBack: (() -> Void)? = nil) {
        self.session = session
        self.peerName = peerName
        self.onBack = onBack
        _tabs = StateObject(wrappedValue: tabs ?? RemoteBrowserTabs(session: session))
        _bookmarks = StateObject(wrappedValue: session.makeBookmarks())
    }

    var body: some View {
        GeometryReader { geometry in
            BrowserCanvas(tab: tabs.selectedTab, bookmarks: bookmarks,
                          headerHeight: headerHeight, dockHeight: dockHeight,
                          safeArea: geometry.safeAreaInsets)
            .id(tabs.selectedTab.id)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .topLeading) {
                VStack(alignment: .leading, spacing: 6) {
                    Button(action: leave) {
                        HStack(spacing: 9) {
                            Image(systemName: "chevron.backward").fontWeight(.semibold)
                            Text(verbatim: peerName).font(.subheadline.weight(.semibold))
                                .lineLimit(1).truncationMode(.middle)
                        }
                        .padding(.horizontal, 15).frame(minHeight: 44)
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .browserGlass()
                    .accessibilityLabel("browser.connection.back")
                    .accessibilityValue(Text(verbatim: peerName))
                    .accessibilityIdentifier("browser.back")
                    BrowserPageError(tab: tabs.selectedTab)
                }
                .padding(.horizontal, 12).padding(.top, 6)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { headerHeight = $0 }
            }
            .overlay(alignment: .bottom) {
                BrowserAddressDock(tabs: tabs, tab: tabs.selectedTab,
                                   showBookmarks: { panel = .bookmarks }, showTabs: { panel = .tabs })
                    .id(tabs.selectedTab.id)
                    .frame(maxWidth: 680)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { dockHeight = $0 }
            }
        }
        #if os(iOS)
        .browserHeaderPlacement()
        .background {
            // The visible New Tab action lives in the picker. Keep ⌘T available while browsing.
            Button("browser.tab.new") { tabs.addTab() }
                .keyboardShortcut("t", modifiers: .command)
                .disabled(panel != nil)
                .opacity(0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        #endif
        .sheet(item: $panel) { panel in
            switch panel {
            case .bookmarks: BrowserBookmarkList(bookmarks: bookmarks, tab: tabs.selectedTab)
            case .tabs: BrowserTabPicker(tabs: tabs)
            }
        }
        .task { await tabs.start() }
        .onChange(of: session.allowed) { _, allowed in
            if !allowed { leave() }
        }
        .onDisappear { tabs.stop() }
    }

    private func leave() {
        tabs.stop()
        if let onBack { onBack() } else { dismiss() }
    }
}

private extension View {
    #if os(iOS)
    @ViewBuilder
    func browserHeaderPlacement() -> some View {
        if #available(iOS 27.1, *) { modifier(DuoBrowserHeaderPlacement()) } else { self }
    }
    #endif

    @ViewBuilder
    func browserGlass() -> some View {
        if #available(iOS 26, macOS 26, *) {
            glassEffect(.regular, in: .capsule)
        } else {
            background(.regularMaterial, in: Capsule())
                .overlay { Capsule().strokeBorder(.primary.opacity(0.13)).allowsHitTesting(false) }
                .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
        }
    }
}

#if os(iOS)
@available(iOS 27.1, *)
private struct DuoBrowserHeaderPlacement: ViewModifier {
    @Environment(\.toolbarVerticalEdge) private var verticalBarEdge
    @State private var hasHinge = false
    @State private var isPortrait = false

    func body(content: Content) -> some View {
        let useTopRow = hasHinge && isPortrait
        content
            .ignoresSafeArea(.container, edges: useTopRow ? .top : [])
            // A horizontal status bar occupies this row; a side bar leaves it free.
            .toolbarVisibility(useTopRow && verticalBarEdge == nil ? .hidden : .automatic, for: .statusBar)
            .onHingeChange { _, state in hasHinge = state.hinge != nil }
            .background {
                // The keyboard can make a portrait browser's content wider than it is tall.
                Color.clear
                    .onGeometryChange(for: Bool.self) { $0.size.height > $0.size.width } action: { isPortrait = $0 }
                    .ignoresSafeArea()
            }
    }
}
#endif

@MainActor
private struct BrowserCanvas: View {
    @ObservedObject var tab: RemoteBrowserTab
    let bookmarks: BrowserBookmarks
    let headerHeight: CGFloat
    let dockHeight: CGFloat
    let safeArea: EdgeInsets

    var body: some View {
        ZStack {
            JIKAStyle.browserStartBackground.ignoresSafeArea(.container)
            if let webView = tab.webView {
                BrowserPageView(webView: webView, topInset: headerHeight + safeArea.top,
                                bottomInset: dockHeight + safeArea.bottom)
                    .ignoresSafeArea(.container)
                    .opacity(tab.url == nil ? 0 : 1)
                    .allowsHitTesting(tab.url != nil)
                    .accessibilityHidden(tab.url == nil)
            }
            if tab.url == nil {
                BrowserStartPage(bookmarks: bookmarks, open: { tab.navigate($0) })
                    .padding(.top, headerHeight)
                    .padding(.bottom, dockHeight)
            }
        }
    }
}

@MainActor
private struct BrowserStartPage: View {
    @ObservedObject var bookmarks: BrowserBookmarks
    let open: (URL) -> Void

    var body: some View {
        if bookmarks.items.isEmpty {
            ContentUnavailableView("browser.bookmarks.empty", systemImage: "bookmark")
                .accessibilityIdentifier("browser.start.empty")
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("browser.bookmarks.title")
                        .font(.title2.bold())
                        .accessibilityAddTraits(.isHeader)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 166), spacing: 10)], spacing: 10) {
                        ForEach(bookmarks.items) { bookmark in
                            Button {
                                open(bookmark.url)
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: "bookmark.fill")
                                        .foregroundStyle(JIKAStyle.accentText)
                                        .frame(width: 32, height: 36)
                                        .background(JIKAStyle.accentSoft, in: RoundedRectangle(cornerRadius: 8))
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(verbatim: bookmark.title)
                                            .font(.subheadline.weight(.semibold)).lineLimit(1)
                                        Text(verbatim: bookmark.url.absoluteString)
                                            .font(.caption).foregroundStyle(.secondary)
                                            .lineLimit(1).truncationMode(.middle)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .padding(12)
                                .background(JIKAStyle.surface, in: RoundedRectangle(cornerRadius: 14))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxWidth: 760, alignment: .leading)
                .padding(.horizontal, 18)
                .padding(.vertical, 16)
                .frame(maxWidth: .infinity)
            }
            .accessibilityIdentifier("browser.start.bookmarks")
        }
    }
}

@MainActor
private struct BrowserPageError: View {
    @ObservedObject var tab: RemoteBrowserTab

    var body: some View {
        if let message = tab.errorText {
            Text(verbatim: message)
                .font(.callout)
                .padding(10)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                .frame(maxWidth: 470, alignment: .leading)
        }
    }
}

@MainActor
private struct BrowserAddressDock: View {
    @ObservedObject var tabs: RemoteBrowserTabs
    @ObservedObject var tab: RemoteBrowserTab
    let showBookmarks: () -> Void
    let showTabs: () -> Void
    @FocusState private var focused: Bool
    @State private var editing = false
    @State private var draft = ""

    var body: some View {
        HStack(spacing: 6) {
            if editing {
                HStack(spacing: 0) {
                    TextField("browser.url.placeholder", text: $draft)
                        .textFieldStyle(.plain)
                        .padding(.leading, 16)
                        .focused($focused)
                        #if os(iOS)
                        .keyboardType(.webSearch)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()
                        .submitLabel(.go)
                        .onSubmit(submit)
                        .onAppear { focused = true }
                        .accessibilityIdentifier("browser.address")
                    iconButton("action.open", "arrow.right", action: submit)
                        .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .browserGlass()
                iconButton("action.cancel", "xmark", action: endEditing)
                    .browserGlass()
            } else {
                HStack(spacing: 0) {
                    iconButton("browser.page.back", "chevron.backward") { tab.traverse(forward: false) }
                        .disabled(!tab.canGoBack)
                        .accessibilityIdentifier("browser.page.back")
                    iconButton("browser.forward", "chevron.forward") { tab.traverse(forward: true) }
                        .disabled(!tab.canGoForward)
                        .accessibilityIdentifier("browser.forward")
                }
                .browserGlass()
                iconButton("browser.bookmarks.title", "book", action: showBookmarks)
                    .browserGlass()
                    .accessibilityIdentifier("browser.bookmarks.show")
                HStack(spacing: 0) {
                    Button {
                        if tab.errorText == nil || draft.isEmpty { draft = tab.url?.absoluteString ?? "" }
                        editing = true
                    } label: {
                        Group {
                            if let url = tab.url {
                                Text(verbatim: url.absoluteString).truncationMode(.middle)
                            } else {
                                Label("browser.url.placeholder", systemImage: "magnifyingglass")
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .font(.subheadline)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, minHeight: 46)
                        .padding(.horizontal, 5)
                        .contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("browser.address.display")
                    if tab.url != nil {
                        iconButton("browser.reload", "arrow.clockwise") { tab.reload() }
                    }
                }
                .overlay(alignment: .bottom) {
                    if tab.loading {
                        ProgressView(value: tab.progress).progressViewStyle(.linear)
                            .tint(JIKAStyle.accentText).padding(.horizontal, 18)
                            .allowsHitTesting(false)
                    }
                }
                .browserGlass()
                .browserAddressSwipe(selectNeighbor)
                Button(action: showTabs) {
                    Text(verbatim: String(tabs.tabs.count))
                        .font(.caption.bold().monospacedDigit())
                        .padding(.horizontal, 4)
                        .frame(minWidth: 22, minHeight: 22)
                        .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(lineWidth: 1.6) }
                        .frame(minWidth: 44, minHeight: 46)
                        .contentShape(Capsule())
                }
                .browserGlass()
                .accessibilityLabel("browser.tabs.title")
                .accessibilityValue(Text(verbatim: String(tabs.tabs.count)))
                .accessibilityIdentifier("browser.tabs.show")
            }
        }
        .buttonStyle(.plain)
        .onChange(of: focused) { wasFocused, isFocused in
            if wasFocused && !isFocused { editing = false }
        }
        #if os(macOS)
        .onExitCommand { if editing { endEditing() } }
        #endif
    }

    private func iconButton(_ label: LocalizedStringKey, _ symbol: String,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(label, systemImage: symbol)
                .labelStyle(.iconOnly)
                .frame(width: 44, height: 46)
                .contentShape(Rectangle())
        }
    }

    private func selectNeighbor(_ offset: Int) {
        guard !editing, let index = tabs.tabs.firstIndex(where: { $0 === tab }) else { return }
        let next = index + offset
        if tabs.tabs.indices.contains(next) { tabs.select(tabs.tabs[next]) }
    }

    private func endEditing() {
        focused = false
        editing = false
    }

    private func submit() {
        guard !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        tab.navigate(draft)
        endEditing()
    }
}

@MainActor
private struct BrowserTabPicker: View {
    @ObservedObject var tabs: RemoteBrowserTabs
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List(tabs.tabs) { tab in
                BrowserTabRow(tab: tab, selected: tab === tabs.selectedTab, select: {
                    tabs.select(tab)
                    dismiss()
                }, close: { tabs.close(tab) })
            }
            .listStyle(.plain)
            .navigationTitle("browser.tabs.title")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        tabs.addTab()
                        dismiss()
                    } label: {
                        Label("browser.tab.new", systemImage: "plus")
                    }
                    .accessibilityIdentifier("browser.tab.add")
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button("action.done") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 360, idealWidth: 420, minHeight: 270, idealHeight: 340)
        #else
        .presentationDetents([.medium, .large])
        #endif
    }
}

@MainActor
private struct BrowserTabRow: View {
    @ObservedObject var tab: RemoteBrowserTab
    let selected: Bool
    let select: () -> Void
    let close: () -> Void

    var body: some View {
        HStack {
            Button(action: select) {
                HStack {
                    Image(systemName: selected ? "checkmark.circle.fill" : "globe")
                        .foregroundStyle(selected ? JIKAStyle.accentText : .secondary)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: tab.title ?? tab.url?.host() ?? L("browser.tab.new"))
                            .font(.body.weight(.medium)).lineLimit(1)
                        if let url = tab.url {
                            Text(verbatim: url.absoluteString).font(.caption).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle)
                        }
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .accessibilityAddTraits(selected ? .isSelected : [])
            Button(action: close) {
                Label("browser.tab.close", systemImage: "xmark")
                    .labelStyle(.iconOnly)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityIdentifier("browser.tab.close")
        }
        .buttonStyle(.plain)
    }
}

@MainActor
private struct BrowserBookmarkList: View {
    @ObservedObject var bookmarks: BrowserBookmarks
    @ObservedObject var tab: RemoteBrowserTab
    @Environment(\.dismiss) private var dismiss

    private var currentBookmark: BrowserBookmark? {
        bookmarks.items.first { $0.url == tab.url }
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 0) {
                Button {
                    if let url = tab.url {
                        bookmarks.add(url: url, title: tab.title)
                    }
                } label: {
                    if currentBookmark == nil {
                        Label("browser.bookmarks.add", systemImage: "bookmark")
                    } else {
                        Label("browser.bookmarks.saved", systemImage: "bookmark.fill")
                    }
                }
                .disabled(tab.url == nil || currentBookmark != nil)
                .accessibilityIdentifier("browser.bookmarks.add")
                .padding(12)
                Divider()
                if bookmarks.items.isEmpty {
                    ContentUnavailableView("browser.bookmarks.empty", systemImage: "book")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(bookmarks.items) { item in
                        HStack(spacing: 12) {
                            Button {
                                tab.navigate(item.url)
                                dismiss()
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(verbatim: item.title).lineLimit(1)
                                    Text(verbatim: item.url.absoluteString)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            Button(role: .destructive) { bookmarks.remove(item) } label: {
                                Label("browser.bookmarks.remove", systemImage: "trash")
                                    .labelStyle(.iconOnly)
                                    .padding(6)
                                    .contentShape(Rectangle())
                            }
                            .accessibilityValue(Text(verbatim: item.title))
                        }
                        .buttonStyle(.plain)
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("browser.bookmarks.title")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("action.done") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 360, idealWidth: 420, minHeight: 270, idealHeight: 340)
        #else
        .presentationDetents([.medium, .large])
        #endif
    }
}

#if os(macOS)
private struct BrowserPageView: NSViewRepresentable {
    let webView: WKWebView
    let topInset: CGFloat
    let bottomInset: CGFloat
    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ view: WKWebView, context: Context) {
        if #available(macOS 26, *),
           view.obscuredContentInsets.top != topInset || view.obscuredContentInsets.bottom != bottomInset {
            view.obscuredContentInsets = NSEdgeInsets(top: topInset, left: 0, bottom: bottomInset, right: 0)
        }
    }
}
#else
private struct BrowserPageView: UIViewRepresentable {
    let webView: WKWebView
    let topInset: CGFloat
    let bottomInset: CGFloat
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ view: WKWebView, context: Context) {
        let insets = UIEdgeInsets(top: topInset, left: 0, bottom: bottomInset, right: 0)
        if #available(iOS 26, *) {
            if view.obscuredContentInsets != insets { view.obscuredContentInsets = insets }
        } else {
            view.scrollView.contentInsetAdjustmentBehavior = .never
            if view.scrollView.contentInset != insets { view.scrollView.contentInset = insets }
        }
    }
}
#endif
