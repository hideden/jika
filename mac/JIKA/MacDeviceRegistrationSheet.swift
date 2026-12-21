import AppKit
import Combine
import SwiftUI

@MainActor
struct MacDeviceRegistrationSheet: View {
    @ObservedObject var model: SessionModel
    @Environment(\.dismiss) private var dismiss
    @State private var method: KeyRegistrationMethod?
    @State private var needsInvitation = false
    @State private var exchange: HandshakeRegistration?
    @State private var exchangeState: HandshakeRegistration.State?
    @State private var issueError: String?
    @State private var editingServer = false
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

    private var canUseServer: Bool {
        model.canRegisterByHandshake && model.signalBook.receiver != nil
    }

    private var canIssue: Bool {
        method != nil && needsInvitation && model.identityError == nil &&
            (canUseServer || (model.canSetUpPush && model.pushDeviceTokenAvailable))
    }

    private func issue(_ method: KeyRegistrationMethod, pushOnly: Bool = false) {
        exchange?.cancel()
        exchange = nil
        exchangeState = nil
        issueError = nil
        needsInvitation = false
        knownDevices = Set(model.registeredPeerFingerprints)
        if !pushOnly && canUseServer {
            do { exchange = try model.issueHandshake(method: method) }
            catch { issueError = error.localizedDescription }
        } else if model.canSetUpPush {
            switch method {
            case .qr: model.issueMacRegistrationQR()
            case .code: model.issueMacRegistrationCode()
            }
        }
    }

    private func reset() {
        exchange?.cancel()
        exchange = nil
        exchangeState = nil
        issueError = nil
        model.cancelKeyRegistration()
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
        if method == .qr, (model.pushPairingQR != nil || exchangeState == .inviting), !model.registrationComplete,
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
                        reset()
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
            issue(method)
        }
        .onReceive(exchange?.$state.eraseToAnyPublisher() ?? Empty().eraseToAnyPublisher()) { value in
            exchangeState = value
            if value == .handedToPush { exchange = nil }
        }
        .onDisappear { reset() }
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
            if model.canUseRegistrationInvite && model.registeredPeerFingerprints.count < PairingIdentity.maximumPeers {
                Button("handshake.next") { reset(); needsInvitation = true }
                    .accessibilityIdentifier("handshake.next")
            }
        } else if let exchange, exchangeState != .handedToPush {
            if exchangeState == .inviting {
                let invite = exchange.invitation
                invitationContent(method, token: invite.code, kind: .handshake, deadline: invite.expires,
                                  endpoint: invite.card.endpoint, includesPush: invite.push != nil)
                if invite.push == nil, model.registrationPushDestination != nil {
                    Button("registration.reissue.with.push") { issue(method) }
                        .accessibilityIdentifier("registration.reissue.with.push")
                }
            } else {
                HandshakeProgress(registration: exchange, restart: { reset(); needsInvitation = true }, done: { dismiss() },
                    usePushOnly: model.registrationPushDestination == nil ? nil : { issue(method, pushOnly: true) })
            }
        } else if let issueError {
            Text(verbatim: issueError).foregroundStyle(JIKAStyle.danger).textSelection(.enabled)
            reissue(method)
            if model.registrationPushDestination != nil {
                Button("registration.new.push.only") { issue(method, pushOnly: true) }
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
        } else if model.canRegisterByHandshake && model.signalBook.receiver == nil && !model.canSetUpPush {
            Text("handshake.listen.first")
            Button("handshake.configure") { editingServer = true }
                .sheet(isPresented: $editingServer) { HandshakeServerEditor(model: model) }
            if model.signalBook.configuredReceiver != nil {
                Button("signal.start") {
                    do { try model.setExchangeListening(true) }
                    catch { issueError = error.localizedDescription }
                }
            }
        } else if !canUseServer && model.canSetUpPush && !model.pushDeviceTokenAvailable {
            if let reason = model.pushStatus {
                Text(reason).foregroundStyle(JIKAStyle.danger).textSelection(.enabled)
                Button("push.registration.retry") { MacConnectionNotice.registerForPush(from: .retry) }
            } else {
                ProgressView("push.mac.registering")
            }
        } else if let token = method == .qr ? model.pushPairingQR : model.registrationCode {
            invitationContent(method, token: token, kind: .keyRegistration, deadline: model.registrationDeadline,
                              endpoint: nil, includesPush: true)
        } else if model.personalPairing != nil {
            Text("pairing.device.in.progress")
        } else if model.phase != .idle && model.phase != .ended {
            Text("invitation.disconnect.first")
        } else if !model.canUseRegistrationInvite || needsInvitation {
            ProgressView("invitation.preparing")
        } else {
            reissue(method)
        }
    }

    @ViewBuilder private func invitationContent(_ method: KeyRegistrationMethod, token: String, kind: SignalQR.Kind,
                                                 deadline: Date?, endpoint: URL?, includesPush: Bool) -> some View {
        if method == .qr {
            HStack(alignment: .center, spacing: 20) {
                SignalQRDisplay(token: token, kind: kind)
                    .frame(width: qrSide, height: qrSide).privacySensitive()
                VStack(alignment: .leading, spacing: 11) {
                    guide(1, L("device.add.open.app.hint"))
                    guide(2, L("pairing.scan.add.mac.hint"))
                    guide(3, endpoint == nil ? L("pairing.qr.result.hint") : L("handshake.compare.hint"))
                    routeDescription(endpoint, includesPush: includesPush)
                    if let deadline {
                        GuestExchangeCountdown(deadline: deadline, accessibilityName: "pairing.time.remaining",
                                               identifier: "registration.remaining")
                    }
                    if endpoint != nil {
                        CopyButton(title: L("invitation.code.copy"), value: token).accessibilityIdentifier("handshake.copy")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Label(endpoint == nil ? L("qr.scan.waiting") : L("handshake.issue.hint"), systemImage: "clock")
                .foregroundStyle(JIKAStyle.muted)
        } else {
            ScrollView {
                Text(verbatim: token).font(.footnote.monospaced()).textSelection(.enabled).privacySensitive()
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 68)
            CopyButton(title: L("invitation.code.copy"), value: token).accessibilityIdentifier("handshake.copy")
            routeDescription(endpoint, includesPush: includesPush)
            Text(endpoint == nil ? L("connection.code.fingerprint.deadline") : L("handshake.issue.hint"))
                .font(.callout).foregroundStyle(JIKAStyle.muted)
            if let deadline {
                GuestExchangeCountdown(deadline: deadline, accessibilityName: "pairing.time.remaining",
                                       identifier: "registration.remaining")
            }
        }
    }

    @ViewBuilder private func routeDescription(_ endpoint: URL?, includesPush: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            if let endpoint {
                Text(verbatim: endpoint.absoluteString).font(.caption.monospaced()).textSelection(.enabled)
                Text(includesPush ? "registration.both.hint" : "registration.exchange.only")
            } else {
                Text("registration.push.only")
            }
        }
        .font(.callout).multilineTextAlignment(.leading).foregroundStyle(JIKAStyle.muted)
        .fixedSize(horizontal: false, vertical: true)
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
        .disabled(!canUseServer && !(model.canSetUpPush && model.pushDeviceTokenAvailable))
    }
}
