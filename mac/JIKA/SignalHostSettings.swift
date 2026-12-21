import SwiftUI

struct SignalHostSettings: View {
    @ObservedObject var model: SessionModel
    @State private var sharing = false
    @State private var inviting = false
    @State private var error: String?

    var body: some View {
        Section {
            if let host = model.signalBook.receiver {
                HStack(alignment: .firstTextBaseline) {
                    Image(systemName: model.signalStatus == .listening ? "checkmark.circle.fill" : "server.rack")
                        .foregroundStyle(model.signalStatus == .listening ? JIKAStyle.accentText : JIKAStyle.muted)
                    VStack(alignment: .leading, spacing: 5) {
                        status.accessibilityIdentifier("settings.signal.status")
                        Text(verbatim: host.endpoint.absoluteString)
                            .font(.caption.monospaced()).foregroundStyle(.secondary)
                            .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    if case .failed = model.signalStatus {
                        Button("signal.retry") { model.refreshSignalReception(force: true) }
                    } else if model.signalStatus == .partial {
                        Button("signal.retry") { model.refreshSignalReception(force: true) }
                    }
                }
                Button { inviting = true } label: {
                    Label("handshake.invite", systemImage: "person.badge.plus")
                }
                .frame(minHeight: 32)
                .disabled(!model.canRegisterByHandshake)
                .accessibilityIdentifier("handshake.invite")
                .sheet(isPresented: $inviting) { HandshakeSheet(model: model, hosting: true, autoIssue: true) }
                if host.endpoint != SignalingServer.official {
                    shareButton
                        .frame(minHeight: 32)
                        .sheet(isPresented: $sharing) { SignalHostCardView(model: model, endpoint: host.endpoint) }
                }
                Button("signal.stop") { setListening(false) }
                    .frame(minHeight: 32)
                    .accessibilityIdentifier("settings.signal.stop")
            } else if model.signalBook.configuredReceiver != nil {
                Button { setListening(true) } label: {
                    Label("signal.start", systemImage: "antenna.radiowaves.left.and.right")
                }
                .disabled(model.signalSettingsError != nil)
                .accessibilityIdentifier("settings.signal.host")
            } else {
                Text("handshake.listen.first").foregroundStyle(.secondary)
            }
            if let error { Text(verbatim: error).foregroundStyle(JIKAStyle.danger).font(.callout) }
        } header: {
            Text("signal.listen.title")
        } footer: {
            if let host = model.signalBook.receiver {
                Text(host.endpoint == SignalingServer.official ? "signal.listen.auto" : "signal.listen.hint")
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var shareButton: some View {
        Button { sharing = true } label: { Label("signal.show.code", systemImage: "qrcode") }
            .accessibilityIdentifier("settings.signal.show")
    }

    private func setListening(_ enabled: Bool) {
        do { try model.setExchangeListening(enabled); error = nil }
        catch { self.error = error.localizedDescription }
    }

    @ViewBuilder private var status: some View {
        switch model.signalStatus {
        case .off, .connecting: Text("signal.status.starting")
        case .listening: Text("signal.status.listening")
        case .noPeers: Text("signal.status.empty")
        case .retrying: Text("signal.status.retrying")
        case .partial: Text("signal.status.partial")
        case .failed(let reason): Text(verbatim: reason.localizedDescription)
                .foregroundStyle(JIKAStyle.danger).fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct SignalHostCardView: View {
    @ObservedObject var model: SessionModel
    let endpoint: URL
    @Environment(\.dismiss) private var dismiss
    @State private var code = ""
    @State private var problem: String?

    var body: some View {
        VStack(spacing: 14) {
            Text("signal.show.code").font(.headline)
            Text(verbatim: endpoint.absoluteString).font(.caption.monospaced()).textSelection(.enabled)
            if !code.isEmpty {
                SignalQRDisplay(token: code, kind: .signalServer).frame(width: 304, height: 304)
                Text("signal.share.hint").foregroundStyle(.secondary).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let problem { Text(verbatim: problem).foregroundStyle(JIKAStyle.danger) }
            HStack {
                CopyButton(title: L("exchange.copy.code"), value: code)
                Spacer()
                Button("action.done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(22).frame(width: 450)
        .task {
            do { code = try model.signalHostCard(for: endpoint).code }
            catch { problem = error.localizedDescription }
        }
    }
}
