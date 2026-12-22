import SwiftUI

@MainActor
struct MacTURNSettings: View {
    let store: MacTURNStore
    @State private var enabled = false
    @State private var saved = false
    @State private var editor: TURNSettingsDraft?
    @State private var removing = false
    @State private var error: String?

    var body: some View {
        Section {
            Toggle("turn.enable", isOn: Binding(get: { enabled }, set: { toggle($0) }))
                .accessibilityIdentifier("mac.settings.turn.enabled")
            if saved {
                HStack {
                    Button("turn.edit") { edit() }
                        .accessibilityIdentifier("mac.settings.turn.edit")
                    Spacer()
                    Button("action.delete", role: .destructive) { removing = true }
                        .confirmationDialog("turn.remove", isPresented: $removing) {
                            Button("action.delete", role: .destructive) {
                                do {
                                    try store.save(nil, enabled: false)
                                    refresh()
                                } catch { self.error = L("turn.error.storage") }
                            }
                        }
                }
            }
            if let error { Text(error).font(.callout).foregroundStyle(JIKAStyle.danger) }
        } header: {
            Text("turn.title")
        } footer: {
            Text("turn.hint")
        }
        .onAppear { refresh() }
        .sheet(item: $editor) { draft in
            MacTURNEditor(draft: draft, enablesOnSave: !saved) { configuration in
                try store.save(configuration, enabled: !saved || enabled)
                refresh()
            }
        }
    }

    private func refresh() {
        enabled = store.enabled
        saved = store.revision != nil
        error = nil
    }

    private func toggle(_ value: Bool) {
        if !value {
            store.disable()
            refresh()
        } else if saved {
            do {
                guard let configuration = try store.load() else { throw TURNError.unavailable }
                try store.save(configuration, enabled: true)
                refresh()
            } catch { self.error = L("turn.error.storage") }
        } else {
            edit()
        }
    }

    private func edit() {
        do {
            editor = TURNSettingsDraft(configuration: try store.load())
        } catch { self.error = L("turn.error.storage") }
    }
}

struct TURNSettingsDraft: Identifiable, Equatable {
    enum Provider { case cloudflare, custom }
    enum Authentication { case sharedSecret, fixed }

    let id = UUID()
    var provider = Provider.cloudflare
    var authentication = Authentication.sharedSecret
    var keyID = ""
    var token = ""
    var addresses = ""
    var secret = ""
    var username = ""
    var password = ""

    init(configuration: MacTURNConfiguration?) {
        switch configuration {
        case nil: break
        case .cloudflare(let keyID, let secret):
            self.keyID = keyID
            token = secret
        case .sharedSecret(let urls, let secret):
            provider = .custom
            addresses = urls.joined(separator: "\n")
            self.secret = secret
        case .fixed(let server):
            provider = .custom
            authentication = .fixed
            addresses = server.urls.joined(separator: "\n")
            username = server.username
            password = server.credential
        }
    }

    func configuration() throws -> MacTURNConfiguration {
        let configuration: MacTURNConfiguration
        if provider == .cloudflare {
            configuration = .cloudflare(keyID: keyID.trimmingCharacters(in: .whitespacesAndNewlines),
                                        secret: token.trimmingCharacters(in: .whitespacesAndNewlines))
        } else {
            let urls = addresses.split { $0.isWhitespace || $0 == "," }.map(String.init)
            if authentication == .sharedSecret {
                configuration = .sharedSecret(urls: urls, secret: secret)
            } else {
                configuration = .fixed(TURNServer(urls: urls, username: username, credential: password))
            }
        }
        try configuration.validate()
        return configuration
    }
}

@MainActor
struct MacTURNEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var draft: TURNSettingsDraft
    var enablesOnSave = false
    let save: (MacTURNConfiguration) throws -> Void
    @State private var error: String?

    var body: some View {
        VStack(spacing: 0) {
            Text("turn.title").font(.headline).padding(.top, 20).padding(.bottom, 4)
            Form {
                Section {
                    Picker("turn.provider", selection: $draft.provider) {
                        Text(verbatim: "Cloudflare").tag(TURNSettingsDraft.Provider.cloudflare)
                        Text("turn.custom").tag(TURNSettingsDraft.Provider.custom)
                    }
                    .accessibilityIdentifier("mac.settings.turn.provider")
                    if draft.provider == .cloudflare {
                        TextField("turn.key.id", text: $draft.keyID)
                        SecureField("turn.key.token", text: $draft.token)
                        HStack {
                            Link("turn.dashboard", destination: URL(string: "https://dash.cloudflare.com/?to=/:account/realtime/turn")!)
                            Spacer()
                            Link("turn.pricing", destination: URL(string: "https://developers.cloudflare.com/realtime/sfu/platform/pricing/")!)
                        }
                    } else {
                        TextField("turn.urls", text: $draft.addresses,
                                  prompt: Text(verbatim: "turn:example.org:3478"), axis: .vertical)
                            .lineLimit(2...4)
                            .accessibilityIdentifier("mac.settings.turn.urls")
                        Text("turn.urls.hint").font(.caption).foregroundStyle(.secondary)
                        Picker("turn.authentication", selection: $draft.authentication) {
                            Text("turn.shared").tag(TURNSettingsDraft.Authentication.sharedSecret)
                            Text("turn.fixed").tag(TURNSettingsDraft.Authentication.fixed)
                        }
                        if draft.authentication == .sharedSecret {
                            SecureField("turn.shared", text: $draft.secret)
                        } else {
                            TextField("turn.username", text: $draft.username)
                            SecureField("turn.password", text: $draft.password)
                        }
                    }
                } footer: {
                    if draft.provider == .cloudflare {
                        Text("turn.cloudflare.hint")
                    } else if draft.authentication == .sharedSecret {
                        Text("turn.shared.hint")
                    } else {
                        Text("turn.fixed.hint")
                    }
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .autocorrectionDisabled()
            Divider()
            HStack {
                if let error {
                    Text(error).font(.callout).foregroundStyle(JIKAStyle.danger)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Button("action.cancel") { dismiss() }.keyboardShortcut(.cancelAction).fixedSize()
                Button {
                    do {
                        try save(draft.configuration())
                        dismiss()
                    } catch { self.error = (error as? TURNError)?.localizedDescription ?? L("turn.error.storage") }
                } label: {
                    if enablesOnSave { Text("turn.save.enable") } else { Text("action.save") }
                }
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("mac.settings.turn.save")
                .fixedSize()
            }
            .padding()
        }
        .frame(width: 520, height: 452)
        .background(JIKAStyle.canvas)
        .tint(JIKAStyle.accent)
        .onChange(of: draft) { _, _ in error = nil }
    }
}
