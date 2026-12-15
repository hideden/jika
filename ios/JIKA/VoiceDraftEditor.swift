import AVFAudio
import Speech
import SwiftUI
import UIKit

private struct VoiceDraftAutoStartKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    var voiceDraftAutoStartsRecording: Bool {
        get { self[VoiceDraftAutoStartKey.self] }
        set { self[VoiceDraftAutoStartKey.self] = newValue }
    }
}

@MainActor
struct VoiceDraftEditor: View {
    let identifierPrefix: String
    var openWithSystemKeyboard = false
    var keyboardScope: TerminalKeyboardPreferences.Scope = .terminal
    var terminalClosedRowLayout: TerminalClosedRowLayout?
    var onControlsHeightChange: (VoiceDraftKeyboardMode, CGFloat) -> Void = { _, _ in }
    let onCancel: () -> Void
    let onInsert: (String) async -> Bool

    @StateObject private var speech = VoiceDraftSpeech()
    @StateObject private var input = VoiceDraftKeyboardTarget()
    @State private var keyboard = VoiceDraftKeyboardMode.closed
    @State private var keyboardHeight = ScreenRepeatKeyboard.initialHeight
    private var placement = DraftPanelPlacement(.voice)
    @State private var measuredPanelHeight: CGFloat = 0
    @State private var inserting = false
    @State private var insertFailed = false
    @State private var hasOpened = false
    @State private var showsEditingCommands = false
    private var panelSize = DraftPanelSize()
    @Environment(\.voiceDraftAutoStartsRecording) private var autoStart
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.viewerCameraEdge) private var cameraEdge

    private struct ControlsLayout: Equatable {
        let mode: VoiceDraftKeyboardMode
        let height: CGFloat
    }

    var body: some View {
        GeometryReader { safeArea in
            editorLayout(panelSafeWidth: safeArea.size.width)
                // The terminal deck already accounts for the areas actually intersecting the keys.
                .ignoresSafeArea(.container, edges: terminalClosedRowLayout == nil ? [] : cameraEdge.union(.bottom))
        }
        .task {
            guard !hasOpened else { return }
            hasOpened = true
            if openWithSystemKeyboard {
                edit(using: .system)
            } else if autoStart {
                await Task.yield()
                if !Task.isCancelled && keyboard == .closed { startRecording() }
            }
        }
        .onDisappear { speech.cancel() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { speech.interrupt() }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { notification in
            if let type = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
               type == AVAudioSession.InterruptionType.began.rawValue {
                speech.audioSessionInterrupted()
            }
        }
        .task(id: inserting) {
            guard inserting else { return }
            defer {
                input.editor?.isSubmitting = false
                inserting = false
            }
            speech.finish()
            await speech.waitUntilFinished()
            guard !Task.isCancelled, !speech.text.isEmpty else { return }
            let sent = await onInsert(speech.text)
            guard !Task.isCancelled else { return }
            if sent {
                // Keep the keyboard, focus and window position for the next draft.
                input.editor?.text = ""
                speech.clearDraft()
            } else {
                insertFailed = true
            }
        }
        .confirmationDialog("keyboard.shortcuts", isPresented: $showsEditingCommands) {
            Button("action.select.all") { input.editingCommand(.a) }
            Button("action.cut") { input.editingCommand(.x) }
            Button("action.copy") { input.editingCommand(.c) }
            Button("action.paste") { input.editingCommand(.v) }
            Button("action.cancel", role: .cancel) {}
        }
    }

    private func editorLayout(panelSafeWidth: CGFloat) -> some View {
        GeometryReader { geometry in
            VStack(spacing: 0) {
                floatingPanel
                    .padding(cameraEdge, max(0, geometry.size.width - panelSafeWidth))
                VStack(spacing: 0) {
                    if keyboard == .custom {
                        let maximumHeight = geometry.size.height * 0.75
                        VoiceDraftInlineKeyboard(target: input, scope: keyboardScope, maximumHeight: maximumHeight,
                            identifier: identifierPrefix + ".customKeyboard",
                            showSystem: { edit(using: .system) }, hide: { edit(using: .closed) },
                            showCommands: { showsEditingCommands = true }, heightChanged: { keyboardHeight = $0 })
                            .frame(height: min(keyboardHeight, maximumHeight))
                    } else {
                        VoiceDraftControlsRow(scope: keyboardScope, input: input.input, keyboardMode: keyboard,
                                              terminalLayout: terminalClosedRowLayout, paste: input.paste,
                                              setKeyboard: edit(using:),
                                              openDictation: toggleRecording, showCommands: { showsEditingCommands = true })
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .disabled(inserting)
                .onGeometryChange(for: ControlsLayout.self) { [keyboard] geometry in
                    ControlsLayout(mode: keyboard, height: geometry.size.height)
                } action: { onControlsHeightChange($0.mode, $0.height) }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
    }

    /// The footer owns its row. Keep the draft inside the remaining keyboard-safe area.
    private var floatingPanel: some View {
        GeometryReader { region in
            let size = region.size
            let margin = DraftPanelBounds.margin
            // Six tenths of the 466 pt Duo cover display, including on its inner display.
            let width = max(0, min(size.width - 2 * margin, 280))
            let naturalHeight = max(panelSize.baseHeight, measuredPanelHeight)
            let maximumHeight = max(0, size.height - 2 * margin)
            let height = min(naturalHeight, maximumHeight)
            let bounds = DraftPanelBounds(region: region.frame(in: .global),
                                          panelSize: CGSize(width: width, height: height))
            ScrollView(.vertical) {
                panel(bounds: bounds)
                    .fixedSize(horizontal: false, vertical: true)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { measuredPanelHeight = $0 }
            }
            .scrollDisabled(naturalHeight <= maximumHeight)
            .scrollDismissesKeyboard(.never)
            .frame(width: width, height: height)
            .modifier(DraftPanelGlass())
            .offset(placement.offset(in: bounds))
        }
    }

    private func panel(bounds: DraftPanelBounds) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 3) {
                Button {
                    speech.cancel()
                    onCancel()
                } label: {
                    Image(systemName: "xmark").font(.body.weight(.medium)).foregroundStyle(.secondary)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("action.close")
                .accessibilityIdentifier(identifierPrefix + ".cancel")

                ZStack(alignment: .topLeading) {
                    VoiceDraftTextField(text: Binding(get: { speech.text }, set: { replaceText($0) }),
                                        mode: keyboard, target: input, identifier: identifierPrefix + ".editor",
                                        userChangedMode: { edit(using: $0) },
                                        movePanel: { placement.move(by: $0, in: bounds) })
                    if speech.text.isEmpty {
                        Text(speech.phase == .listening ? "dictation.listening" : "dictation.draft.tap.to.type")
                            .font(.callout).foregroundStyle(.secondary).lineLimit(2)
                            .padding(.horizontal, 5).padding(.top, 2)
                            .allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(height: panelSize.fieldHeight)
                .background(.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: JIKAStyle.insetRadius))

                Button(action: toggleRecording) {
                    ZStack {
                        Circle().fill(speech.phase == .listening ? JIKAStyle.danger : JIKAStyle.primaryButtonFill)
                        if speech.phase == .preparing || speech.phase == .finishing {
                            ProgressView().controlSize(.small).tint(JIKAStyle.primaryButtonInk)
                        } else {
                            Image(systemName: speech.phase == .listening ? "stop.fill" : "mic.fill")
                                .font(.system(size: 18, weight: .semibold))
                                .foregroundStyle(speech.phase == .listening ? Color.black : JIKAStyle.primaryButtonInk)
                        }
                    }
                    .frame(width: 36, height: 36)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel(microphoneTitle)
                .accessibilityIdentifier(identifierPrefix + ".microphone")
                .disabled(speech.phase == .preparing || speech.phase == .finishing)

                DraftSubmitButton(identifier: identifierPrefix + ".insert", title: L("dictation.draft.insert")) {
                    guard !inserting, !speech.text.isEmpty || speech.phase == .listening else { return }
                    input.commitComposition()
                    input.editor?.isSubmitting = true
                    insertFailed = false
                    inserting = true
                }
                .frame(width: 44, height: 44)
                .disabled(speech.text.isEmpty && speech.phase != .listening)
            }
            if insertFailed {
                Text("dictation.draft.send.failed").font(.footnote).foregroundStyle(.secondary)
                    .padding(.horizontal, 7).padding(.vertical, 2)
            }
            if let message = speech.message {
                Text(verbatim: message).font(.footnote).foregroundStyle(.secondary)
                    .padding(.horizontal, 7).padding(.vertical, 2)
                if speech.permissionDenied, let url = URL(string: UIApplication.openSettingsURLString) {
                    Button("settings.open") { openURL(url) }.font(.footnote).padding(.horizontal, 7)
                }
            }
            if speech.phase == .listening {
                ProgressView(value: speech.inputLevel)
                    .accessibilityLabel("dictation.microphone.level")
                    .tint(JIKAStyle.accent).padding(.horizontal, 7)
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, panelSize.verticalInset)
        .buttonStyle(.plain)
        .disabled(inserting)
    }

    private func edit(using mode: VoiceDraftKeyboardMode) {
        guard !inserting else { return }
        if mode != .closed && speech.phase != .idle { speech.cancel() }
        if keyboard == .custom && mode != .custom { input.input.releaseAll() }
        keyboard = mode
    }

    private func replaceText(_ replacement: String) {
        guard replacement != speech.text, !inserting else { return }
        if speech.phase != .idle { speech.cancel() }
        insertFailed = false
        speech.text = replacement
    }

    private func toggleRecording() {
        guard !inserting else { return }
        switch speech.phase {
        case .idle:
            input.commitComposition()
            edit(using: .closed)
            startRecording()
        case .listening: speech.finish()
        case .preparing, .finishing: break
        }
    }

    private func startRecording() {
        insertFailed = false
        speech.start(locale: VoiceDraftTranscription.locale(preferred: Locale.preferredLanguages))
    }

    private var microphoneTitle: LocalizedStringKey {
        switch speech.phase {
        case .idle: "dictation.start"
        case .preparing: "dictation.microphone.preparing"
        case .listening: "dictation.stop"
        case .finishing: "dictation.finishing"
        }
    }
}

struct DraftSubmitButton: UIViewRepresentable {
    let identifier: String
    let title: String
    let action: () -> Void

    func makeUIView(context: Context) -> UIButton {
        let button = UIButton(type: .system)
        var configuration = UIButton.Configuration.plain()
        configuration.image = UIImage(systemName: "arrow.up.circle.fill",
                                      withConfiguration: UIImage.SymbolConfiguration(pointSize: 29, weight: .medium))
        configuration.baseForegroundColor = UIColor(JIKAStyle.accentText)
        configuration.contentInsets = .zero
        button.configuration = configuration
        button.accessibilityLabel = title
        button.accessibilityIdentifier = identifier
        button.addAction(UIAction { [coordinator = context.coordinator] _ in coordinator.action() }, for: .touchUpInside)
        return button
    }

    func updateUIView(_ button: UIButton, context: Context) {
        context.coordinator.action = action
        button.isEnabled = context.environment.isEnabled
    }

    func makeCoordinator() -> Coordinator { Coordinator(action) }

    final class Coordinator {
        var action: () -> Void
        init(_ action: @escaping () -> Void) { self.action = action }
    }
}

struct DraftPanelSize: DynamicProperty {
    @ScaledMetric(relativeTo: .callout) var fieldHeight: CGFloat = 43
    let verticalInset: CGFloat = 4
    var baseHeight: CGFloat { max(44, fieldHeight) + 2 * verticalInset }
}

struct DraftPanelGlass: ViewModifier {
    @Environment(\.colorScheme) private var appearance
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: JIKAStyle.cardRadius, style: .continuous)
        let tint = Color(white: appearance == .dark ? 0.20 : 0.88)
        content
            .foregroundStyle(.primary)
            .background {
                ZStack {
                    if !reduceTransparency {
                        if #available(iOS 26, *) {
                            shape.fill(.clear).glassEffect(.regular, in: shape)
                        } else {
                            shape.fill(.regularMaterial)
                        }
                    }
                    shape.fill(tint.opacity(reduceTransparency ? 1 : 0.78))
                }
                .allowsHitTesting(false)
            }
            .overlay {
                shape.strokeBorder(.primary.opacity(0.28), lineWidth: 1)
                    .allowsHitTesting(false)
            }
            .shadow(color: .black.opacity(0.23), radius: 6, y: 2)
    }
}

@MainActor
private final class VoiceDraftSpeech: ObservableObject {
    enum Phase { case idle, preparing, listening, finishing }
    @Published var text = ""
    @Published private(set) var phase = Phase.idle
    @Published private(set) var message: String?
    @Published private(set) var permissionDenied = false
    @Published private(set) var inputLevel: Double = 0

    private var sessionID: UUID?
    private let dictationOwnerID = UUID()
    private var engine: AVAudioEngine?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var recognizer: SFSpeechRecognizer?
    private var task: SFSpeechRecognitionTask?
    private var analysis: (any VoiceDraftAnalysisSession)?
    private var setupTask: Task<Void, Never>?
    private var resultsTask: Task<Void, Never>?
    private var finishTimeout: Task<Void, Never>?
    private var previousAudioSettings: (AVAudioSession.Category, AVAudioSession.Mode, AVAudioSession.CategoryOptions)?
    private var audioActivated = false
    private var receivedBuffer = false
    private var detectedInput = false
    private var receivedText = false

    func clearDraft() {
        text = ""
        message = nil
        permissionDenied = false
    }

    func start(locale: Locale) {
        guard phase == .idle else { return }
        ScreenMicrophoneCapture.beginDictation(dictationOwnerID)
        message = nil
        permissionDenied = false
        detectedInput = false
        receivedText = false
        receivedBuffer = false
        let id = UUID()
        sessionID = id
        phase = .preparing
        GuestDiagnostics.record("dictation.start locale=\(locale.identifier)")
        setupTask = Task { [weak self] in
            guard let self, self.sessionID == id else { return }
            if AVAudioApplication.shared.recordPermission == .undetermined {
                self.message = L("dictation.microphone.checking")
            }
            guard await AVAudioApplication.requestRecordPermission() else {
                guard self.sessionID == id else { return }
                self.cancel()
                GuestDiagnostics.record("dictation.permission.denied microphone")
                self.permissionDenied = true
                self.message = L("dictation.microphone.permission.required")
                return
            }
            guard self.sessionID == id else { return }
            self.message = nil
            do {
                if #available(iOS 26, *) {
                    do {
                        try await self.startAnalysis(locale: locale, id: id)
                        return
                    } catch VoiceDraftAnalyzer.SetupError.unsupportedLocale {
                        // Some older locales are available only in SFSpeechRecognizer.
                    } catch VoiceDraftAnalyzer.SetupError.languageAssets {
                        guard self.sessionID == id else { return }
                        self.cancel()
                        self.message = L("dictation.language.prepare.failed")
                        return
                    }
                }
                try await self.startLegacyRecognition(locale: locale, id: id)
            } catch {
                guard self.sessionID == id else { return }
                GuestDiagnostics.record("dictation.start.failed code=\((error as NSError).code)")
                self.cancel()
                self.message = L("dictation.start.failed")
            }
        }
    }

    @available(iOS 26, *)
    private func startAnalysis(locale: Locale, id: UUID) async throws {
        let analysis = try await VoiceDraftAnalyzer.prepare(locale: locale) { [weak self] in
            guard let self, self.sessionID == id else { return }
            self.message = L("dictation.language.preparing")
        }
        guard sessionID == id else { analysis.cancel(); return }
        self.analysis = analysis
        try await analysis.start()
        guard sessionID == id else { return }
        let prefix = VoiceDraftTranscription(initialText: text)
        resultsTask = Task { [weak self] in
            do {
                try await analysis.readResults { [weak self] transcript in
                    guard let self, self.sessionID == id else { return }
                    self.update(prefix: prefix, transcript: transcript)
                }
            } catch {
                guard let self, self.sessionID == id else { return }
                GuestDiagnostics.record("dictation.analysis.failed code=\((error as NSError).code)")
                self.message = L("dictation.interrupted")
            }
            guard let self, self.sessionID == id else { return }
            self.complete()
        }
        try startCapture { format in try analysis.input(from: format) }
    }

    private func startLegacyRecognition(locale: Locale, id: UUID) async throws {
        guard sessionID == id else { return }
        let status = await Self.speechAuthorization()
        guard sessionID == id else { return }
        guard status == .authorized else {
            cancel()
            GuestDiagnostics.record("dictation.permission.denied speech")
            permissionDenied = true
            message = L("dictation.permissions.required")
            return
        }
        guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.supportsOnDeviceRecognition else {
            cancel()
            message = L("dictation.language.unsupported")
            return
        }
        self.recognizer = recognizer
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        request.taskHint = .dictation
        self.request = request
        let prefix = VoiceDraftTranscription(initialText: text)
        task = Self.recognize(with: recognizer, request: request) { [weak self] transcript, final, failed in
            guard let self, self.sessionID == id else { return }
            if let transcript, !transcript.isEmpty {
                self.update(prefix: prefix, transcript: transcript)
            }
            if failed || final {
                if failed && self.phase == .listening {
                    self.message = L("dictation.interrupted")
                }
                self.complete()
            }
        }
        try startCapture { _ in request.append }
    }

    private func startCapture(inputForFormat: (AVAudioFormat) throws -> (AVAudioPCMBuffer) -> Void) throws {
        let audio = AVAudioSession.sharedInstance()
        previousAudioSettings = (audio.category, audio.mode, audio.categoryOptions)
        try audio.setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker, .allowBluetoothHFP])
        try audio.setActive(true)
        audioActivated = true
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw AudioError.unavailable }
        let append = try inputForFormat(format)
        let id = sessionID
        Self.installTap(input, format: format, append: append, updateLevel: { [weak self] peak in
            guard let self, self.sessionID == id, self.phase == .listening else { return }
            if !self.receivedBuffer {
                self.receivedBuffer = true
                GuestDiagnostics.record("dictation.microphone.receiving")
            }
            if !self.detectedInput && peak > 0.003 {
                self.detectedInput = true
                GuestDiagnostics.record("dictation.microphone.signal")
            }
            self.inputLevel = min(1, sqrt(Double(peak)))
        })
        self.engine = engine
        engine.prepare()
        try engine.start()
        message = nil
        phase = .listening
        GuestDiagnostics.record("dictation.capture.started input=\(audio.currentRoute.inputs.first?.portType.rawValue ?? "unknown") rate=\(Int(format.sampleRate)) channels=\(format.channelCount)")
        VoiceDraftReadyCue.play(in: audio)
    }

    // Authorization and recognition callbacks may arrive off the main actor.
    private nonisolated static func speechAuthorization() async -> SFSpeechRecognizerAuthorizationStatus {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
    }

    private nonisolated static func recognize(with recognizer: SFSpeechRecognizer,
                                              request: SFSpeechAudioBufferRecognitionRequest,
                                              update: @escaping @MainActor (String?, Bool, Bool) -> Void) -> SFSpeechRecognitionTask {
        recognizer.recognitionTask(with: request) { result, error in
            let transcript = result?.bestTranscription.formattedString
            let final = result?.isFinal == true
            let failed = error != nil
            Task { @MainActor in update(transcript, final, failed) }
        }
    }

    // AVAudioEngine invokes its tap on the audio rendering thread.
    private nonisolated static func installTap(_ input: AVAudioInputNode, format: AVAudioFormat,
                                       append: @escaping (AVAudioPCMBuffer) -> Void,
                                       updateLevel: (@MainActor (Float) -> Void)? = nil) {
        var framesMeasured = 0
        var peak: Float = 0
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            append(buffer)
            guard let updateLevel else { return }
            if let samples = buffer.floatChannelData?.pointee {
                for index in stride(from: 0, to: Int(buffer.frameLength), by: 4) {
                    peak = max(peak, abs(samples[index * buffer.stride]))
                }
            }
            framesMeasured += Int(buffer.frameLength)
            guard framesMeasured >= Int(format.sampleRate / 10) else { return }
            let level = peak
            framesMeasured = 0
            peak = 0
            Task { @MainActor in updateLevel(level) }
        }
    }

    private func update(prefix: VoiceDraftTranscription, transcript: String) {
        if !receivedText, !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            receivedText = true
            GuestDiagnostics.record("dictation.transcript.received")
        }
        text = prefix.replacingPartial(with: transcript)
    }

    private func complete() {
        if !receivedText, message == nil {
            message = detectedInput
                ? L("dictation.speech.unrecognized")
                : L("dictation.microphone.silent")
            GuestDiagnostics.record("dictation.finished.empty buffers=\(receivedBuffer) signal=\(detectedInput)")
        }
        cancel()
    }

    func finish() {
        if phase == .preparing {
            cancel()
            return
        }
        guard phase == .listening else { return }
        phase = .finishing
        stopCapture()
        if let analysis {
            let id = sessionID
            Task { [weak self] in
                do { try await analysis.finish() } catch {
                    guard let self, self.sessionID == id else { return }
                    GuestDiagnostics.record("dictation.finish.failed code=\((error as NSError).code)")
                    self.complete()
                }
            }
        }
        // Keep the last partial if an interrupted recognizer never delivers a final result.
        let timeout: Duration = analysis == nil ? .seconds(2) : .seconds(8)
        finishTimeout = Task { [weak self] in
            do { try await Task.sleep(for: timeout) } catch { return }
            self?.complete()
        }
    }

    func waitUntilFinished() async {
        guard phase == .finishing else { return }
        for await current in $phase.values {
            if current == .idle || Task.isCancelled { return }
        }
    }

    func interrupt() {
        guard phase != .idle else { return }
        GuestDiagnostics.record("dictation.interrupted")
        cancel()
        message = L("dictation.interrupted")
    }

    func audioSessionInterrupted() {
        guard audioActivated else { return }
        interrupt()
    }

    func cancel() {
        sessionID = nil
        finishTimeout?.cancel()
        finishTimeout = nil
        setupTask?.cancel()
        setupTask = nil
        stopCapture()
        resultsTask?.cancel()
        resultsTask = nil
        analysis?.cancel()
        analysis = nil
        task?.cancel()
        task = nil
        request = nil
        recognizer = nil
        inputLevel = 0
        phase = .idle
    }

    private func stopCapture() {
        defer { ScreenMicrophoneCapture.endDictation(dictationOwnerID) }
        if let engine {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
            request?.endAudio()
            self.engine = nil
        }
        guard let (category, mode, options) = previousAudioSettings else { return }
        let audio = AVAudioSession.sharedInstance()
        if audioActivated {
            try? audio.setActive(false, options: .notifyOthersOnDeactivation)
            audioActivated = false
        }
        try? audio.setCategory(category, mode: mode, options: options)
        previousAudioSettings = nil
        ScreenAudioPlaybackSession.recordingDidRestoreSession()
    }

    private enum AudioError: Error { case unavailable }
}

/// Speech returns a revision of the entire utterance each time. Preserve just the text
/// entered before this recording, so corrections never duplicate interim words.
struct VoiceDraftTranscription {
    let initialText: String

    static func locale(preferred: [String]) -> Locale {
        return Locale(identifier: preferred.first ?? Locale.current.identifier)
    }

    func replacingPartial(with transcript: String) -> String {
        func isASCIIWord(_ c: Character?) -> Bool {
            guard let c else { return false }
            return c.isASCII && (c.isLetter || c.isNumber)
        }
        let separator = isASCIIWord(initialText.last) && isASCIIWord(transcript.first) ? " " : ""
        return initialText + separator + transcript
    }
}
