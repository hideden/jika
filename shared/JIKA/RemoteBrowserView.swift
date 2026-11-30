import SwiftUI
import WebKit

@MainActor
struct RemoteBrowserView: View {
    @ObservedObject private var session: BrowserTunnelSession
    @StateObject private var tab: RemoteBrowserTab
    @Environment(\.dismiss) private var dismiss
    @FocusState private var editing: Bool
    @State private var address = ""
    let peerName: String

    init(session: BrowserTunnelSession, peerName: String) {
        self.session = session
        self.peerName = peerName
        _tab = StateObject(wrappedValue: RemoteBrowserTab(session: session))
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Button { tab.traverse(forward: false) } label: {
                        Label("戻る", systemImage: "chevron.backward")
                    }.disabled(!tab.canGoBack)
                    Button { tab.traverse(forward: true) } label: {
                        Label("進む", systemImage: "chevron.forward")
                    }.disabled(!tab.canGoForward)
                    TextField("URLを入力", text: $address)
                        .textFieldStyle(.roundedBorder)
                        .focused($editing)
                        #if os(iOS)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()
                        .submitLabel(.go)
                        .onSubmit { open() }
                    if editing || tab.url == nil {
                        Button { open() } label: { Label("開く", systemImage: "arrow.right") }
                            .disabled(address.isEmpty || tab.webView == nil)
                    } else {
                        Button { tab.reload() } label: {
                            Label("ページを再読み込み", systemImage: "arrow.clockwise")
                        }
                    }
                }
                .labelStyle(.iconOnly)
                .padding(10)
                Divider()
                if let error = tab.errorText {
                    Text(verbatim: error)
                        .font(.callout)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .background(JIKAStyle.raised)
                }
                ZStack {
                    if let webView = tab.webView {
                        BrowserPageView(webView: webView)
                        if tab.url == nil && !tab.loading {
                            ContentUnavailableView("URLを入力", systemImage: "globe",
                                                   description: Text(verbatim: "https://…  ·  localhost:3000"))
                                .allowsHitTesting(false)
                        }
                    } else if tab.errorText == nil {
                        ProgressView()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(alignment: .top) {
                    if tab.loading { ProgressView(value: tab.progress).progressViewStyle(.linear) }
                }
            }
            .navigationTitle(peerName)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("閉じる") { tab.stop(); dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, idealWidth: 900, minHeight: 340, idealHeight: 640)
        #endif
        .task { await tab.start() }
        .onChange(of: session.allowed) { _, allowed in
            if !allowed { tab.stop(); dismiss() }
        }
        .onChange(of: tab.url) { _, url in
            if !editing, let url { address = url.absoluteString }
        }
        .onDisappear { tab.stop() }
    }

    private func open() {
        editing = false
        tab.navigate(address)
    }
}

#if os(macOS)
private struct BrowserPageView: NSViewRepresentable {
    let webView: WKWebView
    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ view: WKWebView, context: Context) {}
}
#else
private struct BrowserPageView: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ view: WKWebView, context: Context) {}
}
#endif
