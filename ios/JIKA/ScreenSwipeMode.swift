import SwiftUI

struct ThreeFingerSwipePreferences: DynamicProperty {
    static let enabledKey = "screen.threeFingerSwipes.enabled"
    @AppStorage(Self.enabledKey) var enabled = false
    @AppStorage(ScreenSwipeMode.preferenceKey) var mode = ScreenSwipeMode.shortcut

    func effectiveMode(supportedFingerCounts: Set<Int>) -> ScreenSwipeMode? {
        guard enabled, mode == .shortcut || supportedFingerCounts.contains(3) else { return nil }
        return mode
    }
}

struct ScreenSwipeModePicker: View {
    var directSwipeFingerCounts: Set<Int>?
    var swipes = ThreeFingerSwipePreferences()

    var body: some View {
        Toggle("screen.trackpad.three.finger.swipes", isOn: swipes.$enabled)
            .accessibilityIdentifier("screen.gesture.threeFingerSwipes")

        if swipes.enabled {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("screen.gesture.swipe.mode")
                    Spacer(minLength: 4)
                    Picker("screen.gesture.swipe.mode", selection: swipes.$mode) {
                        Text("screen.gesture.swipe.direct").tag(ScreenSwipeMode.direct)
                        Text("screen.gesture.swipe.shortcut").tag(ScreenSwipeMode.shortcut)
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .layoutPriority(1)
                    .accessibilityIdentifier("screen.gesture.swipe.mode")
                }
                Group {
                    if swipes.mode == .direct && directSwipeFingerCounts?.contains(3) == false {
                        Text("screen.trackpad.direct.unavailable")
                    } else if swipes.mode == .direct {
                        Text("screen.trackpad.direct.hint")
                    } else {
                        Text("screen.gesture.swipe.shortcut.hint")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
