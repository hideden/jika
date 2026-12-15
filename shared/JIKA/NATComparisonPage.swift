import SwiftUI
import WebKit

/// Identical to the standalone web page. Pre-fill only the enumerated
/// diagnosis code. No remote origins, native script bridge or website storage.
struct NATComparisonPage: View {
    let code: String?
    let language: String

    static func html(code: String?, language: String) -> String? {
        guard let file = Bundle.main.url(forResource: "nat-check", withExtension: "html"),
              let page = try? String(contentsOf: file, encoding: .utf8),
              let fields = page.range(of: #"data-initial="" data-language="""#) else { return nil }
        let initial = (code ?? "").prefix(32).filter { $0.isASCII && ($0.isUppercase || $0.isNumber || $0 == "-") }
        let lang = language == "ja" ? "ja" : "en"
        return page.replacingCharacters(in: fields, with: "data-initial=\"\(initial)\" data-language=\"\(lang)\"")
    }

    var body: some View {
        if let page = Self.html(code: code, language: language) {
            WebPage(html: page)
        } else {
            ContentUnavailableView("nat.page.unavailable", systemImage: "exclamationmark.triangle")
        }
    }

    #if os(macOS)
    private typealias PlatformView = NSViewRepresentable
    #else
    private typealias PlatformView = UIViewRepresentable
    #endif

    private struct WebPage: PlatformView {
        let html: String

        private func webView() -> WKWebView {
            let config = WKWebViewConfiguration()
            config.websiteDataStore = .nonPersistent()
            let web = WKWebView(frame: .zero, configuration: config)
            web.allowsLinkPreview = false
            web.loadHTMLString(html, baseURL: nil)
            return web
        }

        #if os(macOS)
        func makeNSView(context: Context) -> WKWebView { webView() }
        func updateNSView(_ view: WKWebView, context: Context) {}
        #else
        func makeUIView(context: Context) -> WKWebView { webView() }
        func updateUIView(_ view: WKWebView, context: Context) {}
        #endif
    }
}
