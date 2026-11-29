import AVFAudio
import Speech

protocol VoiceDraftAnalysisSession {
    func finish() async throws
    func cancel()
}

/// Feeds microphone buffers to the on-device speech analyzer.
@available(iOS 26, *)
final class VoiceDraftAnalyzer: VoiceDraftAnalysisSession {
    enum SetupError: Error { case unsupportedLocale, languageAssets, audioFormat, inputOverflow }

    private let transcriber: DictationTranscriber
    private let analyzer: SpeechAnalyzer
    private let format: AVAudioFormat
    private let inputs = AsyncThrowingStream<AnalyzerInput, Error>.makeStream(bufferingPolicy: .bufferingOldest(128))

    private init(transcriber: DictationTranscriber, analyzer: SpeechAnalyzer, format: AVAudioFormat) {
        self.transcriber = transcriber
        self.analyzer = analyzer
        self.format = format
    }

    static func prepare(locale: Locale, downloading: @MainActor () -> Void) async throws -> VoiceDraftAnalyzer {
        guard let supported = await DictationTranscriber.supportedLocale(equivalentTo: locale) else {
            throw SetupError.unsupportedLocale
        }
        let transcriber = DictationTranscriber(locale: supported, preset: .progressiveLongDictation)
        do {
            if let installation = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                try Task.checkCancellation()
                GuestDiagnostics.record("dictation.assets.requested")
                await downloading()
                try await installation.downloadAndInstall()
            }
        } catch {
            try Task.checkCancellation()
            GuestDiagnostics.record("dictation.assets.failed code=\((error as NSError).code)")
            throw SetupError.languageAssets
        }
        try Task.checkCancellation()
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
            throw SetupError.audioFormat
        }
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        try await analyzer.prepareToAnalyze(in: format)
        return VoiceDraftAnalyzer(transcriber: transcriber, analyzer: analyzer, format: format)
    }

    func start() async throws { try await analyzer.start(inputSequence: inputs.stream) }

    // The tap and file reader both deliver serial PCM buffers in their native format.
    // Allocate a separate output buffer before passing it to the asynchronous analyzer.
    func input(from source: AVAudioFormat) throws -> (AVAudioPCMBuffer) -> Void {
        guard let converter = AVAudioConverter(from: source, to: format) else { throw SetupError.audioFormat }
        converter.primeMethod = .none
        let outputFormat = format
        let continuation = inputs.continuation
        return { buffer in
            let frames = ceil(Double(buffer.frameLength) * outputFormat.sampleRate / source.sampleRate)
            guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: AVAudioFrameCount(frames) + 32)
            else { continuation.finish(throwing: SetupError.audioFormat); return }
            var supplied = false
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, inputStatus in
                if supplied {
                    inputStatus.pointee = .noDataNow
                    return nil
                }
                supplied = true
                inputStatus.pointee = .haveData
                return buffer
            }
            if status == .error {
                continuation.finish(throwing: error ?? SetupError.audioFormat as NSError)
            } else if output.frameLength > 0 {
                if case .dropped = continuation.yield(AnalyzerInput(buffer: output)) {
                    continuation.finish(throwing: SetupError.inputOverflow)
                }
            }
        }
    }

    /// Volatile results replace their segment. Finalized segments remain in the draft.
    func readResults(update: @MainActor (String) -> Void) async throws {
        var finalized = ""
        for try await result in transcriber.results {
            let segment = String(result.text.characters)
            let current = VoiceDraftTranscription(initialText: finalized).replacingPartial(with: segment)
            if result.isFinal { finalized = current }
            await update(current)
        }
    }

    func finish() async throws {
        inputs.continuation.finish()
        try await analyzer.finalizeAndFinishThroughEndOfInput()
    }

    func cancel() {
        inputs.continuation.finish()
        Task { await analyzer.cancelAndFinishNow() }
    }
}
