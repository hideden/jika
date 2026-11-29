import CloudKit
import CoreTransferable
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

@MainActor
struct ConnectionDetailsButton: View {
    var title = L("接続情報")
    let details: () -> ConnectionDetailsView
    @State private var showing = false

    var body: some View {
        Button(title, systemImage: "info.circle") { showing = true }
            .accessibilityIdentifier("peer.connection.details")
            .sheet(isPresented: $showing, content: details)
    }
}

@MainActor
struct CloudInvitationReceiver: ViewModifier {
    @ObservedObject var model: SessionModel
    @ObservedObject var cloudInvitationInbox: CloudInvitationInbox
    @State private var acceptingCloudInvitation = false

    func body(content: Content) -> some View {
        content
            .onChange(of: readyCloudInvitation?.id, initial: true) { _, _ in
                guard let invitation = readyCloudInvitation else { return }
                acceptingCloudInvitation = true
                Task {
                    await model.acceptCloudInvitation(invitation.metadata)
                    cloudInvitationInbox.finish(invitation.id)
                    acceptingCloudInvitation = false
                }
            }
    }

    private var readyCloudInvitation: CloudInvitationInbox.Invitation? {
        guard model.phase == .idle, !model.cloudBusy,
              !model.cloudSharingBusy, model.personalPairing == nil, !model.personalDiscoveryBusy,
              !acceptingCloudInvitation else { return nil }
        return cloudInvitationInbox.invitations.first
    }
}

@MainActor
struct PairingResetSection: View {
    @ObservedObject var connections: OutgoingConnections
    @State private var confirming = false
    @State private var resetting = false

    var body: some View {
        Section {
            Button("すべてのペアリングを解除", role: .destructive) { confirming = true }
                .disabled(resetting || connections.setup.registeredPeerFingerprints.isEmpty ||
                          connections.setup.personalPairing != nil || connections.setup.cloudSharingBusy)
                .confirmationDialog("すべてのペアリングを解除しますか？", isPresented: $confirming,
                                    titleVisibility: .visible) {
                    Button("すべてのペアリングを解除", role: .destructive) {
                        resetting = true
                        Task {
                            await connections.resetPairings()
                            resetting = false
                        }
                    }
                    Button("キャンセル", role: .cancel) {}
                } message: {
                    Text("登録済みの端末との接続を終了し、登録と操作の許可を解除します。iCloudで見つかった端末は再登録できます。")
                }
        }
    }
}

@MainActor
struct RegisteredConnectionSettings: View {
    @ObservedObject var model: SessionModel

    var body: some View {
        Section {
            Picker("優先する方法", selection: $model.prefersAPNsOverICloud) {
                Text(verbatim: "iCloud").tag(false)
                Text("プッシュ通知（APNs）").tag(true)
            }
            .pickerStyle(.menu)
            .accessibilityIdentifier("settings.connection.preferredSignaling")
        } header: {
            Text("登録済みの Mac への接続")
        } footer: {
            Text("片方だけ利用できる Mac には、その方法で接続要求を送ります。")
        }
    }
}

@MainActor
struct CloudSharingSection: View {
    @ObservedObject var model: SessionModel

