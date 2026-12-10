import SwiftUI

@MainActor
struct ManualGuestHostSteps: View {
    @ObservedObject var model: GuestConnectionModel
    let stunURL: String?
    @State private var copiedAnswer = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let deadline = model.exchangeDeadline {
                GuestExchangeCountdown(deadline: deadline, accessibilityName: "guest.connection.time.remaining",
                                       identifier: "guest.manual.remaining")
            }
            switch model.phase {
            case .idle, .preparing, .hostApproval, .hostAnswer, .connecting:
                let accepted = model.phase != .idle && model.phase != .preparing
                ExchangeStep(number: 1, title: L("guest.paste.code"), state: accepted ? .complete : .active) {
                    if model.phase == .idle {
                        InvitationPastePanel(title: L("guest.code.from.guest"), guidance: L("guest.offer.code.required"),
                                             identifier: "guest.manual.acceptOffer", onPaste: receive)
                    } else if model.phase == .preparing { ProgressView("exchange.reply.preparing") }
                }
                ExchangeStep(number: 2, title: L("guest.send.host.code"),
                             state: accepted ? (copiedAnswer ? .complete : .active) : .pending) {
                    if accepted {
                        CopyButton(title: L("exchange.copy.code"), value: model.outboundCode)
                            .accessibilityIdentifier("guest.manual.copyAnswer")
                    }
                }
                ExchangeStep(number: 3, title: L("exchange.codes.compare"),
                             state: model.phase == .hostApproval ? .active : model.phase == .connecting ? .complete : .pending) {
                    if let code = model.comparisonCode {
                        PairingCodePanel(code: code, peerName: model.peerDisplayName ?? L("guest.title"),
                                         peerSymbol: "iphone", identifier: "guest.comparison", confirmed: model.phase != .hostApproval)
                        if model.phase == .hostApproval {
                            PairingDecisionButtons(title: L("guest.codes.match.allow"), confirmIdentifier: "guest.approve.host",
                                                   cancelIdentifier: "guest.exchange.cancel", confirm: {
                                Task { await model.approve(stunURL: stunURL) }
                            }, cancel: model.stop)
                        } else { ProgressView("connection.peer.approval.waiting") }
                    }
                }
            case .ended:
                Text("guest.connection.ended")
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
