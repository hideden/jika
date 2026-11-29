import SwiftUI

@MainActor
struct ManualGuestHostSteps: View {
    @ObservedObject var model: GuestConnectionModel
    let stunURL: String?
    @State private var copiedAnswer = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let deadline = model.exchangeDeadline {
                GuestExchangeCountdown(deadline: deadline, accessibilityName: "ゲスト接続の残り時間",
                                       identifier: "guest.manual.remaining")
            }
            switch model.phase {
            case .idle, .preparing, .hostApproval, .hostAnswer, .connecting:
                let accepted = model.phase != .idle && model.phase != .preparing
                ExchangeStep(number: 1, title: L("ゲストのコードを貼り付け"), state: accepted ? .complete : .active) {
                    if model.phase == .idle {
                        InvitationPastePanel(title: L("ゲストから届いたコード"), guidance: L("ゲスト側で作成した Offer を受け取ります。"),
                                             identifier: "guest.manual.acceptOffer", onPaste: receive)
                    } else if model.phase == .preparing { ProgressView("返信を準備中") }
                }
                ExchangeStep(number: 2, title: L("この Mac のコードをゲストに送る"),
                             state: accepted ? (copiedAnswer ? .complete : .active) : .pending) {
                    if accepted {
                        CopyButton(title: L("コードをコピー"), value: model.outboundCode)
                            .accessibilityIdentifier("guest.manual.copyAnswer")
                    }
                }
                ExchangeStep(number: 3, title: L("コードを照合"),
                             state: model.phase == .hostApproval ? .active : model.phase == .connecting ? .complete : .pending) {
                    if let code = model.comparisonCode {
                        PairingCodePanel(code: code, peerName: model.peerDisplayName ?? L("ゲスト"),
                                         peerSymbol: "iphone", identifier: "guest.comparison")
                        if model.phase == .hostApproval {
                            PairingDecisionButtons(title: L("一致している — 接続を許可"), confirmIdentifier: "guest.approve.host",
                                                   cancelIdentifier: "guest.exchange.cancel", confirm: {
                                Task { await model.approve(stunURL: stunURL) }
                            }, cancel: model.stop)
                        } else { ProgressView("相手の承認と接続を待っています") }
                    }
                }
            case .ended:
                Text("ゲスト接続が終了しました。")
            default:
                EmptyView()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func receive(_ value: String) {
        Task {
            await model.receiveManualOffer(value, stunURL: stunURL)
            if model.phase == .hostApproval { copiedAnswer = CopyButton.copyToClipboard(model.outboundCode) }
        }
    }
}
