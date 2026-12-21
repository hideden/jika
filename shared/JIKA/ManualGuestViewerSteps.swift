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
                    Text("connection.manual.connect").font(.headline)
                    Spacer()
                    GuestExchangeCountdown(deadline: deadline, accessibilityName: "guest.connection.time.remaining",
                                           identifier: "offer.remaining")
                }
            }
            switch model.phase {
            case .idle, .preparing:
                BusyRow(text: L("exchange.code.preparing"))
            case .viewerOffer:
                Text("exchange.codes.hint").font(.footnote).foregroundStyle(JIKAStyle.muted)
                ExchangeStep(number: 1, title: L(.exchangeSendCodeFrom(DeviceConnectionDiagram.localDeviceLabel)),
                             state: copied ? .complete : .active) {
                    if copied { Text("clipboard.copied.message").font(.footnote).foregroundStyle(JIKAStyle.muted) }
                    CopyButton(title: copied ? L("action.copy.again") : L("exchange.copy.code"), value: model.outboundCode,
                               onCopy: { copied = true })
                        .accessibilityIdentifier("signal.copy")
                }
                ExchangeStep(number: 2, title: L("exchange.code.paste.from.mac"), state: copied ? .active : .pending) {
                    ExchangePasteButton(identifier: "answer.paste", onPaste: accept)
                    DisclosureGroup("exchange.code.enter") {
                        TokenInput(title: L("exchange.code.from.mac"), text: $pastedAnswer, showsPasteButton: false)
                        Button("pairing.code.verify") { accept(pastedAnswer) }
                            .buttonStyle(JIKASecondaryButtonStyle())
                            .disabled(pastedAnswer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            .accessibilityIdentifier("answer.accept")
                    }
                    .clickableHeader()
                }
                ExchangeStep(number: 3, title: L("exchange.codes.compare")) { EmptyView() }
            case .viewerApproval:
                if let code = model.comparisonCode {
                    PairingCodePanel(code: code, peerName: model.peerDisplayName ?? L("device.remote.mac"), identifier: "guest.comparison")
                    PairingDecisionButtons(title: L("guest.codes.match.connect"), confirmIdentifier: "guest.approve.viewer",
                                           cancelIdentifier: "guest.approve.reject",
                                           confirm: { Task { await model.approve(stunURL: stunURL) } },
                                           cancel: model.stop)
                }
            case .connecting:
                DeviceConnectionDiagram(localName: DeviceConnectionDiagram.localDeviceLabel,
                                        peerName: model.peerDisplayName ?? L("device.remote.mac"), state: .waiting)
                BusyRow(text: L("connection.mac.approval.pending"))
            case .connected:
                Label("guest.connection.established", systemImage: "checkmark.circle").foregroundStyle(JIKAStyle.accentText)
            case .ended:
                Text("guest.session.ended.title").font(.headline)
            case .hostInvitation, .hostApproval, .hostAnswer:
                EmptyView()
            }
            if let error = model.errorMessage {
                DisclosureGroup("error.details") {
                    Text(verbatim: error).font(.callout).textSelection(.enabled)
                        .accessibilityIdentifier("guest.error")
                }
                .clickableHeader()
                .foregroundStyle(JIKAStyle.danger)
            }
            if model.exchangeDeadline != nil, model.phase != .viewerApproval {
                Button("exchange.cancel", role: .destructive) { model.stop() }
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
                    .foregroundStyle(remaining < 60 ? JIKAStyle.warning : JIKAStyle.muted)
            } icon: {
                Image(systemName: "timer").foregroundStyle(JIKAStyle.accentText)
            }
            .font(.footnote.monospaced().weight(.semibold))
                .fixedSize(horizontal: true, vertical: false)
                .accessibilityLabel(accessibilityName)
                .accessibilityValue(L(.durationMinutesSeconds(remaining / 60, remaining % 60)))
                .accessibilityIdentifier(identifier)
        }
    }
}
