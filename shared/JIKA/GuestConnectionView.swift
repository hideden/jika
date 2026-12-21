#if os(macOS)
import AppKit
#endif
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import Vision

@MainActor
struct GuestConnectionView: View {
    let hosting: Bool
    let stunURL: String?
    private let method: GuestExchangeMethod
    private var isJoiningInvitation: Bool { !hosting && method != .manual }
    private let retained: Bool
    private let onReturn: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model: GuestConnectionModel
    @State private var isClosing = false
    @State private var guestCode = ""
    @State private var submittingCode = false

    init(hosting: Bool, stunURL: String?, method: GuestExchangeMethod,
         retainedModel: GuestConnectionModel? = nil, onReturn: (() -> Void)? = nil) {
        self.hosting = hosting
        self.stunURL = stunURL
        self.method = method
        self.onReturn = onReturn
        retained = retainedModel != nil
        _model = StateObject(wrappedValue: retainedModel ?? GuestConnectionModel(method: method))
    }

    var body: some View {
        Group {
            #if os(iOS)
            if isJoiningInvitation {
                phoneInvitationExchange
            } else if !hosting, model.phase == .connected {
                ScreenStreamPage(screen: model)
            } else {
                exchange
            }
            #else
            exchange
            #endif
        }
        #if os(macOS)
        .frame(minWidth: onReturn == nil ? 440 : nil, idealWidth: onReturn == nil ? 580 : nil, maxWidth: .infinity,
               minHeight: onReturn == nil ? 450 : nil, idealHeight: onReturn == nil ? 600 : nil, maxHeight: .infinity)
        .background(JIKAStyle.canvas)
        #endif
        .background(alignment: .bottomTrailing) {
            if !retained {
                TransportView(transport: model.transport)
                    .id(ObjectIdentifier(model.transport))
                    .frame(width: 1, height: 1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .onAppear { isClosing = false }
        .onDisappear { endPresentation() }
    }

    #if os(iOS)
    private var phoneInvitationExchange: some View {
        PhoneQRExchangeSheet(title: L("guest.connect.action"), onClose: close) {
            if model.phase == .connected {
                Label("guest.connection.established", systemImage: "checkmark.circle")
            } else {
                steps
                if let message = model.errorMessage {
                    guestError(message)
                }
                if retained && model.phase != .idle && model.phase != .ended {
                    Button("guest.session.end", role: .destructive) {
                        isClosing = true
                        model.stop()
                        close()
                    }
                }
            }
        }
    }
    #endif

    private var exchange: some View {
        VStack(spacing: 0) {
            if onReturn == nil {
                HStack {
                    #if os(macOS)
                    HStack(spacing: 10) {
                        ConnectionGlyph(systemName: method.symbol, tint: JIKAStyle.accent)
                        Text(verbatim: presentationTitle)
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(JIKAStyle.ink)
                            .accessibilityAddTraits(.isHeader)
                    }
                    #else
                    Label(presentationTitle, systemImage: method.symbol)
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)
                    #endif
                    Spacer()
                    if retained && isJoiningInvitation && model.phase != .idle && model.phase != .ended {
                        Button("action.end", role: .destructive) {
                            isClosing = true
                            model.stop()
                            close()
                        }
                        .accessibilityLabel("guest.session.end")
                    }
                    Button(retained ? L("action.back") : L("action.close")) {
                        close()
                    }
                        .keyboardShortcut(.cancelAction)
                        .accessibilityIdentifier("guest.close")
                }
                .padding()
                #if os(macOS)
                .background(JIKAStyle.surface)
                #endif
                Divider()
            }
            if model.phase == .connected && !model.isHost {
                if retained && isJoiningInvitation {
                    Label("guest.connection.established", systemImage: "checkmark.circle")
                        .padding()
                } else {
                    #if os(macOS)
                    if let terminal = model.terminalSession {
                        MacGuestViewerTools(terminal: terminal, guest: model)
                    } else { viewer }
                    #else
                    viewer
                    #endif
                }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        if method == .manual && model.phase != .connected {
                            #if os(macOS)
                            if hosting { ManualGuestHostSteps(model: model, stunURL: stunURL) }
                            else { ManualGuestViewerSteps(model: model, stunURL: stunURL) }
                            #endif
                        } else {
                            steps
                        }
                        if (method != .manual || hosting), let message = model.errorMessage {
                            guestError(message)
                        }
                    }
                    .padding([.horizontal, .bottom], 20)
                    .padding(.top, exchangeTopPadding)
                    .frame(maxWidth: 600)
                    .frame(maxWidth: .infinity)
                }
            }
        }
    }

