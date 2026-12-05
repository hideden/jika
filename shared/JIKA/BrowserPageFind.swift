import SwiftUI
import WebKit

extension Notification.Name {
    static let browserFindAction = Notification.Name("JIKA.browserFindAction")
}

@MainActor
final class BrowserPageFind: ObservableObject {
    @Published private(set) var isPresented = false
    @Published private(set) var focusRequest = 0
    @Published private(set) var matchFound: Bool?
    @Published var query = "" {
        didSet { if query != oldValue { find() } }
    }

    private weak var webView: WKWebView?
    private var request = 0

    func present(in view: WKWebView) {
        if webView !== view { close() }
        webView = view
        isPresented = true
        focusRequest += 1
    }

    func find(backwards: Bool = false) {
        guard let webView else { return }
        request += 1
        let current = request
        matchFound = nil
        let options = WKFindConfiguration()
        options.backwards = backwards
        options.wraps = true
        webView.find(query, configuration: options) { [weak self] result in
            guard let self, request == current, !query.isEmpty else { return }
            matchFound = result.matchFound
        }
    }

    func close() {
        request += 1
        if !query.isEmpty { webView?.find("") { _ in } }
        webView = nil
        isPresented = false
        query = ""
        matchFound = nil
    }
}

@MainActor
struct BrowserPageFindBar: View {
    @ObservedObject var search: BrowserPageFind
    @ObservedObject var tab: RemoteBrowserTab
    @FocusState private var focused: Bool
    #if os(iOS)
    @Environment(\.splitBrowserKeyboard) private var splitKeyboard
    #endif

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            searchField
            if search.matchFound == false {
                Text("search.no.matches").font(.caption).foregroundStyle(.secondary)
            }
            button("search.previous", "chevron.up") { search.find(backwards: true) }
                .disabled(search.query.isEmpty)
            button("search.next", "chevron.down") { search.find() }
                .disabled(search.query.isEmpty)
            button("search.close", "xmark") { search.close() }
        }
        .padding(.leading, 12).padding(.trailing, 4)
        .background(.regularMaterial)
        .onAppear { focused = true }
        .onChange(of: search.focusRequest) { _, _ in focused = true }
        .onChange(of: tab.loading) { _, loading in
            if !loading && !search.query.isEmpty { search.find() }
        }
        .accessibilityAction(.escape) { search.close() }
        #if os(macOS)
        .onExitCommand { search.close() }
        #endif
    }

    @ViewBuilder
    private var searchField: some View {
        #if os(iOS)
        if let splitKeyboard, let keyboard = tab.splitKeyboard {
            BrowserKeyboardTextField(text: $search.query, keyboard: keyboard, usesJIKAKeyboard: splitKeyboard.usesJIKAKeyboard,
                                     title: "browser.find.title", identifier: "browser.find.field",
                                     returnKey: .search, focusRequest: search.focusRequest,
                                     requestKeyboard: splitKeyboard.requestKeyboard, submit: { search.find() })
        } else { systemSearchField }
        #else
        systemSearchField
        #endif
    }

    private var systemSearchField: some View {
        TextField("browser.find.title", text: $search.query)
            .textFieldStyle(.plain)
            .focused($focused)
            .onSubmit { search.find() }
            .accessibilityIdentifier("browser.find.field")
            #if os(iOS)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .submitLabel(.search)
            #endif
    }

    private func button(_ title: LocalizedStringKey, _ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .labelStyle(.iconOnly)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
