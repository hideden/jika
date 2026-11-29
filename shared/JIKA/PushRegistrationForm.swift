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

    private struct Submission: Equatable {
        let method: KeyRegistrationMethod
        let token: String
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if model.registrationFingerprintCheck != nil, submission?.method == .code {
                RegistrationFingerprintConfirmation(model: model, onCancel: resetForm)
            } else if let error = failure {
                DeviceConnectionDiagram(localName: DeviceConnectionDiagram.localDeviceLabel, peerName: L("相手の Mac"), state: .failed)
                Text("Mac を登録できませんでした").font(.headline).foregroundStyle(JIKAStyle.ink)
                DisclosureGroup("エラーの詳細") {
                    Text(verbatim: error).font(.callout).foregroundStyle(JIKAStyle.muted).textSelection(.enabled)
                }
                Button(method == .qr ? L("読み取り直す") : L("コードを貼り付け直す")) {
                    model.cancelKeyRegistration()
                    resetForm()
                }
                .buttonStyle(JIKAPrimaryButtonStyle())
            } else if submission != nil {
                DeviceConnectionDiagram(localName: DeviceConnectionDiagram.localDeviceLabel, peerName: L("相手の Mac"), state: .waiting)
                BusyRow(text: L("Mac を登録中…"))
            } else {
                RegistrationMethodPicker(qrTitle: L("QR を読み取る"), selected: method) { method = $0 }
                if method == .qr {
                    SignalQRReader(kind: .keyRegistration, cameraHeight: cameraHeight, instruction: "") { value, _ in
                        submission = Submission(method: .qr, token: value)
                    }
                    ExchangeInstructions(steps: [
                        L("相手の Mac で JIKA を開く"),
                        L("「デバイスを追加」で QR を表示"),
                        L("この端末で QR を読み取る")
                    ])
                } else {
                    InvitationPastePanel(title: L("招待コードを貼り付け"), guidance: L("Mac から届いたコードを貼り付けると、照合に進みます。"),
                                         identifier: "registration.code.paste") { submitCode($0) }
                    Button { typingCode.toggle() } label: {
                        Label("コードを入力する", systemImage: typingCode ? "chevron.down" : "chevron.forward")
                            .font(.callout.weight(.semibold))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 8).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityValue(typingCode ? L("展開中") : L("折りたたみ"))
                    .accessibilityIdentifier("registration.code.manual")
                    if typingCode {
                        TokenInput(title: L("招待コード"), text: $code, showsPasteButton: false)
                        Button("照合に進む") { submitCode(code) }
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
                failure = model.registrationError ?? model.identityError ?? L("登録が完了しませんでした。")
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
