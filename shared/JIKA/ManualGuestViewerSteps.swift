import SwiftUI

@MainActor
struct ManualGuestViewerSteps: View {
    @ObservedObject var model: GuestConnectionModel
    let stunURL: String?
    @State private var pastedAnswer = ""
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let deadline = model.exchangeDeadline {
                HStack {
                    Text("手動で接続").font(.headline)
                    Spacer()
                    GuestExchangeCountdown(deadline: deadline, accessibilityName: "ゲスト接続の残り時間",
                                           identifier: "offer.remaining")
                }
            }
            switch model.phase {
            case .idle, .preparing:
                BusyRow(text: L("この端末のコードを準備中"))
            case .viewerOffer:
                Text("コードを手で受け渡して接続します。").font(.footnote).foregroundStyle(JIKAStyle.muted)
                ExchangeStep(number: 1, title: L("\(DeviceConnectionDiagram.localDeviceLabel) のコードを相手に送る"),
                             state: copied ? .complete : .active) {
                    if copied { Text("コピーしました。").font(.footnote).foregroundStyle(JIKAStyle.muted) }
                    CopyButton(title: copied ? L("もう一度コピー") : L("コードをコピー"), value: model.outboundCode,
                               onCopy: { copied = true })
                        .accessibilityIdentifier("signal.copy")
                }
                ExchangeStep(number: 2, title: L("相手の Mac のコードを貼り付け"), state: copied ? .active : .pending) {
                    ExchangePasteButton(identifier: "answer.paste", onPaste: accept)
                    DisclosureGroup("コードを入力する") {
                        TokenInput(title: L("相手の Mac のコード"), text: $pastedAnswer, showsPasteButton: false)
                        Button("照合に進む") { accept(pastedAnswer) }
                            .buttonStyle(JIKASecondaryButtonStyle())
                            .disabled(pastedAnswer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            .accessibilityIdentifier("answer.accept")
                    }
                }
                ExchangeStep(number: 3, title: L("コードを照合")) { EmptyView() }
            case .viewerApproval:
                if let code = model.comparisonCode {
                    PairingCodePanel(code: code, peerName: model.peerDisplayName ?? L("相手の Mac"), identifier: "guest.comparison")
                    PairingDecisionButtons(title: L("一致している — 接続する"), confirmIdentifier: "guest.approve.viewer",
                                           cancelIdentifier: "guest.approve.reject",
                                           confirm: { Task { await model.approve(stunURL: stunURL) } },
                                           cancel: model.stop)
                }
            case .connecting:
                DeviceConnectionDiagram(localName: DeviceConnectionDiagram.localDeviceLabel,
                                        peerName: model.peerDisplayName ?? L("相手の Mac"), state: .waiting)
                BusyRow(text: L("Mac の承認と接続を待っています"))
            case .connected:
                Label("接続しました", systemImage: "checkmark.circle").foregroundStyle(JIKAStyle.accentText)
            case .ended:
                Text("ゲスト接続が終了しました").font(.headline)
            case .hostInvitation, .hostApproval, .hostAnswer:
                EmptyView()
            }
            if let error = model.errorMessage {
                DisclosureGroup("エラーの詳細") {
                    Text(verbatim: error).font(.callout).textSelection(.enabled)
                        .accessibilityIdentifier("guest.error")
                }
                .foregroundStyle(JIKAStyle.danger)
            }
            if model.exchangeDeadline != nil, model.phase != .viewerApproval {
                Button("交換を取り消す", role: .destructive) { model.stop() }
                    .accessibilityIdentifier("guest.exchange.cancel")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task {
            guard model.phase == .idle else { return }
            await model.startManualOffer(stunURL: stunURL)
            if !Task.isCancelled, model.phase == .viewerOffer {
                copied = CopyButton.copyToClipboard(model.outboundCode)
            }
        }
    }

    private func accept(_ value: String) {
        let token = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { return }
        model.receiveManualAnswer(token)
    }

}

struct GuestExchangeCountdown: View {
    let deadline: Date
    let accessibilityName: LocalizedStringKey
    let identifier: String

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let remaining = max(0, Int(ceil(deadline.timeIntervalSince(context.date))))
            Label {
                Text(verbatim: String(format: "%d:%02d", remaining / 60, remaining % 60))
                    .foregroundStyle(JIKAStyle.muted)
            } icon: {
                Image(systemName: "timer").foregroundStyle(JIKAStyle.accentText)
            }
            .font(.footnote.monospaced().weight(.semibold))
                .fixedSize(horizontal: true, vertical: false)
                .accessibilityLabel(accessibilityName)
                .accessibilityValue("\(remaining / 60)分\(remaining % 60)秒")
                .accessibilityIdentifier(identifier)
        }
    }
}
