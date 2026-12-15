import SwiftUI

extension MacScreenSharingPreferences {
    static let shareAudioKey = "mac.screen.shareAudio"
    static let audioSharingDidChange = Notification.Name("jika.macScreenAudioSharingDidChange")
    static let receiveMicrophoneKey = "mac.screen.receiveMicrophone"
    static let microphoneDidChange = Notification.Name("jika.macScreenMicrophoneDidChange")

    /// Sound has always followed the screen permission, so a Mac that never chose stays on.
    static func sharesAudio(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: shareAudioKey) == nil || defaults.bool(forKey: shareAudioKey)
    }

    static func setSharesAudio(_ enabled: Bool, in defaults: UserDefaults = .standard) {
        guard enabled != sharesAudio(in: defaults) else { return }
        defaults.set(enabled, forKey: shareAudioKey)
        NotificationCenter.default.post(name: audioSharingDidChange, object: defaults)
    }
}

struct MacScreenMicrophonePreferences: View {
    @AppStorage(MacScreenSharingPreferences.receiveMicrophoneKey) private var receivesMicrophone = false

    var body: some View {
        if #available(macOS 14.2, *) {
            Toggle(isOn: $receivesMicrophone) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("screen.microphone.receive")
                    Text("screen.microphone.receive.hint").font(.caption).foregroundStyle(.secondary)
                }
            }
            .accessibilityIdentifier("mac.settings.screen.receiveMicrophone")
            .onChange(of: receivesMicrophone) { _, _ in
                NotificationCenter.default.post(name: MacScreenSharingPreferences.microphoneDidChange, object: nil)
            }
        } else {
            Text("screen.microphone.os.required").font(.caption).foregroundStyle(.secondary)
        }
    }
}

/// The screen-sharing preferences row that decides whether viewers may listen to this Mac.
struct MacScreenAudioPreferenceToggle: View {
    @AppStorage(MacScreenSharingPreferences.shareAudioKey) private var sharesAudio = true

    init() {}

    var body: some View {
        Toggle(isOn: $sharesAudio) {
            VStack(alignment: .leading, spacing: 3) {
                Text("screen.audio.share.allow")
                Text("screen.audio.share.allow.hint")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityIdentifier("mac.settings.screen.shareAudio")
        .onChange(of: sharesAudio) { _, _ in
            // Screens that are already shared follow the switch without reconnecting.
            NotificationCenter.default.post(name: MacScreenSharingPreferences.audioSharingDidChange, object: nil)
        }
    }
}
