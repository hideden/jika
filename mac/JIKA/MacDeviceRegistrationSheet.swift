import AppKit
import SwiftUI

@MainActor
struct MacDeviceRegistrationSheet: View {
    @ObservedObject var model: SessionModel
    @Environment(\.dismiss) private var dismiss
    @State private var method: KeyRegistrationMethod?
    @State private var needsInvitation = false
    private let openPermissions: ((String) -> Void)?
    private let unregister: ((String) -> Void)?
    // The model only reports that a registration finished, so compare with the devices known when the invitation was issued.
    @State private var knownDevices: Set<String> = []
    @State private var registered: String?
    @State private var confirmingRemoval = false

    init(model: SessionModel, initialMethod: KeyRegistrationMethod? = nil,
         openPermissions: ((String) -> Void)? = nil, unregister: ((String) -> Void)? = nil) {
        self.model = model
        self.openPermissions = openPermissions
        self.unregister = unregister
        _method = State(initialValue: initialMethod)
        _needsInvitation = State(initialValue: initialMethod != nil)
    }

    /// The device a finished registration added. One that registered again adds no entry, so fall back to the peer the registration selected.
    nonisolated static func registeredDevice(known: Set<String>, current: [String], selected: String?) -> String? {
        let added = current.filter { !known.contains($0) }
        if added.count == 1 { return added[0] }
        guard let selected, current.contains(selected), added.isEmpty || added.contains(selected) else { return nil }
        return selected
    }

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
                    .accessibilityLabel("pairing.method.back")
                }
                ConnectionGlyph(systemName: method == .code ? "doc.on.clipboard" : "qrcode", tint: JIKAStyle.accent)
                Text("device.add").font(.title3.weight(.semibold)).foregroundStyle(JIKAStyle.ink)
                Spacer()
                Button("action.close") { dismiss() }.keyboardShortcut(.cancelAction)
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
            knownDevices = Set(model.registeredPeerFingerprints)
            switch method {
            case .qr: model.issueMacRegistrationQR()
            case .code: model.issueMacRegistrationCode()
            }
        }
        // Keep the answer from the moment of completion: the selected peer can change afterwards.
        .onChange(of: model.registrationComplete) { _, complete in
            registered = complete ? newlyRegistered : nil
        }
    }

    private var newlyRegistered: String? {
        Self.registeredDevice(known: knownDevices, current: model.registeredPeerFingerprints, selected: model.peerFingerprint)
    }

    @ViewBuilder private func invitation(_ method: KeyRegistrationMethod) -> some View {
        if model.registrationComplete {
            if let device = registered ?? newlyRegistered {
                completion(device)
            } else {
                Label("pairing.device.registered", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(JIKAStyle.accentText)
            }
        } else if model.registrationFingerprintCheck != nil {
            RegistrationFingerprintConfirmation(model: model) {
                self.method = nil
                needsInvitation = false
            }
        } else if let error = model.registrationError {
            Text(error).foregroundStyle(JIKAStyle.danger).textSelection(.enabled)
            reissue(method)
        } else if model.registrationBusy {
            ProgressView("pairing.device.in.progress")
        } else if let error = model.identityError {
            Text(error).foregroundStyle(JIKAStyle.danger).textSelection(.enabled)
            Button("pairing.device.keys.reload") { model.loadIdentity() }
        } else if !model.pushDeviceTokenAvailable {
            if let reason = model.pushStatus {
                Text(reason).foregroundStyle(JIKAStyle.danger).textSelection(.enabled)
                Button("push.registration.retry") { MacConnectionNotice.registerForPush(from: .retry) }
            } else {
                ProgressView("push.mac.registering")
            }
        } else if method == .qr, let qr = model.pushPairingQR {
            HStack(alignment: .center, spacing: 20) {
                SignalQRDisplay(token: qr, kind: .keyRegistration)
                    .frame(width: qrSide, height: qrSide)
                VStack(alignment: .leading, spacing: 11) {
                    guide(1, L("device.add.open.app.hint"))
                    guide(2, L("pairing.scan.add.mac.hint"))
                    guide(3, L("pairing.qr.result.hint"))
                    if let deadline = model.registrationDeadline {
                        GuestExchangeCountdown(deadline: deadline, accessibilityName: "pairing.time.remaining",
                                               identifier: "registration.remaining")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Label("qr.scan.waiting", systemImage: "clock").foregroundStyle(JIKAStyle.muted)
        } else if method == .code, let code = model.registrationCode {
            ScrollView {
                Text(verbatim: code).font(.footnote.monospaced()).textSelection(.enabled)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 68)
            CopyButton(title: L("invitation.code.copy"), value: code)
            Text("connection.code.fingerprint.deadline")
                .font(.callout).foregroundStyle(JIKAStyle.muted)
            if let deadline = model.registrationDeadline {
                GuestExchangeCountdown(deadline: deadline, accessibilityName: "pairing.time.remaining",
                                       identifier: "registration.remaining")
            }
        } else if model.personalPairing != nil {
            Text("pairing.device.in.progress")
        } else if model.phase != .idle && model.phase != .ended {
            Text("invitation.disconnect.first")
        } else if !model.canSetUpPush || needsInvitation {
            ProgressView("invitation.preparing")
        } else {
            reissue(method)
        }
    }

    /// Names the device and leads to its permissions, which a new registration leaves all off.
    private func completion(_ fingerprint: String) -> some View {
        let name = model.rememberedDisplayName(for: fingerprint)
            ?? model.deviceListPeople.lazy.compactMap { $0.devices.first { $0.id == fingerprint }?.displayName }.first
            ?? L(.deviceGeneratedName(String(fingerprint.prefix(8))))
        let start = groupedFingerprint(String(fingerprint.prefix(16)))
        let services = model.receiverServices(for: fingerprint)
        // A device that registers again keeps what it was allowed before.
        let hasGrants = services.terminalEnabled || services.screenEnabled || model.browserAllowed(for: fingerprint) ||
            model.sharedFolders(for: fingerprint).contains { $0.access != .off }
        return HStack(alignment: .top, spacing: 12) {
            Image(systemName: "checkmark.circle").font(.system(size: 24))
                .foregroundStyle(JIKAStyle.accentText).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(.pairingDeviceRegisteredNamed(name))
                    .font(.system(size: 15, weight: .bold)).foregroundStyle(JIKAStyle.ink)
                    .accessibilityIdentifier("registration.completed.name")
                Text(hasGrants ? L(.pairingDeviceRegisteredKeptAllowed(start)) : L(.pairingDeviceRegisteredNoneAllowed(start)))
                    .font(.system(size: 12)).foregroundStyle(JIKAStyle.muted)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 12) {
                    if let openPermissions {
                        Button("permissions.set.up") { openPermissions(fingerprint) }
                            .buttonStyle(JIKAPrimaryButtonStyle(toolbar: true))
                            .keyboardShortcut(.defaultAction)
                            .accessibilityIdentifier("registration.completed.permissions")
                    }
                    if unregister != nil {
                        Button { confirmingRemoval = true } label: {
                            Text("pairing.unpair.unrecognized").font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(JIKAStyle.accentText).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("registration.completed.unregister")
                    }
                }
                .padding(.top, 6)
            }
        }
        .multilineTextAlignment(.leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .confirmationDialog(L(.pairingUnpairNamedPrompt(name)), isPresented: $confirmingRemoval, titleVisibility: .visible) {
            Button("pairing.unpair", role: .destructive) { unregister?(fingerprint) }
            Button("action.cancel", role: .cancel) {}
        } message: {
            Text(.pairingUnpairFingerprintWarning(String(fingerprint.prefix(8))))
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
        Button(method == .qr ? L("qr.code.renew") : L("invitation.code.create")) {
            needsInvitation = true
        }
        .disabled(!model.canSetUpPush || !model.pushDeviceTokenAvailable)
    }
}
