import SwiftUI

@MainActor
struct SignalingSettings: View {
    @ObservedObject var model: SessionModel
    var showsPrivacy = false
    @State private var adding = false
    @State private var removing: SignalingDestination?
    @State private var problem: String?

    private var destinations: [SignalingDestination] {
        model.signalBook.destinations.values.sorted { $0.card.fingerprint < $1.card.fingerprint }
    }

    var body: some View {
        ExchangeServerSelector(model: model, showsPrivacy: showsPrivacy)
        if model.signalSettingsError == nil {
            #if os(macOS)
            if model.role == .mac { SignalHostSettings(model: model) }
            #endif
            HandshakeSettings(model: model)
            if !model.registeredPeerFingerprints.isEmpty,
               model.signalBook.displayedChoice != .jika || destinations.contains(where: { $0.invitationOverride == true }) {
                destinationSettings
            }
        }
    }

    private var destinationSettings: some View {
        Section {
            ForEach(destinations, id: \.registration) { entry in
                HStack(spacing: 12) {
                    Image(systemName: "desktopcomputer").foregroundStyle(JIKAStyle.accentText)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: model.signalDeviceName(entry.card.fingerprint))
                        if entry.invitationOverride == true {
                            Text("signal.server.per.mac").font(.caption).foregroundStyle(.secondary)
                        } else if model.signalBook.activeCard(for: entry.card.fingerprint) == nil {
                            Text("signal.server.inactive").font(.caption).foregroundStyle(.secondary)
                        }
                        Text(verbatim: entry.card.serverName)
                            .font(.caption.monospaced()).foregroundStyle(.secondary)
                            .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            .accessibilityLabel(Text(verbatim: entry.card.endpoint.absoluteString))
                    }
                    Spacer(minLength: 0)
                    Button(role: .destructive) { removing = entry } label: {
                        Label("action.remove", systemImage: "minus.circle").labelStyle(.iconOnly)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("settings.signal.remove")
                }
            }
            if model.signalBook.displayedChoice != .jika {
                Button { adding = true } label: { Label("signal.add", systemImage: "plus.circle") }
                    .disabled(model.signalBook.selection == .custom && model.signalBook.enrollmentEndpoint == nil)
                    .accessibilityIdentifier("settings.signal.add")
                    .sheet(isPresented: $adding) { SignalDestinationEditor(model: model) }
            }
            if let error = problem {
                Text(verbatim: error).font(.callout).foregroundStyle(JIKAStyle.danger)
            }
        } header: {
            Text("signal.destinations")
        } footer: {
            Text("signal.destinations.hint")
        }
        .confirmationDialog("signal.remove.title", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), titleVisibility: .visible, presenting: removing) { item in
            Button("action.remove", role: .destructive) {
                do { try model.removeSignalDestination(item.card.fingerprint) }
                catch { problem = error.localizedDescription }
            }
            Button("action.cancel", role: .cancel) {}
        } message: { item in
            Text(verbatim: model.signalDeviceName(item.card.fingerprint) + "\n" + item.card.endpoint.absoluteString
                 + (model.signalBook.usesOfficial ? "\n" + L("signal.remove.default") : ""))
        }
    }
}

/// Server choice is shared by both the settings screen and first pairing.
/// Picking Custom immediately disables JIKA, before a URL is entered.
@MainActor
struct ExchangeServerSelector: View {
    @ObservedObject var model: SessionModel
    @Environment(\.locale) private var locale
    @State var showsPrivacy = false
    @State private var problem: String?

