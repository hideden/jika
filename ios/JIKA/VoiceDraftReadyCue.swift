import AVFAudio
import Foundation

@MainActor
enum VoiceDraftReadyCue {
    private static let player: AVAudioPlayer? = {
        guard let url = Bundle.main.url(forResource: "DictationReady", withExtension: "wav") else { return nil }
        return try? AVAudioPlayer(contentsOf: url)
    }()

    /// Play on the active capture route without activating a second audio session.
    static func play(in session: AVAudioSession) {
        guard session.category == .playAndRecord, let player else { return }
        player.currentTime = 0
        if !player.play() { GuestDiagnostics.record("dictation.ready-cue.failed") }
    }
}