    var body: some View {
        Section("iCloud 共有") {
            #if os(macOS)
            LabeledContent("別の Apple Account を招待") {
                MacCloudInvitationButton(model: model)
            }
            #else
            ShareLink(item: ConnectionInvitation(model: model, share: model.cloudInvitation),
                      preview: SharePreview("JIKA の iCloud 接続")) {
                Label("別の Apple Account を招待", systemImage: "person.badge.plus")
            }
            .accessibilityIdentifier("cloud.share.invite")
            #endif
            if model.hasSharedCloudConnection {
                CloudKeyExchangeControls(model: model)
                Button("個人用 iCloud 接続に戻す") { model.usePersonalCloudConnection() }
                    .accessibilityIdentifier("cloud.share.personal")
            } else {
                #if os(macOS)
                LabeledContent("届いた招待") {
                    Button("共有を探す") { Task { await model.findSharedCloudConnection() } }
                        .accessibilityIdentifier("cloud.share.find")
                }
                #else
                Button("承認済みの共有を探す") { Task { await model.findSharedCloudConnection() } }
                    .accessibilityIdentifier("cloud.share.find")
                #endif
                Text("相手から招待が届いた場合は、招待リンクを開いてください。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if model.cloudSharingBusy {
                BusyRow(text: model.cloudSharingStatus ?? L("iCloud と通信中"))
            } else if let status = model.cloudSharingStatus {
                Text(status).font(.callout)
            }
        }
        .disabled(model.cloudSharingBusy)
    }
}

@MainActor
struct CloudKeyExchangeControls: View {
    @ObservedObject var model: SessionModel
    var expectedPeer: String? = nil

    @State private var comparing = false

    private var fingerprint: String? {
        guard let value = model.cloudPairingFingerprint, expectedPeer == nil || expectedPeer == value else { return nil }
        return value
    }

    var body: some View {
        Button(fingerprint == nil ? L("公開鍵を交換") : L("指紋を照合"), systemImage: "key.horizontal") {
            if fingerprint != nil {
                comparing = true
            } else {
                Task {
                    await model.exchangeCloudPairingKeys(expectedPeer: expectedPeer)
                    comparing = fingerprint != nil
                }
            }
        }
        .accessibilityIdentifier("cloud.share.exchange")
        .sheet(isPresented: $comparing) {
            if let fingerprint {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        Text("指紋を照合").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                        Text("相手の画面に表示された「この端末の指紋」を、下の「相手の指紋」と照合してください。離れているときは通話で読み合わせてください。")
                            .font(.callout).foregroundStyle(JIKAStyle.muted)
                        Fingerprint(label: L("この端末の指紋"), value: model.ownFingerprint)
                        Fingerprint(label: L("相手の指紋"), value: fingerprint)
                        Button("一致している — 登録する") {
                            Task {
                                guard self.fingerprint == fingerprint else { return }
                                await model.confirmCloudPairing()
                                if self.fingerprint == nil { comparing = false }
                            }
                        }
                        .buttonStyle(JIKAPrimaryButtonStyle())
                        .disabled(model.cloudSharingBusy)
                        .accessibilityIdentifier("cloud.share.pair.confirm")
                        if let error = model.error {
                            Text(error).font(.callout).foregroundStyle(JIKAStyle.danger)
                        }
                        Button("閉じる") { comparing = false }
                            .buttonStyle(JIKASecondaryButtonStyle())
                    }
                    .frame(maxWidth: 460, alignment: .leading)
                    .padding(24)
                }
                .frame(maxWidth: .infinity)
                .background(JIKAStyle.canvas)
                #if os(macOS)
                .frame(width: 420, height: 390)
                #endif
            }
        }
        .onChange(of: fingerprint) { _, value in if value == nil { comparing = false } }
    }
}

@MainActor
struct PersonalPairingConfirmation: View {
    @ObservedObject var model: SessionModel
    let prompt: PersonalPairingPrompt

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let deadline = model.personalDiscovery.exchange?.expiresAt {
                GuestExchangeCountdown(deadline: deadline, accessibilityName: "登録の残り時間",
                                       identifier: "pair.personal.remaining")
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            if let code = prompt.comparisonCode {
                PairingCodePanel(code: code, peerName: prompt.peerName,
                                 peerSymbol: prompt.isIncoming ? "rectangle.connected.to.line.below" : "desktopcomputer",
                                 identifier: "pair.personal.comparison")
                if prompt.approved {
                    BusyRow(text: L("相手の確認を待っています"))
                } else {
                    PairingDecisionButtons(title: prompt.isIncoming ? L("一致している — この端末を信頼") : L("一致している — 登録する"),
                                           confirmIdentifier: "pair.personal.confirm", cancelIdentifier: "pair.personal.cancel",
                                           confirm: model.confirmPersonalPairing, cancel: model.cancelPersonalPairing)
                    .disabled(model.personalDiscoveryBusy)
                }
            } else {
                DeviceConnectionDiagram(localName: DeviceConnectionDiagram.localDeviceLabel,
                                        peerName: prompt.peerName, state: .waiting)
                BusyRow(text: L("相手の応答を待っています"))
            }
            if prompt.comparisonCode == nil || prompt.approved {
                Button("登録をキャンセル", role: .cancel) { model.cancelPersonalPairing() }
                    .buttonStyle(JIKASecondaryButtonStyle())
                    .disabled(model.personalDiscoveryBusy)
                    .accessibilityIdentifier("pair.personal.cancel")
            }
        }
    }
}