    var body: some View {
        Section {
            if let failure = model.signalSettingsError {
                Text(verbatim: failure).foregroundStyle(JIKAStyle.danger)
            } else {
                choice(.jika, "signal.official.name")
                choice(.custom, "signal.server.custom")
                if model.signalBook.displayedChoice == .custom {
                    CustomExchangeServerFields(model: model)
                        .id(model.signalBook.customEndpoint)
                } else {
                    if model.signalBook.usesOfficial {
                        DisclosureGroup("signal.privacy.title", isExpanded: $showsPrivacy) {
                            VStack(alignment: .leading, spacing: 10) {
                                Text("signal.privacy.payload")
                                Text("signal.privacy.metadata")
                                Text("signal.privacy.retention")
                                Link("signal.privacy.policy", destination: JIKALinks.signalPrivacy(for: locale))
                                Text(verbatim: SignalingServer.official.absoluteString)
                                    .font(.caption.monospaced()).textSelection(.enabled)
                            }
                            .font(.callout).fixedSize(horizontal: false, vertical: true)
                        }
                        .clickableHeader()
                        .accessibilityIdentifier("settings.signal.privacy")
                    }
                    if model.signalBook.displayedChoice == nil {
                        HandshakeEndpointRow(url: model.signalBook.enrollmentEndpoint, editable: false)
                    }
                }
                if let problem { Text(verbatim: problem).foregroundStyle(JIKAStyle.danger) }
            }
        } header: {
            Text("signal.settings.title")
        } footer: {
            if model.signalSettingsError == nil {
                switch model.signalBook.displayedChoice {
                case .jika: Text("signal.official.summary")
                case .custom: Text("signal.custom.only")
                case nil: Text("signal.previous.settings")
                }
                let cloud = model.isConnectionRouteEnabled(.icloud)
                let push = model.isConnectionRouteEnabled(.apns)
                if cloud != push {
                    Text(cloud ? "signal.fallback.cloud.hint" : "signal.fallback.push.hint")
                }
            }
        }
    }

    private func choice(_ choice: ExchangeServerChoice, _ title: LocalizedStringKey) -> some View {
        let selected = model.signalBook.displayedChoice == choice
        return Button {
            guard !selected else { return }
            do {
                try model.selectExchangeServer(choice)
                showsPrivacy = false
                problem = nil
            } catch { problem = error.localizedDescription }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selected ? JIKAStyle.accentText : JIKAStyle.muted)
                    .accessibilityHidden(true)
                Text(title).foregroundStyle(.primary)
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(choice == .jika ? "settings.signal.official" : "settings.signal.custom")
    }
}

@MainActor
private struct CustomExchangeServerFields: View {
    @ObservedObject var model: SessionModel
    @State private var address: String
    @State private var pass: String
    @State private var room: String?
    @State private var problem: String?

    init(model: SessionModel) {
        self.model = model
        let url = model.signalBook.customEndpoint
        _address = State(initialValue: url?.absoluteString ?? "")
        _pass = State(initialValue: model.signalBook.host?.endpoint == url ? model.signalBook.host?.pass ?? "" : "")
    }

    private func endpoint() throws -> URL {
        let url = try SignalingServer.endpoint(address)
        guard url != SignalingServer.official else { throw SignalingProblem.address }
        return url
    }