    private var exchangeTopPadding: CGFloat {
        #if os(macOS)
        if hosting && method == .qr && model.phase == .hostInvitation { return 8 }
        #endif
        return 20
    }

    private var presentationTitle: String {
        if hosting { return method == .manual ? L("guest.connect.with.code") : method.hostTitle }
        if model.phase == .connected { return model.peerDisplayName ?? L("guest.screen.sharing") }
        switch method {
        case .manual: return L("guest.connect.with.code")
        case .qr: return L("guest.connect.with.qr")
        case .code: return method.startTitle
        }
    }

    @ViewBuilder
    private var steps: some View {
        switch model.phase {
        case .idle:
            if hosting {
                ProgressView("guest.invitation.preparing")
            } else if method == .code {
                guestCodeEntry
            } else {
                GuestCodeInput(kind: .keyGuest, title: L("guest.scan.mac.invitation"), label: L("qr.contents"),
                               startsScanning: true) { code, source in
                    guard !isClosing else { return }
                    await model.joinGuestKeyInvitation(code, source: source, stunURL: stunURL)
                }
            }
        case .hostInvitation:
            if let invite = model.keyInvitation {
                if invite.method == .code {
                    heading(L("guest.invitation.code.field"))
                    CopyButton(title: L("invitation.code.copy"), value: invite.qr)
                        .accessibilityIdentifier("guest.code.copy")
                    Text("guest.share.code.hint")
                        .font(.callout).foregroundStyle(JIKAStyle.muted)
                    DisclosureGroup("invitation.code.show") {
                        Text(verbatim: invite.qr)
                            .font(.footnote.monospaced()).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .clickableHeader()
                    GuestExchangeCountdown(deadline: invite.expires, accessibilityName: "invitation.code.expires.in",
                                           identifier: "guest.code.host.remaining")
                } else {
                    SignalQRDisplay(token: invite.qr, kind: .keyGuest)
                        #if os(macOS)
                        .containerRelativeFrame(.vertical) { height, _ in
                            min(SignalQRDisplay.maximumSide, max(1, height - exchangeTopPadding))
                        }
                        #endif
                    CopyButton(title: L("qr.contents.copy"), value: invite.qr)
                    Text("guest.scan.on.device.hint")
                        .font(.callout).foregroundStyle(JIKAStyle.muted)
                    GuestExchangeCountdown(deadline: invite.expires, accessibilityName: "qr.code.expires.in",
                                           identifier: "guest.qr.host.remaining")
                }
            } else {
                ProgressView("guest.connection.waiting")
            }
        case .viewerOffer:
            BusyRow(text: L("exchange.mac.waiting"))
            // The Mac decides first; this device's buttons come in the next step.
            if model.requiresComparison { comparison(required: true, decides: false) }
        case .hostApproval:
            heading(L("guest.approve.connection"))
            comparison(required: true)
            PairingDecisionButtons(title: L("guest.codes.match.allow"), confirmIdentifier: "guest.approve.host",
                                   cancelIdentifier: "guest.approve.reject", confirm: approve, cancel: reject)
                .disabled(model.comparisonCode == nil)
        case .hostAnswer:
            ProgressView("guest.connecting")
            if model.requiresComparison { comparison(required: true) }
        case .viewerApproval:
            heading(L("connection.mac.confirm"))
            comparison(required: true)
            PairingDecisionButtons(title: L("guest.codes.match.connect"), confirmIdentifier: "guest.approve.viewer",
                                   cancelIdentifier: "guest.approve.reject", confirm: approve, cancel: reject)
                .disabled(model.comparisonCode == nil)
        case .preparing:
            ProgressView("connection.code.preparing")
        case .connecting:
            DeviceConnectionDiagram(localName: DeviceConnectionDiagram.localDeviceLabel,
                                    peerName: model.peerDisplayName ?? L("device.remote.mac"), state: .waiting)
            BusyRow(text: L("connection.mac.connecting"))
            comparison()
        case .connected:
            #if os(macOS)
            MacGuestServices(guest: model)
            ConnectionDetailsButton { ConnectionDetailsView(guest: model) }
            comparison()
            #endif
        case .ended:
            heading(L("guest.session.ended.title"))
        }
    }

    private var guestCodeEntry: some View {
        VStack(alignment: .leading, spacing: 14) {
            InvitationPastePanel(title: L("invitation.code.paste"), guidance: L("exchange.mac.paste.to.verify"),
                                 identifier: "guest.code.paste", onPaste: joinInvitation)
            ExchangeInstructions(steps: [
                L("guest.remote.open.invitation.hint"),
                L("exchange.received.code.placeholder"),
                L("pairing.compare.codes.hint")
            ])
            DisclosureGroup("exchange.code.enter") {
                TokenInput(title: L("guest.invitation.code.title"), text: $guestCode, identifier: "guest.code.input", showsPasteButton: false)
                Button("pairing.code.verify") { joinInvitation(guestCode) }
                    .buttonStyle(JIKASecondaryButtonStyle())
                    .disabled(guestCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("guest.code.submit")
            }
            .clickableHeader()
        }
        .disabled(submittingCode)
    }

    private func joinInvitation(_ value: String) {
        let token = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty, !isClosing, !submittingCode else { return }
        submittingCode = true
        Task {
            defer { submittingCode = false }
            guard !isClosing else { return }
            await model.joinGuestKeyInvitation(token, source: .transferred, stunURL: stunURL, method: .code)
        }
    }

    private func guestError(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("connection.failed.title", systemImage: "exclamationmark.circle")
                .font(.headline)
            DisclosureGroup("error.details") {
                Text(verbatim: message).font(.callout).textSelection(.enabled)
                    .accessibilityIdentifier("guest.error")
            }
            .clickableHeader()
        }
        .foregroundStyle(JIKAStyle.danger)
    }

    private var viewer: some View {
        VStack(spacing: 0) {
            ScreenStreamView(model: model)
            if model.comparisonCode != nil {
                comparison().padding()
            }
        }
    }

    @ViewBuilder
    private func comparison(required: Bool = false, decides: Bool = true) -> some View {
        if let code = model.comparisonCode {
            if required {
                comparisonDetails(code, decides: decides)
            } else {
                DisclosureGroup("pairing.verification.code.show") { comparisonDetails(code, decides: decides).padding(.top, 6) }
                    .clickableHeader()
            }
        }
    }

    private func comparisonDetails(_ code: String, decides: Bool) -> some View {
        PairingCodePanel(code: code, peerName: model.peerDisplayName ?? (hosting ? L("guest.device") : L("device.remote.mac")),
                         peerSymbol: hosting ? "rectangle.connected.to.line.below" : "desktopcomputer",
                         identifier: "guest.comparison", confirmed: [GuestConnectionModel.Phase.hostAnswer, .connecting, .connected].contains(model.phase),
                         showsMismatchHint: decides)
    }

    private func heading(_ title: String) -> some View {
        Text(title).font(.headline).accessibilityAddTraits(.isHeader)
    }

    private func approve() {
        Task {
            guard !isClosing else { return }
            await model.approve(stunURL: stunURL)
        }
    }

    private func reject() {
        isClosing = true
        model.stop()
        close()
    }

    private func close() {
        endPresentation()
        if let onReturn { onReturn() } else { dismiss() }
    }

    private func endPresentation() {
        isClosing = true
        if !retained { model.stop() }
    }
}

#if os(macOS)
@MainActor
private struct MacGuestViewerTools: View {
    @ObservedObject var terminal: SessionModel
    @ObservedObject var guest: GuestConnectionModel
    @State private var tool: Tool?
    private enum Tool { case terminal, screen }

