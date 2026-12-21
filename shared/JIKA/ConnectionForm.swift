import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

@MainActor
struct ConnectionDetailsButton: View {
    var title = L("connection.info")
    let details: () -> ConnectionDetailsView
    @State private var showing = false

    var body: some View {
        Button(title, systemImage: "info.circle") { showing = true }
            .accessibilityIdentifier("peer.connection.details")
            .sheet(isPresented: $showing, content: details)
    }
}

@MainActor
struct PairingResetSection: View {
    @ObservedObject var connections: OutgoingConnections
    @State private var confirming = false
    @State private var resetting = false
    @State private var resetFailures: [String] = []

    var body: some View {
        Section {
            Button("pairing.remove.all", role: .destructive) { confirming = true }
                .disabled(resetting || (try? connections.setup.registeredPeersForRemoval().isEmpty) == true ||
                          connections.setup.personalPairing != nil)
                .confirmationDialog("pairing.remove.all.prompt", isPresented: $confirming,
                                    titleVisibility: .visible) {
                    Button("pairing.remove.all", role: .destructive) {
                        resetting = true
                        resetFailures = []
                        Task {
                            resetFailures = await connections.resetPairings()
                            resetting = false
                        }
                    }
                    Button("action.cancel", role: .cancel) {}
                } message: {
                    Text("pairing.remove.all.warning")
                }
            if !resetFailures.isEmpty {
                Text(verbatim: resetFailures.joined(separator: "\n\n"))
                    .foregroundStyle(.red)
                    .accessibilityIdentifier("pairing.remove.all.error")
            }
        }
    }
}

@MainActor
struct PersonalPairingConfirmation: View {
    @ObservedObject var model: SessionModel
    let prompt: PersonalPairingPrompt

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let deadline = model.personalDiscovery.exchange?.expiresAt {
                GuestExchangeCountdown(deadline: deadline, accessibilityName: "pairing.time.remaining",
                                       identifier: "pair.personal.remaining")
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            if let code = prompt.comparisonCode {
                PairingCodePanel(code: code, peerName: prompt.peerName,
                                 peerSymbol: prompt.isIncoming ? "rectangle.connected.to.line.below" : "desktopcomputer",
                                 identifier: "pair.personal.comparison", registers: true, confirmed: prompt.approved)
                if prompt.approved {
                    BusyRow(text: L("pairing.peer.confirmation.waiting"))
                } else {
                    PairingDecisionButtons(title: prompt.isIncoming ? L("pairing.codes.match.trust") : L("pairing.codes.match.register"),
                                           confirmIdentifier: "pair.personal.confirm", cancelIdentifier: "pair.personal.cancel",
                                           confirm: model.confirmPersonalPairing, cancel: model.cancelPersonalPairing)
                    .disabled(model.personalDiscoveryBusy)
                }
            } else {
                DeviceConnectionDiagram(localName: DeviceConnectionDiagram.localDeviceLabel,
                                        peerName: prompt.peerName, state: .waiting)
                BusyRow(text: L("exchange.peer.response.waiting"))
            }
            if prompt.comparisonCode == nil || prompt.approved {
                Button("pairing.cancel", role: .cancel) { model.cancelPersonalPairing() }
                    .buttonStyle(JIKASecondaryButtonStyle())
                    .disabled(model.personalDiscoveryBusy)
                    .accessibilityIdentifier("pair.personal.cancel")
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
            let hosting = check.ownerFingerprint == model.ownFingerprint
            RegistrationFingerprintPanel(code: check.comparisonCode, localFingerprint: model.ownFingerprint,
                                         peerFingerprint: hosting ? check.requesterFingerprint : check.ownerFingerprint,
                                         hosting: hosting, deadline: model.registrationDeadline, approved: check.approved,
                                         confirm: { model.confirmRegistrationFingerprint(check.id) }, cancel: cancel)
        }
    }

    private func cancel() {
        model.cancelKeyRegistration()
        onCancel()
    }
}

/// Keep the verification and decision UI identical across invitation transports.
/// Each transport supplies its own verified fingerprints and approval actions.
struct RegistrationFingerprintPanel: View {
    struct Exchange {
        let endpoint: URL
        let setsUpPush: Bool
    }

