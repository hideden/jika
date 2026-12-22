import Foundation
import SwiftUI

/// Files that reach this Mac from another device carry the same mark as a download from the internet, so
/// Gatekeeper checks an app, installer or script from them the first time it opens. That covers uploads into
/// a shared folder, files taken from another Mac's shared folder or sent back with `jika send`, previews, and
/// files pasted over screen sharing.
///
/// Each registered device can turn the mark off, for both directions at once. The choice belongs to one
/// pairing: registering the device again starts with the mark on. A guest's files are always marked.
enum GatekeeperCheck {
    static func key(for registration: UUID) -> String { "gatekeeper." + registration.uuidString }

    static func enabled(for registration: UUID, in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: key(for: registration)) as? Bool ?? true
    }

    /// Best effort. A volume without extended attributes still keeps the file.
    static func mark(_ url: URL) {
        try? (url as NSURL).setResourceValue([kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload],
                                             forKey: .quarantinePropertiesKey)
    }
}

/// The per-device switch. `compact` sits under the shared folder in a device's permissions;
/// the full form explains itself on the paired Mac's settings, where the other Mac is the destination.
struct GatekeeperCheckToggle: View {
    @AppStorage private var checks: Bool
    var compact = true

    init(registration: UUID, defaults: UserDefaults, compact: Bool = true) {
        _checks = AppStorage(wrappedValue: true, GatekeeperCheck.key(for: registration), store: defaults)
        self.compact = compact
    }

    var body: some View {
        if compact {
            Toggle(isOn: $checks) {
                Text("files.gatekeeper.check").frame(maxWidth: .infinity, alignment: .leading)
            }
            .toggleStyle(.switch)
            .controlSize(.mini)
            .help("files.gatekeeper.check.hint")
            .accessibilityHint("files.gatekeeper.check.hint")
            .accessibilityIdentifier("files.gatekeeper")
        } else {
            VStack(alignment: .leading, spacing: 3) {
                Toggle(isOn: $checks) {
                    HStack {
                        Label("files.gatekeeper.check", systemImage: "checkmark.shield")
                            .font(.system(size: 13, weight: .semibold))
                        Spacer(minLength: 8)
                    }
                }
                .toggleStyle(.switch)
                .accessibilityIdentifier("files.gatekeeper")
                Text("files.gatekeeper.check.hint.destination")
                    .font(.callout)
                    .foregroundStyle(JIKAStyle.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