private struct ConnectionInvitation: Transferable {
    let model: SessionModel
    let share: CKShare?

    static var transferRepresentation: some TransferRepresentation {
        CKShareTransferRepresentation { invitation in
            let container = CKContainer(identifier: CloudConnectionSharing.containerIdentifier)
            let options = CKAllowedSharingOptions(allowedParticipantPermissionOptions: .readWrite,
                                                  allowedParticipantAccessOptions: .specifiedRecipientsOnly)
            if let share = invitation.share {
                return .existing(share, container: container, allowedSharingOptions: options)
            }
            return .prepareShare(container: container, allowedSharingOptions: options) {
                guard let share = await invitation.model.prepareCloudInvitation() else { throw CocoaError(.fileWriteUnknown) }
                return share
            }
        }
    }
}

@MainActor
struct RegistrationFingerprintConfirmation: View {
    @ObservedObject var model: SessionModel
    let onCancel: () -> Void

    var body: some View {
        if let check = model.registrationFingerprintCheck {
            VStack(alignment: .leading, spacing: 16) {
                if let deadline = model.registrationDeadline {
                    GuestExchangeCountdown(deadline: deadline, accessibilityName: "登録の残り時間",
                                           identifier: "registration.fingerprint.remaining")
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
                let isHost = check.ownerFingerprint == model.ownFingerprint
                PairingCodePanel(code: check.comparisonCode, peerName: isHost ? L("参加する端末") : L("招待した Mac"),
                                 peerSymbol: isHost ? "rectangle.connected.to.line.below" : "desktopcomputer",
                                 identifier: "registration.fingerprint.comparison")
                DisclosureGroup("指紋を表示") {
                    VStack(alignment: .leading, spacing: 8) {
                        Fingerprint(label: L("招待した Mac の指紋"), value: check.ownerFingerprint)
                        Fingerprint(label: L("参加する端末の指紋"), value: check.requesterFingerprint)
                    }
                }
                if check.approved {
                    BusyRow(text: L("相手の確認を待っています"))
                    Button("登録をキャンセル", role: .cancel, action: cancel)
                        .buttonStyle(JIKASecondaryButtonStyle())
                        .accessibilityIdentifier("registration.fingerprint.cancel")
                } else {
                    PairingDecisionButtons(title: L("一致している — 登録する"),
                                           confirmIdentifier: "registration.fingerprint.confirm",
                                           cancelIdentifier: "registration.fingerprint.cancel",
                                           confirm: { model.confirmRegistrationFingerprint(check.id) },
                                           cancel: cancel)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
    private func cancel() {
        model.cancelKeyRegistration()
        onCancel()
    }

}

struct DeviceConnectionDiagram: View {
    enum State { case waiting, connected, failed }

    let localName: String
    let peerName: String
    var peerSymbol = "desktopcomputer"
    let state: State

    #if os(macOS)
    static let localDeviceLabel = L("この Mac")
    static let localDeviceSymbol = "laptopcomputer"
    #else
    static var localDeviceLabel: String { UIDevice.current.userInterfaceIdiom == .pad ? L("この iPad") : L("この iPhone") }
    static var localDeviceSymbol: String { UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone" }
    #endif

    private var color: Color {
        switch state {
        case .waiting: JIKAStyle.muted
        case .connected: JIKAStyle.accentText
        case .failed: JIKAStyle.danger
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            device(localName, Self.localDeviceSymbol)
            HStack(spacing: 0) {
                connector
                Image(systemName: state == .connected ? "lock" : state == .waiting ? "ellipsis" : "xmark")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(state == .waiting ? JIKAStyle.accentText : color)
                    .frame(width: 32, height: 32)
                    .overlay {
                        Circle().strokeBorder(state == .waiting ? JIKAStyle.separatorStrong : lineColor, lineWidth: 1.5)
                    }
                connector
            }
            .frame(height: 44)
            .accessibilityHidden(true)
            device(peerName, peerSymbol)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(verbatim: [localName, peerName].formatted(.list(type: .and))))
    }

    private func device(_ label: String, _ symbol: String) -> some View {
        VStack(spacing: 7) {
            ConnectionGlyph(systemName: symbol, connected: state == .connected, size: 44)
            Text(verbatim: label)
                .font(.caption.weight(.medium))
                .foregroundStyle(JIKAStyle.muted)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(minWidth: 52, idealWidth: 88, maxWidth: 88)
    }

    private var lineColor: Color { state == .connected ? JIKAStyle.accent : color }

    private var connector: some View {
        GeometryReader { proxy in
            Path { line in
                line.move(to: CGPoint(x: 0, y: proxy.size.height / 2))
                line.addLine(to: CGPoint(x: proxy.size.width, y: proxy.size.height / 2))
            }
            .stroke(lineColor, style: StrokeStyle(lineWidth: 2, dash: state == .connected ? [] : [6, 6]))
        }
        .frame(height: 2)
    }
}

struct PairingCodePanel: View {
    let code: String
    let peerName: String
    var peerSymbol = "desktopcomputer"
    let identifier: String
    #if os(macOS)
    @ScaledMetric(relativeTo: .title2) private var tileTextSize: CGFloat = 26
    #else
    @ScaledMetric(relativeTo: .title2) private var tileTextSize: CGFloat = 29
    #endif

    private var groups: [String] {
        code.split(whereSeparator: { $0 == "-" || $0.isWhitespace }).map(String.init)
    }

    var body: some View {
        VStack(spacing: 14) {
            DeviceConnectionDiagram(localName: DeviceConnectionDiagram.localDeviceLabel, peerName: peerName,
                                    peerSymbol: peerSymbol, state: .connected)
            Text("照合コード").font(.caption).tracking(0.8).foregroundStyle(JIKAStyle.muted)
            ViewThatFits(in: .horizontal) {
                tileRows(columns: 3)
                tileRows(columns: 2)
                tileRows(columns: 1)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("照合コード")
            .accessibilityValue(groups.joined(separator: " "))
            .accessibilityIdentifier(identifier)
            Text("\(peerName) の画面にも同じコードが出ていますか？")
                #if os(iOS)
                .font(.title3.weight(.bold))
                #else
                .font(.headline)
                #endif
                .foregroundStyle(JIKAStyle.ink)
            Text("離れているときは、通話で読み合わせてください。")
                .font(.footnote).foregroundStyle(JIKAStyle.muted)
        }
        .multilineTextAlignment(.center)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity)
    }

    private func tileRows(columns: Int) -> some View {
        let values = groups
        return VStack(spacing: 8) {
            ForEach(Array(stride(from: 0, to: values.count, by: columns)), id: \.self) { start in
                HStack(spacing: 8) {
                    ForEach(start..<min(start + columns, values.count), id: \.self) { index in
                        Text(verbatim: values[index])
                            .font(.system(size: tileTextSize, weight: .semibold, design: .monospaced))
                            .tracking(tileTextSize * 0.04)
                            .foregroundStyle(JIKAStyle.ink)
                            #if os(iOS)
                            .padding(.horizontal, 13).padding(.vertical, 12)
                            .background(JIKAStyle.surface, in: RoundedRectangle(cornerRadius: 14))
                            .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(JIKAStyle.separatorStrong) }
                            #else
                            .padding(.horizontal, 12).padding(.vertical, 10)
                            .background(JIKAStyle.raised, in: RoundedRectangle(cornerRadius: 10))
                            .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(JIKAStyle.separatorStrong) }
                            #endif
                    }
                }
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }
}

struct PairingDecisionButtons: View {
    let title: String
    let confirmIdentifier: String
    let cancelIdentifier: String
    let confirm: () -> Void
    let cancel: () -> Void

    var body: some View {
        #if os(macOS)
        ViewThatFits(in: .horizontal) {
            HStack { Spacer(); cancelButton; confirmButton }
            VStack(alignment: .trailing) { confirmButton; cancelButton }
        }
        #else
        VStack(spacing: 6) { confirmButton; cancelButton }
        #endif
    }

    private var confirmButton: some View {
        Button(action: confirm) {
            Text(verbatim: title)
                #if os(iOS)
                .frame(maxWidth: .infinity)
                #endif
        }
        .buttonStyle(JIKAPrimaryButtonStyle())
        .accessibilityIdentifier(confirmIdentifier)
    }

    private var cancelButton: some View {
        Button(role: .cancel, action: cancel) {
            Text("一致しない")
                #if os(iOS)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(JIKAStyle.muted)
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
                #endif
        }
        #if os(iOS)
        .buttonStyle(.plain)
        #else
        .buttonStyle(JIKASecondaryButtonStyle())
        #endif
        .accessibilityIdentifier(cancelIdentifier)
    }
}

private struct Fingerprint: View {
    let label: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: label).foregroundStyle(JIKAStyle.muted).font(.caption)
            let digits = Array(value)
            let groups = stride(from: 0, to: digits.count, by: 4).map {
                String(digits[$0..<min($0 + 4, digits.count)])
            }
            Text(verbatim: groups.joined(separator: " "))
                .font(.footnote.monospaced()).textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

enum ExchangeStepState {
    case pending, active, complete

    fileprivate var badgeColors: (ink: Color, fill: Color, border: Color) {
        switch self {
        case .pending: (JIKAStyle.muted, JIKAStyle.raised, JIKAStyle.separator)
        #if os(iOS)
        case .active: (JIKAStyle.primaryButtonInk, JIKAStyle.primaryButtonFill, JIKAStyle.accentLine)
        #else
        case .active: (JIKAStyle.primaryForeground, JIKAStyle.primaryBackground, .clear)
        #endif
        case .complete: (JIKAStyle.accentText, JIKAStyle.accentSoft, JIKAStyle.accentLine)
        }
    }
}

struct ExchangeInstructions: View {
    let steps: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                HStack(spacing: 12) {
                    Text(verbatim: String(index + 1))
                        .font(.caption.monospaced().weight(.semibold))
                        .foregroundStyle(JIKAStyle.muted)
                        .padding(3).frame(minWidth: 22, minHeight: 22)
                        .background(JIKAStyle.raised, in: Circle())
                    Text(verbatim: step)
                        .font(.subheadline).foregroundStyle(JIKAStyle.ink)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 15).padding(.horizontal, 16)
        .background(JIKAStyle.surface, in: RoundedRectangle(cornerRadius: JIKAStyle.cardRadius))
        .overlay { RoundedRectangle(cornerRadius: JIKAStyle.cardRadius).strokeBorder(JIKAStyle.separator) }
    }
}

struct ExchangeStep<Content: View>: View {
    let number: Int
    let title: String
    var state: ExchangeStepState = .pending
    @ViewBuilder let content: () -> Content

    #if os(iOS)
    private let badgeSize: CGFloat = 30
    #else
    private let badgeSize: CGFloat = 26
    #endif

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Group {
                if state == .complete { Image(systemName: "checkmark") }
                else { Text(verbatim: String(number)) }
            }
            .font(.caption.monospaced().weight(.semibold))
            .foregroundStyle(state.badgeColors.ink)
            .frame(minWidth: badgeSize, minHeight: badgeSize)
            .background(state.badgeColors.fill, in: Circle())
            .overlay { Circle().strokeBorder(state.badgeColors.border) }
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: title)
                    .font(.subheadline.weight(state == .pending ? .regular : .semibold))
                    .foregroundStyle(state == .pending ? JIKAStyle.muted : JIKAStyle.ink)
                    .frame(minHeight: badgeSize)
                content()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(alignment: .topLeading) {
            if number < 3 {
                Rectangle().fill(state == .complete ? JIKAStyle.accent : JIKAStyle.separatorStrong)
                    .frame(width: 2).padding(.leading, badgeSize / 2 - 1).padding(.top, badgeSize + 6)
            }
        }
    }
}

struct InvitationPastePanel: View {
    let title: String
    let guidance: String
    let identifier: String
    let onPaste: (String) -> Void

    var body: some View {
        VStack(spacing: 12) {
            ConnectionGlyph(systemName: "doc.on.clipboard", connected: false, size: 44)
            Text(verbatim: title).font(.headline).foregroundStyle(JIKAStyle.ink)
            Text(verbatim: guidance)
                .font(.footnote).foregroundStyle(JIKAStyle.muted).multilineTextAlignment(.center)
            ExchangePasteButton(identifier: identifier) { raw in
                let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty { onPaste(value) }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 26)
        .padding([.horizontal, .bottom], 18)
        .overlay {
            RoundedRectangle(cornerRadius: JIKAStyle.cardRadius)
                .strokeBorder(JIKAStyle.separatorStrong, style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
                .allowsHitTesting(false)
        }
    }
}

struct TokenInput: View {
    let title: String
    @Binding var text: String
    var identifier = "token.input"
    var showsPasteButton = true

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField(showsPasteButton ? L("\(title) を貼り付け") : title, text: $text, axis: .vertical)
                .signalTextEntry()
                .font(.body.monospaced())
                .textFieldStyle(.roundedBorder)
                .lineLimit(2...5)
                .accessibilityIdentifier(identifier)
            if showsPasteButton {
                PasteButton(payloadType: String.self) { values in
                    if let value = values.first { text = value }
                }
                .labelStyle(.titleAndIcon)
                .controlSize(.small)
            }
        }
    }
}

struct CopyButton: View {
    let title: String
    let value: String
    var onCopy: (() -> Void)? = nil
    @State private var copied = false
    @State private var copyCount = 0

    var body: some View {
        Button {
            copied = Self.copyToClipboard(value)
            if copied { onCopy?() }
            copyCount += 1
        } label: {
            Label(copied ? L("コピーしました") : title, systemImage: copied ? "checkmark" : "doc.on.doc")
        }
        .buttonStyle(.bordered)
        .disabled(value.isEmpty)
        .task(id: copyCount) {
            guard copyCount > 0 else { return }
            do {
                try await Task.sleep(nanoseconds: 1_500_000_000)
                copied = false
            } catch {}
        }
    }

    @MainActor
    static func copyToClipboard(_ value: String) -> Bool {
        guard !value.isEmpty else { return false }
        #if os(macOS)
        let board = NSPasteboard.general
        board.clearContents()
        return board.setString(value, forType: .string)
        #else
        UIPasteboard.general.string = value
        return true
        #endif
    }
}

private extension View {
    @ViewBuilder
    func signalTextEntry() -> some View {
        #if os(iOS)
        self.textInputAutocapitalization(.never)
            .keyboardType(.asciiCapable)
            .autocorrectionDisabled()
        #else
        self.autocorrectionDisabled()
        #endif
    }
}

struct BusyRow: View {
    let text: String

    var body: some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small)
            Text(text).font(.callout)
        }
    }
}
