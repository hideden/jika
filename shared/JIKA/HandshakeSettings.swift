import SwiftUI

/// Pairing always starts with a signed invitation.
struct HandshakeSettings: View {
    @ObservedObject var model: SessionModel
    @State private var joining = false

    var body: some View {
        Section {
            Button { joining = true } label: {
                Label("handshake.join", systemImage: "qrcode.viewfinder")
            }
            .disabled(!model.canUseRegistrationInvite)
            .accessibilityIdentifier("handshake.register")
            .sheet(isPresented: $joining, onDismiss: model.cancelKeyRegistration) { HandshakeSheet(model: model, hosting: false) }
        } header: {
            Text("handshake.add.mac")
        } footer: {
            Text("handshake.server.hint")
        }
    }
}

struct HandshakeEndpointRow: View {
    let url: URL?
    var editable = true

    var body: some View {
        HStack {
            ViewThatFits(in: .horizontal) {
                HStack {
                    Text("handshake.server").fixedSize()
                    Spacer(minLength: 8)
                    endpoint.fixedSize()
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("handshake.server")
                    endpoint.font(.callout)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if editable { Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary) }
        }
        .contentShape(Rectangle())
    }

    private var endpoint: some View {
        Group {
            if let url {
                if url == SignalingServer.official { Text("signal.official.name") }
                else { Text(verbatim: (url.host ?? "") + (url.port.map { ":\($0)" } ?? "")) }
            } else { Text("handshake.unset") }
        }
        .foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
    }
}

struct HandshakeServerEditor: View {
    @ObservedObject var model: SessionModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form { ExchangeServerSelector(model: model) }
                .formStyle(.grouped)
                .navigationTitle("signal.server.label")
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
        .frame(width: 500, height: 480)
        #endif
    }
}

/// Settings and Home open the same QR / invitation-code forms.
struct HandshakeSheet: View {
    @ObservedObject var model: SessionModel
    let hosting: Bool
    var autoIssue = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        #if os(macOS)
        if hosting {
            MacDeviceRegistrationSheet(model: model, initialMethod: autoIssue ? .qr : nil)
        } else {
            MacOutgoingRegistrationSheet(model: model, initialMethod: .code) { dismiss() }
        }
        #else
        PhonePushRegistration(model: model, initialMethod: .code)
        #endif
    }
}

struct HandshakeProgress: View {
    @ObservedObject var registration: HandshakeRegistration
    let restart: () -> Void
    let done: () -> Void
    var usePushOnly: (() -> Void)?

    var body: some View {
        let check = registration.fingerprintCheck
        VStack(spacing: 14) {
            if check == nil {
                Text(verbatim: registration.server.endpoint.absoluteString)
                    .font(.caption.monospaced()).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            switch registration.state {
            case .connecting:
                ProgressView("handshake.connecting")
                if let usePushOnly { Button("registration.new.push.only", action: usePushOnly) }
            case .inviting:
                // The host renders the same invitation as either a QR or text.
                EmptyView()
            case .comparing, .approved:
                if let check {
                    RegistrationFingerprintPanel(code: check.code, localFingerprint: check.local, peerFingerprint: check.peer,
                                                 hosting: registration.hosting, deadline: registration.invitation.expires,
                                                 approved: registration.state == .approved,
                                                 exchange: .init(endpoint: registration.server.endpoint,
                                                                 setsUpPush: registration.setsUpPush),
                                                 confirm: registration.confirm, cancel: registration.cancel)
                } else {
                    Text("handshake.error.invalid").foregroundStyle(JIKAStyle.danger)
                }
            case .saving, .handedToPush: ProgressView("pairing.device.in.progress")
            case .complete:
                Label("pairing.device.registered", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(JIKAStyle.accentText).accessibilityIdentifier("handshake.complete")
                Text(registration.hosting ? L("handshake.complete.host") : L("handshake.complete.caller"))
                    .fixedSize(horizontal: false, vertical: true)
                Button("action.done", action: done).buttonStyle(JIKAPrimaryButtonStyle())
            case .failed(let cause):
                Text(verbatim: cause).foregroundStyle(JIKAStyle.danger).fixedSize(horizontal: false, vertical: true)
                Button(registration.hosting ? L("handshake.reissue") : L("handshake.retry"), action: restart)
                if let usePushOnly { Button("registration.new.push.only", action: usePushOnly) }
            }
        }
    }
}
