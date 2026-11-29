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
        _model = StateObject(wrappedValue: retainedModel ?? GuestConnectionModel())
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
        PhoneQRExchangeSheet(title: L("ゲストとして接続"), onClose: close) {
            if model.phase == .connected {
                Label("接続しました", systemImage: "checkmark.circle")
            } else {
                steps
                if let message = model.errorMessage {
                    guestError(message)
                }
                if retained && model.phase != .idle && model.phase != .ended {
                    Button("ゲスト接続を終了", role: .destructive) {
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
                        Button("終了", role: .destructive) {
                            isClosing = true
                            model.stop()
                            close()
                        }
                        .accessibilityLabel("ゲスト接続を終了")
                    }
                    Button(retained ? L("戻る") : L("閉じる")) {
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
                    Label("接続しました", systemImage: "checkmark.circle")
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
                    .padding(20)
                    .frame(maxWidth: 600)
                    .frame(maxWidth: .infinity)
                }
            }
        }
    }

    private var presentationTitle: String {
        if hosting { return method == .manual ? L("手動でゲスト接続") : method.hostTitle }
        if model.phase == .connected { return model.peerDisplayName ?? L("ゲストの画面共有") }
        switch method {
        case .manual: return L("手動でゲスト接続")
        case .qr: return L("QRでゲスト接続")
        case .code: return method.startTitle
        }
    }

    @ViewBuilder
    private var steps: some View {
        switch model.phase {
        case .idle:
            if hosting {
                ProgressView("ゲスト招待を準備中")
            } else if method == .code {
                guestCodeEntry
            } else {
                GuestCodeInput(kind: .keyGuest, title: L("Mac のゲスト招待を読み取る"), label: L("QR の内容"),
                               startsScanning: true) { code, source in
                    guard !isClosing else { return }
                    await model.joinGuestKeyInvitation(code, source: source, stunURL: stunURL)
                }
            }
        case .hostInvitation:
            if let invite = model.keyInvitation {
                if invite.method == .code {
                    heading(L("ゲスト用の招待コード"))
                    CopyButton(title: L("招待コードをコピー"), value: invite.qr)
                        .accessibilityIdentifier("guest.code.copy")
                    Text("ゲストにコードを送り、JIKA の「ゲストとして接続」で貼り付けてもらってください。")
                        .font(.callout).foregroundStyle(JIKAStyle.muted)
                    DisclosureGroup("招待コードを表示") {
                        Text(verbatim: invite.qr)
                            .font(.footnote.monospaced()).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    GuestExchangeCountdown(deadline: invite.expires, accessibilityName: "招待コードの残り時間",
                                           identifier: "guest.code.host.remaining")
                } else {
                    SignalQRDisplay(token: invite.qr, kind: .keyGuest)
                    CopyButton(title: L("QR の内容をコピー"), value: invite.qr)
                    Text("ゲストの端末で「ゲストとして接続」を開き、この QR を読み取ります。")
                        .font(.callout).foregroundStyle(JIKAStyle.muted)
                    GuestExchangeCountdown(deadline: invite.expires, accessibilityName: "QR の残り時間",
                                           identifier: "guest.qr.host.remaining")
                }
            } else {
                ProgressView("ゲストの接続を受け付けています")
            }
        case .viewerOffer:
            BusyRow(text: L("Mac からの返答を待っています"))
            if model.requiresComparison { comparison(required: true) }
        case .hostApproval:
            heading(L("ゲストとの接続を承認"))
            comparison(required: true)
            PairingDecisionButtons(title: L("一致している — 接続を許可"), confirmIdentifier: "guest.approve.host",
                                   cancelIdentifier: "guest.approve.reject", confirm: approve, cancel: reject)
                .disabled(model.comparisonCode == nil)
        case .hostAnswer:
            ProgressView("ゲストと接続中")
            if model.requiresComparison { comparison(required: true) }
        case .viewerApproval:
            heading(L("Mac との接続を確認"))
            comparison(required: true)
            PairingDecisionButtons(title: L("一致している — 接続する"), confirmIdentifier: "guest.approve.viewer",
                                   cancelIdentifier: "guest.approve.reject", confirm: approve, cancel: reject)
                .disabled(model.comparisonCode == nil)
        case .preparing:
            ProgressView("接続コードを準備中")
        case .connecting:
            DeviceConnectionDiagram(localName: DeviceConnectionDiagram.localDeviceLabel,
                                    peerName: model.peerDisplayName ?? L("相手の Mac"), state: .waiting)
            BusyRow(text: L("Mac と接続中"))
            comparison()
        case .connected:
            #if os(macOS)
            MacGuestServices(guest: model)
            ConnectionDetailsButton { ConnectionDetailsView(guest: model) }
            comparison()
            #endif
        case .ended:
            heading(L("ゲスト接続が終了しました"))
        }
    }

    private var guestCodeEntry: some View {
        VStack(alignment: .leading, spacing: 14) {
            InvitationPastePanel(title: L("招待コードを貼り付け"), guidance: L("Mac から届いたコードを貼り付けると、照合に進みます。"),
                                 identifier: "guest.code.paste", onPaste: joinInvitation)
            ExchangeInstructions(steps: [
                L("相手が Mac で「ゲストを招待」を開く"),
                L("届いたコードをここに貼り付け"),
                L("おたがいの画面でコードを照合")
            ])
            DisclosureGroup("コードを入力する") {
                TokenInput(title: L("ゲスト招待コード"), text: $guestCode, identifier: "guest.code.input", showsPasteButton: false)
                Button("照合に進む") { joinInvitation(guestCode) }
                    .buttonStyle(JIKASecondaryButtonStyle())
                    .disabled(guestCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("guest.code.submit")
            }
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
            Label("接続できませんでした", systemImage: "exclamationmark.circle")
                .font(.headline)
            DisclosureGroup("エラーの詳細") {
                Text(verbatim: message).font(.callout).textSelection(.enabled)
                    .accessibilityIdentifier("guest.error")
            }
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
    private func comparison(required: Bool = false) -> some View {
        if let code = model.comparisonCode {
            if required {
                comparisonDetails(code)
            } else {
                DisclosureGroup("照合コードを表示") { comparisonDetails(code).padding(.top, 6) }
            }
        }
    }

    private func comparisonDetails(_ code: String) -> some View {
        PairingCodePanel(code: code, peerName: model.peerDisplayName ?? (hosting ? L("ゲストの端末") : L("相手の Mac")),
                         peerSymbol: hosting ? "rectangle.connected.to.line.below" : "desktopcomputer",
                         identifier: "guest.comparison")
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
                        Button("戻る", systemImage: "chevron.backward") { tool = nil }
                    } else {
                        if terminal.remoteTerminalAllowed {
                            TerminalLaunchButton(model: terminal) { tool = .terminal }
                        }
                        if guest.remoteScreenAvailable {
                            Button("画面共有を開く", systemImage: "display") { tool = .screen }
                        }
                        if !guest.remoteScreenAvailable && !terminal.remoteTerminalAllowed {
                            Text("Macの許可を待っています").foregroundStyle(.secondary)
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
                PhoneInvitationScanner(kind: kind, instruction: L("Mac で「ゲストを招待」を開き、この端末で QR を読み取ります。")) { code in
                    scanning = false
                    submit(code, source: .directCamera)
                }
                Button("画像・コードを使う") { scanning = false }
                    .font(.callout)
            } else if submitting {
                ProgressView("ゲスト招待を読み込み中…")
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    Button("カメラで読み取る", systemImage: "qrcode.viewfinder") { scanning = true }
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
                Button("カメラを閉じる") { scanning = false }
            } else {
                Button("相手のJIKA画面を直接読む", systemImage: "qrcode.viewfinder") { scanning = true }
                    .buttonStyle(JIKAPrimaryButtonStyle())
                    .disabled(readingImages || submitting)
                    .accessibilityIdentifier("guest.input.direct")
                Text("対面で相手が操作している JIKA の QR を、カメラで読み取ります。")
                    .font(.footnote).foregroundStyle(.secondary)
                transferredInput
            }
        }
    }
    #endif

    @ViewBuilder
    private var transferredInput: some View {
        Text("受け取った QR 画像・コード").font(.subheadline.weight(.semibold))
        Button("QR画像を開く", systemImage: "photo") { importing = true }
            .disabled(readingImages || submitting)
            .accessibilityIdentifier("guest.input.image")
        if readingImages {
            ProgressView("QR画像を読み取り中")
        } else if let imageError {
            Text(imageError).font(.callout).foregroundStyle(JIKAStyle.danger)
        }
        if imageAssembler.receivedCount > 0 {
            HStack {
                Text("読み取り済み \(imageAssembler.receivedCount) / \(imageAssembler.totalCount)")
                    .font(.footnote.monospacedDigit())
                Button("やり直す") {
                    imageAssembler = SignalQR.Assembler(kind: kind)
                    imageError = nil
                }
            }
        }
        TokenInput(title: label, text: $pastedCode)
            .disabled(readingImages || submitting)
        Button("貼り付けたコードを読み込む") {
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
            else if frames.isEmpty { imageError = L("画像から QR コードを読み取れませんでした。") }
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