    let code: String
    let localFingerprint: String
    let peerFingerprint: String
    let hosting: Bool
    let deadline: Date?
    let approved: Bool
    var exchange: Exchange?
    let confirm: () -> Void
    let cancel: () -> Void

    var body: some View {
        let identifier = exchange == nil ? "registration.fingerprint" : "handshake"
        VStack(alignment: .leading, spacing: 16) {
            if let deadline {
                GuestExchangeCountdown(deadline: deadline, accessibilityName: "pairing.time.remaining",
                                       identifier: identifier + ".remaining")
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            PairingCodePanel(code: code, peerName: hosting ? L("device.remote.title") : L("device.remote.mac"),
                             peerSymbol: hosting ? "rectangle.connected.to.line.below" : "desktopcomputer",
                             identifier: exchange == nil ? "registration.fingerprint.comparison" : "handshake.compare",
                             registers: true, confirmed: approved)
            DisclosureGroup("pairing.fingerprints.show") {
                VStack(alignment: .leading, spacing: 8) {
                    Fingerprint(label: L("pairing.fingerprint.local"), value: localFingerprint)
                    Fingerprint(label: L("pairing.fingerprint.remote"), value: peerFingerprint)
                    if let exchange {
                        Divider()
                        Text("handshake.server").font(.caption).foregroundStyle(JIKAStyle.muted)
                        Text(verbatim: exchange.endpoint.absoluteString)
                            .font(.footnote.monospaced()).textSelection(.enabled)
                        Text(exchange.setsUpPush ? "registration.apns.approval" : "registration.exchange.only")
                            .font(.footnote).foregroundStyle(JIKAStyle.muted)
                    }
                }
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .clickableHeader()
            if approved {
                BusyRow(text: L("pairing.peer.confirmation.waiting"))
                Button("pairing.cancel", role: .cancel, action: cancel)
                    .buttonStyle(JIKASecondaryButtonStyle())
                    .accessibilityIdentifier(identifier + ".cancel")
            } else {
                PairingDecisionButtons(title: L("pairing.codes.match.register"),
                                       confirmIdentifier: identifier + ".confirm",
                                       cancelIdentifier: identifier + ".cancel",
                                       confirm: confirm, cancel: cancel)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct DeviceConnectionDiagram: View {
    /// `unconfirmed` shows a comparison code that the user of this device has not approved yet.
    enum State { case waiting, unconfirmed, connected, failed }

    let localName: String
    let peerName: String
    var peerSymbol = "desktopcomputer"
    let state: State
    @Environment(\.dynamicTypeSize) private var typeSize

    #if os(macOS)
    static let localDeviceLabel = L("device.this.mac")
    static let localDeviceSymbol = "laptopcomputer"
    #else
    static var localDeviceLabel: String { UIDevice.current.userInterfaceIdiom == .pad ? L("device.this.ipad") : L("device.this.iphone") }
    static var localDeviceSymbol: String { UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone" }
    /// The product name alone, for sentences that say "this iPhone" in the middle.
    static var localDeviceModel: String { UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone" }
    #endif

    private var color: Color {
        switch state {
        case .waiting: JIKAStyle.muted
        case .unconfirmed: JIKAStyle.warning
        case .connected: JIKAStyle.accentText
        case .failed: JIKAStyle.danger
        }
    }

    private var markerSymbol: String {
        switch state {
        case .waiting: "ellipsis"
        case .unconfirmed: "questionmark"
        case .connected: "lock"
        case .failed: "xmark"
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            device(localName, Self.localDeviceSymbol)
            HStack(spacing: 0) {
                connector
                marker
                connector
            }
            .frame(height: 44)
            .frame(maxWidth: typeSize.isAccessibilitySize ? 44 : .infinity)
            .accessibilityHidden(true)
            device(peerName, peerSymbol)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(verbatim: [localName, peerName].formatted(.list(type: .and))))
        .accessibilityValue(state == .unconfirmed ? Text("pairing.unconfirmed") : Text(verbatim: ""))
    }

    @ViewBuilder private var marker: some View {
        if state == .unconfirmed, !typeSize.isAccessibilitySize {
            // Words in place of the circled icon: before approval nothing here should read as a secured link.
            Text("pairing.unconfirmed")
                .font(.caption.weight(.semibold))
                .foregroundStyle(color)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 8)
        } else {
            Image(systemName: markerSymbol)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(state == .waiting ? JIKAStyle.accentText : color)
                .frame(width: 32, height: 32)
                .overlay {
                    Circle().strokeBorder(state == .waiting ? JIKAStyle.separatorStrong : lineColor, lineWidth: 1.5)
                }
        }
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
        .frame(minWidth: 52, idealWidth: 88, maxWidth: typeSize.isAccessibilitySize ? .infinity : 88)
    }

    private var lineColor: Color {
        switch state {
        case .connected: JIKAStyle.accent
        case .unconfirmed: JIKAStyle.muted
        case .waiting, .failed: color
        }
    }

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
    /// A guest connects without being registered, so the mismatch warning names a different action.
    var registers = false
    /// Whether the user of this device has approved the code. Only then may the diagram show a secured link.
    var confirmed = false
    /// The warning tells the user to choose "Doesn't match", so it belongs only next to the decision buttons.
    var showsMismatchHint = true
    #if os(macOS)
    @ScaledMetric(relativeTo: .title2) private var tileTextSize: CGFloat = 26
    #else
    @ScaledMetric(relativeTo: .title2) private var tileTextSize: CGFloat = 29
    #endif

    private var groups: [String] {
        code.split(whereSeparator: { $0 == "-" || $0.isWhitespace }).map(String.init)
    }

    private var mismatchHint: LocalizedStringKey {
        registers ? "pairing.codes.mismatch.hint" : "guest.codes.mismatch.hint"
    }

    var body: some View {
        VStack(spacing: 14) {
            DeviceConnectionDiagram(localName: DeviceConnectionDiagram.localDeviceLabel, peerName: peerName,
                                    peerSymbol: peerSymbol, state: confirmed ? .connected : .unconfirmed)
            Text("pairing.verification.code").font(.caption).tracking(0.8).foregroundStyle(JIKAStyle.muted)
            ViewThatFits(in: .horizontal) {
                tileRows(columns: 3)
                tileRows(columns: 2)
                tileRows(columns: 1)
            }
            .accessibilityElement(children: .ignore)
            .privacySensitive()
            .accessibilityLabel("pairing.verification.code")
            .accessibilityValue(groups.joined(separator: " "))
            .accessibilityIdentifier(identifier)
            Text(.pairingCompareDevicePrompt(peerName))
                #if os(iOS)
                .font(.title3.weight(.bold))
                #else
                .font(.headline)
                #endif
                .foregroundStyle(JIKAStyle.ink)
            Text("pairing.compare.remotely.hint")
                .font(.footnote).foregroundStyle(JIKAStyle.muted)
            if !confirmed && showsMismatchHint {
                Label(mismatchHint, systemImage: "exclamationmark.shield")
                    .font(.footnote).foregroundStyle(JIKAStyle.warning)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10).padding(.vertical, 8)
                    .background(JIKAStyle.warning.opacity(0.1), in: RoundedRectangle(cornerRadius: JIKAStyle.insetRadius))
                    .accessibilityIdentifier(identifier + ".mismatchHint")
            }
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
            Text("pairing.codes.mismatch")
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

struct OwnFingerprintRow: View {
    @ObservedObject var model: SessionModel

    var body: some View {
        let value = model.identityError == nil && !model.ownFingerprint.isEmpty
            ? model.ownFingerprint : L("status.unavailable")
        Fingerprint(label: L("pairing.fingerprint.local"), value: value)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("pairing.fingerprint.local")
            .accessibilityValue(Text(verbatim: groupedFingerprint(value)))
            .accessibilityIdentifier("settings.device.fingerprint")
    }
}

struct Fingerprint: View {
    let label: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: label).foregroundStyle(JIKAStyle.muted).font(.caption)
            Text(verbatim: groupedFingerprint(value))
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
            TextField(showsPasteButton ? L(.actionPasteNamed(title)) : title, text: $text, axis: .vertical)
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
            Label(copied ? L("clipboard.copied") : title, systemImage: copied ? "checkmark" : "doc.on.doc")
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