    private var saved: Bool {
        guard let value = try? endpoint(), model.signalBook.enrollmentEndpoint == value else { return false }
        if model.role == .mac {
            return model.signalBook.host?.endpoint == value && (model.signalBook.host?.pass ?? "") == pass
        }
        return true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("signal.server.address").font(.caption).foregroundStyle(.secondary)
            TextField("signal.server.address", text: $address, prompt: Text(verbatim: "server.example.org"), axis: .vertical)
                .labelsHidden().autocorrectionDisabled().lineLimit(1...6)
                .font(.callout.monospaced())
                #if os(iOS)
                .textInputAutocapitalization(.never).keyboardType(.URL)
                #else
                .textFieldStyle(.roundedBorder)
                #endif
                .accessibilityIdentifier("settings.signal.address")
                .onChange(of: address) { _, _ in
                    // The host pass authorizes one room on one server only.
                    problem = nil
                    room = nil
                    pass = ""
                }
        }
        #if os(macOS)
        if model.role == .mac {
            SecureField("signal.host.pass", text: $pass)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("settings.signal.pass")
                .onChange(of: pass) { _, _ in problem = nil }
            if let room {
                Text(verbatim: room).font(.caption.monospaced()).textSelection(.enabled)
                CopyButton(title: L("signal.copy.room"), value: room)
            } else {
                Button("signal.generate.room") {
                    do { room = try model.signalHostCard(for: endpoint()).card.room; problem = nil }
                    catch { problem = error.localizedDescription }
                }
                .disabled(address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityIdentifier("settings.signal.publicKey")
            }
            Text("signal.custom.hint").font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        #endif
        if let problem {
            Text(verbatim: problem).font(.callout).foregroundStyle(JIKAStyle.danger)
                .fixedSize(horizontal: false, vertical: true)
        }
        if saved {
            Label("signal.server.saved", systemImage: "checkmark")
                .font(.callout).foregroundStyle(.secondary)
        } else {
            Button("signal.server.save") {
                do {
                    let url = try endpoint()
                    try model.saveCustomExchangeServer(url, pass: pass)
                    problem = nil
                } catch { problem = error.localizedDescription }
            }
            .disabled(address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .accessibilityIdentifier("settings.signal.saveServer")
        }
    }
}

private extension SignalingCard {
    var serverName: String {
        guard let host = endpoint.host else { return endpoint.absoluteString }
        return host + (endpoint.port.map { ":\($0)" } ?? "")
    }
}

private extension SessionModel {
    func signalDeviceName(_ fingerprint: String) -> String {
        personalDevices.first { $0.id == fingerprint }?.name ?? rememberedDisplayName(for: fingerprint)
            ?? "Mac \(fingerprint.suffix(6))"
    }
}

@MainActor
private struct SignalDestinationEditor: View {
    @ObservedObject var model: SessionModel
    @Environment(\.dismiss) private var dismiss
    @State private var code = ""
    @State private var pass = ""
    @State private var scanning = false
    @State private var card: SignalingCard?
    @State private var problem: String?

    var body: some View {
        NavigationStack {
            Form {
                if let card {
                    Section {
                        LabeledContent("signal.peer", value: model.signalDeviceName(card.fingerprint))
                        Text(verbatim: groupedFingerprint(card.fingerprint))
                            .font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                        LabeledContent("signal.server.label", value: L("signal.server.custom"))
                        Text(verbatim: card.endpoint.absoluteString)
                            .font(.callout.monospaced()).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("settings.signal.preview")
                        SecureField("signal.pass", text: $pass)
                            .autocorrectionDisabled().accessibilityIdentifier("settings.signal.pass")
                    } footer: { Text("signal.confirm.hint") }
                    if model.signalBook.destinations[card.fingerprint] != nil {
                        Text("signal.replace.hint").font(.callout).foregroundStyle(.secondary)
                    }
                    Button("signal.change.code") { self.card = nil; problem = nil; code = ""; pass = "" }
                } else {
                    Section {
                        if scanning {
                            SignalQRReader(kind: .signalServer, cameraHeight: 245, instruction: "") { value, _ in
                                scanning = false
                                code = value
                                verify()
                            }
                            Button("signal.use.code") { scanning = false }
                        } else {
                            Button { scanning = true; problem = nil } label: {
                                Label("qr.scan.action", systemImage: "qrcode.viewfinder")
                            }
                            .accessibilityIdentifier("settings.signal.scan")
                            TokenInput(title: L("signal.code"), text: $code, identifier: "settings.signal.code")
                            Button("signal.review") { verify() }
                                .disabled(code.isEmpty).accessibilityIdentifier("settings.signal.review")
                        }
                    } footer: { Text("signal.import.hint") }
                }
                if let problem {
                    Text(verbatim: problem).font(.callout).foregroundStyle(JIKAStyle.danger)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .formStyle(.grouped)
            .navigationTitle("signal.add")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("action.cancel") { dismiss() } }
                if card != nil {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("action.save") {
                            do {
                                try model.saveSignalDestination(code: code, pass: pass)
                                dismiss()
                            } catch { problem = error.localizedDescription }
                        }
                        .accessibilityIdentifier("settings.signal.save")
                    }
                }
            }
        }
        #if os(macOS)
        .frame(width: 484, height: 460)
        #endif
    }

    private func verify() {
        do {
            let preview = try model.previewSignalCard(code)
            card = preview
            pass = ""
            problem = nil
        } catch { problem = error.localizedDescription }
    }
}
