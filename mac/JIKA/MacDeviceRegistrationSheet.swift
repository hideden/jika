import AppKit
import SwiftUI

@MainActor
struct MacDeviceRegistrationSheet: View {
    @ObservedObject var model: SessionModel
    @Environment(\.dismiss) private var dismiss
    @State private var method: KeyRegistrationMethod?
    @State private var needsInvitation = false

    private var canIssue: Bool {
        method != nil && needsInvitation && model.canSetUpPush &&
            model.pushDeviceTokenAvailable && model.identityError == nil
    }

    private var qrSide: CGFloat {
        guard let screen = NSApp.keyWindow?.screen ?? NSApp.mainWindow?.screen ?? NSScreen.main else {
            return SignalQRDisplay.maximumSide
        }
        // Leave room for the instructions, sheet chrome and macOS menu bar/Dock.
        let available = screen.visibleFrame.size
        return max(160, min(SignalQRDisplay.maximumSide, available.width - 300, available.height - 195))
    }

    private var sheetWidth: CGFloat {
        guard let method else { return 400 }
        if method == .qr, model.pushPairingQR != nil, !model.registrationComplete,
           model.registrationFingerprintCheck == nil, !model.registrationBusy, model.registrationError == nil {
            return qrSide + 260
        }
        return 508
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                if method != nil {
                    Button {
                        method = nil
                        needsInvitation = false
                        model.cancelKeyRegistration()
                    } label: {
                        Image(systemName: "chevron.backward")
                    }
                    .accessibilityLabel("登録方法に戻る")
                }
                ConnectionGlyph(systemName: method == .code ? "doc.on.clipboard" : "qrcode", tint: JIKAStyle.accent)
                Text("デバイスを追加").font(.title3.weight(.semibold)).foregroundStyle(JIKAStyle.ink)
                Spacer()
                Button("閉じる") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(16)
            .background(JIKAStyle.surface)
            Divider()
            VStack(spacing: 14) {
                if let method {
                    invitation(method)
                } else {
                    RegistrationMethodPicker { selected in
                        method = selected
                        needsInvitation = true
                    }
                }
            }
            .multilineTextAlignment(.center)
            .padding(20)
            .frame(maxWidth: .infinity, minHeight: 130)
        }
        .frame(width: sheetWidth)
        .fixedSize(horizontal: false, vertical: true)
        .tint(JIKAStyle.accent)
        .background(JIKAStyle.canvas)
        .onChange(of: canIssue, initial: true) { _, ready in
            guard ready, let method else { return }
            needsInvitation = false
            switch method {
            case .qr: model.issueMacRegistrationQR()
            case .code: model.issueMacRegistrationCode()
            }
        }
    }

    @ViewBuilder private func invitation(_ method: KeyRegistrationMethod) -> some View {
        if model.registrationComplete {
            Label("デバイスを登録しました", systemImage: "checkmark.circle.fill")
                .foregroundStyle(JIKAStyle.accent)
        } else if model.registrationFingerprintCheck != nil {
            RegistrationFingerprintConfirmation(model: model) {
                self.method = nil
                needsInvitation = false
            }
        } else if let error = model.registrationError {
            Text(error).foregroundStyle(JIKAStyle.danger).textSelection(.enabled)
            reissue(method)
        } else if model.registrationBusy {
            ProgressView("デバイスを登録中…")
        } else if let error = model.identityError {
            Text(error).foregroundStyle(JIKAStyle.danger).textSelection(.enabled)
            Button("端末の鍵を読み込み直す") { model.loadIdentity() }
        } else if !model.pushDeviceTokenAvailable {
            if let reason = model.pushStatus {
                Text(reason).foregroundStyle(JIKAStyle.danger).textSelection(.enabled)
                Button("通知の登録を再試行") { MacConnectionNotice.registerForPush(from: .retry) }
            } else {
                ProgressView("この Mac をプッシュ通知に登録中…")
            }
        } else if method == .qr, let qr = model.pushPairingQR {
            HStack(alignment: .center, spacing: 20) {
                SignalQRDisplay(token: qr, kind: .keyRegistration)
                    .frame(width: qrSide, height: qrSide)
                VStack(alignment: .leading, spacing: 11) {
                    guide(1, L("追加したい端末で JIKA を開く"))
                    guide(2, L("「Mac を追加」で QR を読み取る"))
                    guide(3, L("両方の画面でコードを照合する"))
                    if let deadline = model.registrationDeadline {
                        GuestExchangeCountdown(deadline: deadline, accessibilityName: "登録の残り時間",
                                               identifier: "registration.remaining")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Label("読み取りを待っています", systemImage: "clock").foregroundStyle(JIKAStyle.muted)
        } else if method == .code, let code = model.registrationCode {
            ScrollView {
                Text(verbatim: code).font(.footnote.monospaced()).textSelection(.enabled)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 68)
            CopyButton(title: L("招待コードをコピー"), value: code)
            Text("接続する端末にコードを送り、発行から5分以内に両方の画面で指紋を照合してください。")
                .font(.callout).foregroundStyle(JIKAStyle.muted)
        } else if model.personalPairing != nil {
            Text("iCloud の端末登録が終了すると発行できます。")
        } else if model.phase != .idle && model.phase != .ended {
            Text("現在の接続を終了すると発行できます。")
        } else if !model.canSetUpPush || needsInvitation {
            ProgressView("招待を準備中…")
        } else {
            reissue(method)
        }
    }

    private func guide(_ number: Int, _ title: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(verbatim: String(number)).font(.caption.monospaced().weight(.semibold))
                .frame(width: 21, height: 21)
                .background(JIKAStyle.raised, in: Circle())
            Text(title).font(.callout)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func reissue(_ method: KeyRegistrationMethod) -> some View {
        Button(method == .qr ? L("新しい QR を表示") : L("新しい招待コードを発行")) {
            needsInvitation = true
        }
        .disabled(!model.canSetUpPush || !model.pushDeviceTokenAvailable)
    }
}
