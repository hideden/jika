import SwiftUI
import UniformTypeIdentifiers

@MainActor
extension SessionModel {
    func browserAllowed(for peer: String) -> Bool {
        registeredPeerFingerprints.contains(peer) &&
            terminalPerson(for: peer)?.devices.first(where: { $0.id == peer })?.browserAllowed == true
    }

    func setBrowserAllowed(_ allowed: Bool, for peer: String) {
        guard updateReceiverDevice(peer, change: { $0.browserAllowed = allowed }) else { return }
        NotificationCenter.default.post(name: .browserPermissionChanged, object: peer)
    }
}

struct MacBrowserPermissionControl: View {
    @ObservedObject var model: SessionModel
    let peer: String

    var body: some View {
        let note: LocalizedStringKey = model.browserAllowed(for: peer) ? "browser.level.enabled.hint" : "browser.level.off.hint"
        MacPermissionPicker(title: L("browser.title"), options: [(false, L("setting.off")), (true, L("setting.enabled"))],
                            selection: Binding(get: { model.browserAllowed(for: peer) },
                                               set: { model.setBrowserAllowed($0, for: peer) }))
        .help(note)
        .accessibilityHint(Text(note))
        .accessibilityIdentifier("receive.browser")
        .frame(width: MacServicePicker.width, alignment: .leading)
    }
}

@MainActor
final class MacBrowserAuthorities: ObservableObject {
    static let shared = MacBrowserAuthorities()
    private let key = "browser.distributed.roots.v1"
    private let defaults: UserDefaults
    @Published private(set) var items: [BrowserAuthority]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        items = BrowserAuthority.offered(defaults.array(forKey: key) as? [Data] ?? [])
    }

    func add(_ item: BrowserAuthority) -> LocalizedStringKey? {
        guard !items.contains(where: { $0.id == item.id }) else { return "browser.ca.duplicate" }
        guard items.count < 16, items.reduce(item.der.count, { $0 + $1.der.count }) <= BrowserAuthority.distributionLimit
        else { return "browser.ca.limit" }
        items.append(item)
        save()
        return nil
    }

    func remove(id: String) {
        items.removeAll { $0.id == id }
        save()
    }

    private func save() {
        defaults.set(items.map(\.der), forKey: key)
        NotificationCenter.default.post(name: .browserPermissionChanged, object: nil)
    }
}

@MainActor
struct MacBrowserAuthoritySettings: View {
    @ObservedObject private var store = MacBrowserAuthorities.shared
    @State private var importing = false
    @State private var pending: BrowserAuthority?
    @State private var failure: LocalizedStringKey?
    @State private var removing: BrowserAuthority?

    var body: some View {
        Section {
            ForEach(store.items) { item in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(verbatim: item.name).bold()
                        Spacer()
                        Button("action.delete", role: .destructive) { removing = item }
                    }
                    browserAuthorityFingerprint(item)
                }
            }
            Button("browser.ca.import", systemImage: "plus") { importing = true }
                .accessibilityIdentifier("browser.ca.import")
        } header: {
            Text("browser.ca.distribute")
        } footer: {
            Text("browser.ca.distribute.hint")
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.data]) { result in
            do {
                let url = try result.get()
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let file = try FileHandle(forReadingFrom: url)
                defer { try? file.close() }
                guard let data = try file.read(upToCount: BrowserAuthority.maximumBytes + 1),
                      let authority = BrowserAuthority(data) else { failure = "browser.ca.invalid"; return }
                pending = authority
            } catch { failure = "browser.ca.read" }
        }
        .sheet(item: $pending) { item in
            VStack(alignment: .leading, spacing: 16) {
                Text("browser.ca.share.confirm").font(.headline)
                Text(verbatim: item.name).bold()
                browserAuthorityFingerprint(item)
                Text("browser.ca.distribute.hint").fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("action.cancel") { pending = nil }.keyboardShortcut(.cancelAction)
                    Spacer()
                    Button("browser.ca.share") { pending = nil; failure = store.add(item) }
                        .buttonStyle(.borderedProminent)
                }
            }
            .padding(24)
            .frame(width: 460)
        }
        .alert("browser.ca.error", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("action.done") { failure = nil }
        } message: { if let failure { Text(failure) } }
        .alert("browser.ca.delete", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
               presenting: removing) { item in
            Button("action.delete", role: .destructive) { store.remove(id: item.id) }
            Button("action.cancel", role: .cancel) {}
        } message: { item in Text(verbatim: item.name) }
    }

}
