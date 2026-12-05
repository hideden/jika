import SwiftUI

@MainActor
struct PushRegistrationForm: View {
    @ObservedObject var model: SessionModel
    let cameraHeight: CGFloat
    let didRegister: () -> Void
    @State private var method: KeyRegistrationMethod = .qr
    @State private var code = ""
    @State private var typingCode = false
    @State private var submission: Submission?
    @State private var failure: String?

    init(model: SessionModel, cameraHeight: CGFloat, initialMethod: KeyRegistrationMethod? = nil,
         didRegister: @escaping () -> Void) {
        self.model = model
        self.cameraHeight = cameraHeight
        self.didRegister = didRegister
        _method = State(initialValue: initialMethod ?? .qr)
        _typingCode = State(initialValue: initialMethod == .code)
    }

    private struct Submission: Equatable {
        let method: KeyRegistrationMethod
        let token: String
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if model.registrationFingerprintCheck != nil, submission?.method == .code {
                RegistrationFingerprintConfirmation(model: model, onCancel: resetForm)
            } else if let error = failure {
                DeviceConnectionDiagram(localName: DeviceConnectionDiagram.localDeviceLabel, peerName: L("device.remote.mac"), state: .failed)
                Text("pairing.mac.failed").font(.headline).foregroundStyle(JIKAStyle.ink)
                DisclosureGroup("error.details") {
                    Text(verbatim: error).font(.callout).foregroundStyle(JIKAStyle.muted).textSelection(.enabled)
                }
                Button(method == .qr ? L("qr.scan.again") : L("exchange.code.paste.again")) {
                    model.cancelKeyRegistration()
                    resetForm()
                }
                .buttonStyle(JIKAPrimaryButtonStyle())
            } else if submission != nil {
                DeviceConnectionDiagram(localName: DeviceConnectionDiagram.localDeviceLabel, peerName: L("device.remote.mac"), state: .waiting)
                BusyRow(text: L("pairing.mac.in.progress"))
            } else {
                RegistrationMethodPicker(qrTitle: L("qr.scan.action"), selected: method) { method = $0 }
                if method == .qr {
                    SignalQRReader(kind: .keyRegistration, cameraHeight: cameraHeight, instruction: "") { value, _ in
                        submission = Submission(method: .qr, token: value)
                    }
                    ExchangeInstructions(steps: [
                        L("pairing.open.remote.app.hint"),
                        L("pairing.show.qr.hint"),
                        L("qr.scan.on.this.device")
                    ])
                } else {
                    InvitationPastePanel(title: L("invitation.code.paste"), guidance: L("exchange.mac.paste.to.verify"),
                                         identifier: "registration.code.paste") { submitCode($0) }
                    Button { typingCode.toggle() } label: {
                        Label("exchange.code.enter", systemImage: typingCode ? "chevron.down" : "chevron.forward")
                            .font(.callout.weight(.semibold))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 8).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityValue(typingCode ? L("disclosure.expanded") : L("disclosure.collapsed.label"))
                    .accessibilityIdentifier("registration.code.manual")
                    if typingCode {
                        TokenInput(title: L("invitation.code.title"), text: $code, showsPasteButton: false)
                        Button("pairing.code.verify") { submitCode(code) }
                            .buttonStyle(JIKASecondaryButtonStyle())
                            .disabled(code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            .accessibilityIdentifier("registration.code.submit")
                    }
                }
            }
        }
        .foregroundStyle(JIKAStyle.ink)
        .task(id: submission) {
            guard let submission else { return }
            let registered: Bool
            switch submission.method {
            case .qr: registered = await model.joinMacRegistrationQR(submission.token)
            case .code: registered = await model.joinMacRegistrationCode(submission.token)
            }
            guard !Task.isCancelled, self.submission == submission else { return }
            if registered {
                didRegister()
            } else {
                failure = model.registrationError ?? model.identityError ?? L("pairing.incomplete")
            }
        }
    }

    private func submitCode(_ value: String) {
        let token = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty, submission == nil else { return }
        submission = Submission(method: .code, token: token)
    }

    private func resetForm() {
        failure = nil
        submission = nil
        code = ""
        typingCode = false
    }
}