    var body: some View {
        VStack(spacing: 0) {
            if tool != .screen {
                HStack {
                    if tool == .terminal {
                        Button("action.back", systemImage: "chevron.backward") { tool = nil }
                    } else {
                        if terminal.remoteTerminalAllowed {
                            TerminalLaunchButton(model: terminal) { tool = .terminal }
                        }
                        if guest.remoteScreenAvailable {
                            Button("screen.sharing.open", systemImage: "display") { tool = .screen }
                        }
                        if !guest.remoteScreenAvailable && !terminal.remoteTerminalAllowed {
                            Text("guest.mac.permission.pending").foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                }
                .padding(10)
            }
            switch tool {
            case .terminal:
                RemoteTerminalPane(model: terminal)
            case .screen:
                ScreenStreamView(model: guest, onReturn: { tool = nil })
            case nil:
                Spacer()
            }
        }
        .onChange(of: terminal.remoteTerminalAllowed) { _, allowed in
            if !allowed, tool == .terminal { tool = nil }
        }
        .onChange(of: guest.remoteScreenAvailable) { _, allowed in
            if !allowed, tool == .screen { tool = nil }
        }
    }
}

#endif

@MainActor
private struct GuestCodeInput: View {
    let kind: SignalQR.Kind
    let title: String
    let label: String
    let receive: (String, GuestConnectionModel.Source) async -> Void
    @State private var scanning: Bool
    @State private var importing = false
    @State private var readingImages = false
    @State private var submitting = false
    @State private var importTask: Task<Void, Never>?
    @State private var pastedCode = ""
    @State private var imageError: String?
    @State private var imageAssembler: SignalQR.Assembler

    init(kind: SignalQR.Kind, title: String, label: String, startsScanning: Bool = false,
         receive: @escaping (String, GuestConnectionModel.Source) async -> Void) {
        self.kind = kind
        self.title = title
        self.label = label
        self.receive = receive
        _scanning = State(initialValue: startsScanning)
        _imageAssembler = State(initialValue: SignalQR.Assembler(kind: kind))
    }

    var body: some View {
        input
            .fileImporter(isPresented: $importing, allowedContentTypes: [.image], allowsMultipleSelection: true) { result in
                importTask = Task { await readImages(result) }
            }
            .onDisappear { importTask?.cancel() }
    }

    #if os(iOS)
    private var input: some View {
        VStack(spacing: 16) {
            if scanning {
                PhoneInvitationScanner(kind: kind, instruction: L("guest.scan.mac.invitation.hint")) { code in
                    scanning = false
                    submit(code, source: .directCamera)
                }
                Button("qr.use.image.or.code") { scanning = false }
                    .font(.callout)
            } else if submitting {
                ProgressView("guest.invitation.reading")
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    Button("camera.scan", systemImage: "qrcode.viewfinder") { scanning = true }
                        .disabled(readingImages || submitting)
                        .accessibilityIdentifier("guest.input.direct")
                    transferredInput
                }
            }
        }
    }
    #else
    private var input: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            if scanning {
                SignalQRReader(kind: kind, cameraHeight: 240) { code, _ in
                    scanning = false
                    submit(code, source: .directCamera)
                }
                Button("camera.close") { scanning = false }
            } else {
                Button("qr.scan.peer.screen", systemImage: "qrcode.viewfinder") { scanning = true }
                    .buttonStyle(JIKAPrimaryButtonStyle())
                    .disabled(readingImages || submitting)
                    .accessibilityIdentifier("guest.input.direct")
                Text("qr.scan.nearby.hint")
                    .font(.footnote).foregroundStyle(.secondary)
                transferredInput
            }
        }
    }
    #endif

