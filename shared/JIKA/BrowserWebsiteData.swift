import SwiftUI
import WebKit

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
    let clearData: (BrowserWebsiteData) async -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var confirming = false
    @State private var clearing = false
    @State private var completion: LocalizedStringKey?

    var body: some View {
        NavigationStack {
            Form {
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
        .frame(minWidth: 360, idealWidth: 440, minHeight: 260, idealHeight: 300)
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
