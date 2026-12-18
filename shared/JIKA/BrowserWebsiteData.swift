import Combine
import SwiftUI
import WebKit

enum BrowserUserAgent: String {
    case system, safari, mobileSafari

    var override: String? {
        // Safari-compatible profiles only change the UA, leaving WebKit's content mode alone.
        switch self {
        case .system: nil
        case .safari:
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"
        case .mobileSafari:
            "Mozilla/5.0 (iPhone; CPU iPhone OS 18_6 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Mobile/15E148 Safari/604.1"
        }
    }
}

@MainActor
final class BrowserPreferences: ObservableObject {
    static let shared = BrowserPreferences()
    private let defaults: UserDefaults
    private static let key = "browser.userAgent"

    @Published var userAgent: BrowserUserAgent {
        didSet { defaults.set(userAgent.rawValue, forKey: Self.key) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        userAgent = defaults.string(forKey: Self.key).flatMap(BrowserUserAgent.init(rawValue:)) ?? .system
    }

    func bindUserAgent(to view: WKWebView) -> AnyCancellable {
        $userAgent.sink { [weak view] agent in
            view?.customUserAgent = agent.override
        }
    }
}

enum BrowserWebsiteData {
    case cache, all

    @MainActor
    func clear(from store: WKWebsiteDataStore) async {
        let types: Set<String> = switch self {
        case .cache: [WKWebsiteDataTypeMemoryCache, WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeFetchCache]
        case .all: WKWebsiteDataStore.allWebsiteDataTypes()
        }
        // Get origins before removing their cookies or storage. A recently fetched
        // resource may still be awaiting its disk write when WebKit lists caches.
        let records = await store.dataRecords(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes())
        if !records.isEmpty {
            await store.removeData(ofTypes: types, for: records)
        }
        await store.removeData(ofTypes: types, modifiedSince: .distantPast)
    }
}

@MainActor
struct BrowserSettingsView: View {
    let authorities: BrowserAuthorities?
    let peerName: String?
    let clearData: (BrowserWebsiteData) async -> Void
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var preferences = BrowserPreferences.shared
    @State private var confirming = false
    @State private var clearing = false
    @State private var completion: LocalizedStringKey?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("browser.settings.user.agent", selection: $preferences.userAgent) {
                        Text("browser.settings.user.agent.system").tag(BrowserUserAgent.system)
                        Text(verbatim: "Safari").tag(BrowserUserAgent.safari)
                        Text(verbatim: "Mobile Safari").tag(BrowserUserAgent.mobileSafari)
                    }
                    .pickerStyle(.menu)
                    .accessibilityIdentifier("browser.settings.user.agent")
                } footer: {
                    Text("browser.settings.user.agent.hint")
                }
                if let authorities {
                    Section {
                        NavigationLink {
                            BrowserAuthoritySettings(store: authorities, peerName: peerName)
                        } label: {
                            Label("browser.ca.title", systemImage: "checkmark.shield")
                        }
                    }
                }
                Section {
                    Button("browser.settings.cache.clear", systemImage: "arrow.clockwise") { clear(.cache) }
                        .accessibilityIdentifier("browser.settings.cache")
                } footer: {
                    Text("browser.settings.cache.hint")
                }
                Section {
                    Button("browser.settings.data.clear", systemImage: "trash", role: .destructive) {
                        confirming = true
                    }
                    .accessibilityIdentifier("browser.settings.clearAll")
                } footer: {
                    Text("browser.settings.data.hint")
                }
            }
            .formStyle(.grouped)
            .disabled(clearing)
            .safeAreaInset(edge: .bottom) {
                if clearing {
                    ProgressView("browser.settings.clearing")
                        .padding(8)
                } else if let completion {
                    Label(completion, systemImage: "checkmark.circle")
                        .font(.callout)
                        .padding(8)
                        .accessibilityIdentifier("browser.settings.status")
                }
            }
            .navigationTitle("browser.settings.title")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("action.done") { dismiss() }
                        .accessibilityIdentifier("browser.settings.done")
                }
            }
            .alert("browser.settings.data.confirm", isPresented: $confirming) {
                Button("action.cancel", role: .cancel) {}
                Button("browser.settings.data.clear", role: .destructive) { clear(.all) }
            } message: {
                Text("browser.settings.data.confirmation.message")
            }
        }
        #if os(macOS)
        .frame(minWidth: 360, idealWidth: 480, minHeight: 400, idealHeight: 510)
        #else
        .presentationDetents([.medium, .large])
        #endif
    }

    private func clear(_ data: BrowserWebsiteData) {
        guard !clearing else { return }
        clearing = true
        completion = nil
        Task {
            await clearData(data)
            completion = data == .cache ? "browser.settings.cache.cleared" : "browser.settings.data.cleared"
            clearing = false
        }
    }
}

@MainActor
private struct BrowserAuthoritySettings: View {
    @ObservedObject var store: BrowserAuthorities
    let peerName: String?
    @State private var pending: BrowserAuthority?

    var body: some View {
        Form {
            Section {
                if let peerName { LabeledContent("browser.ca.peer") { Text(verbatim: peerName) } }
                if store.items.isEmpty { Text("browser.ca.empty").foregroundStyle(.secondary) }
            } footer: {
                Text("browser.ca.scope")
            }
            ForEach(store.items) { item in
                Section {
                    Toggle(isOn: Binding(get: { item.enabled }, set: { enabled in
                        if enabled { pending = item }
                        else { store.setEnabled(false, id: item.id) }
                    })) {
                        Text(verbatim: item.name)
                    }
                    browserAuthorityFingerprint(item)
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("browser.ca.title")
        .sheet(item: $pending) { item in
            VStack(alignment: .leading, spacing: 16) {
                Text("browser.ca.confirm").font(.headline)
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if let peerName { LabeledContent("browser.ca.peer") { Text(verbatim: peerName) } }
                        Text(verbatim: item.name).bold()
                        browserAuthorityFingerprint(item)
                        Text("browser.ca.warning")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack {
                    Button("action.cancel") { pending = nil }.keyboardShortcut(.cancelAction)
                    Spacer()
                    Button("browser.ca.trust") { store.setEnabled(true, id: item.id); pending = nil }
                        .buttonStyle(.borderedProminent)
                }
            }
            .padding(24)
            #if os(macOS)
            .frame(width: 460, height: 380)
            #endif
        }
        .onChange(of: store.items.map(\.id)) { _, ids in
            if let pending, !ids.contains(pending.id) { self.pending = nil }
        }
    }
}

@MainActor
func browserAuthorityFingerprint(_ item: BrowserAuthority) -> some View {
    VStack(alignment: .leading, spacing: 4) {
        Text("browser.certificate.fingerprint").foregroundStyle(.secondary)
        Text(verbatim: item.id).monospaced().textSelection(.enabled)
    }
    .font(.caption)
}