    @ViewBuilder
    private var transferredInput: some View {
        Text("qr.received.image.or.code").font(.subheadline.weight(.semibold))
        Button("qr.image.open", systemImage: "photo") { importing = true }
            .disabled(readingImages || submitting)
            .accessibilityIdentifier("guest.input.image")
        if readingImages {
            ProgressView("qr.image.reading")
        } else if let imageError {
            Text(imageError).font(.callout).foregroundStyle(JIKAStyle.danger)
        }
        if imageAssembler.receivedCount > 0 {
            HStack {
                Text(.qrScanProgress(imageAssembler.receivedCount, imageAssembler.totalCount))
                    .font(.footnote.monospacedDigit())
                Button("qr.image.start.over") {
                    imageAssembler = SignalQR.Assembler(kind: kind)
                    imageError = nil
                }
            }
        }
        TokenInput(title: label, text: $pastedCode)
            .disabled(readingImages || submitting)
        Button("exchange.code.read.pasted") {
            submit(pastedCode.trimmingCharacters(in: .whitespacesAndNewlines), source: .transferred)
        }
        .buttonStyle(.bordered)
        .disabled(readingImages || submitting || pastedCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        .accessibilityIdentifier("guest.input.paste")
    }

    private func submit(_ code: String, source: GuestConnectionModel.Source) {
        guard !submitting else { return }
        submitting = true
        Task {
            await receive(code, source)
            submitting = false
        }
    }

    private func readImages(_ result: Result<[URL], Error>) async {
        readingImages = true
        imageError = nil
        defer { readingImages = false }
        do {
            let urls = try result.get()
            guard !urls.isEmpty else { return }
            let worker = Task.detached(priority: .userInitiated) { try GuestQRImageImport.read(urls) }
            let frames = try await withTaskCancellationHandler {
                try await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled else { return }
            var frameError: Error?
            for frame in frames {
                do {
                    if let code = try imageAssembler.add(frame) {
                        imageAssembler = SignalQR.Assembler(kind: kind)
                        submit(code, source: .transferred)
                        return
                    }
                } catch {
                    frameError = error
                }
            }
            if let frameError { imageError = frameError.localizedDescription }
            else if frames.isEmpty { imageError = L("qr.image.no.code") }
        } catch {
            if !Task.isCancelled { imageError = error.localizedDescription }
        }
    }
}

private enum GuestQRImageImport {
    static func read(_ urls: [URL]) throws -> [String] {
        try urls.flatMap { url -> [String] in
            try Task.checkCancellation()
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 2400
                  ] as CFDictionary) else { return [] }
            let request = makeQRBarcodeRequest()
            try VNImageRequestHandler(cgImage: image).perform([request])
            return request.results?.compactMap(\.payloadStringValue) ?? []
        }
    }
}
