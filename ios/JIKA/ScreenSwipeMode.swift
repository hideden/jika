import SwiftUI
import UIKit

enum ScreenSwipeMode: String {
    case shortcut, direct

    static let preferenceKey = "screen.fourFingerSwipe.mode"

    static func defaultMode(for idiom: UIUserInterfaceIdiom) -> Self {
        idiom == .pad ? .direct : .shortcut
    }

    @MainActor static var deviceDefault: Self { defaultMode(for: UIDevice.current.userInterfaceIdiom) }

    func effective(supportsDirect: Bool) -> Self {
        supportsDirect ? self : .shortcut
    }
}

struct ScreenSwipeModePicker: View {
    var supportsDirect: Bool?
    @AppStorage(ScreenSwipeMode.preferenceKey) private var mode = ScreenSwipeMode.deviceDefault

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Picker("screen.gesture.swipe.mode", selection: $mode) {
                Text("screen.gesture.swipe.shortcut").tag(ScreenSwipeMode.shortcut)
                Text("screen.gesture.swipe.direct").tag(ScreenSwipeMode.direct)
                    .disabled(supportsDirect == false)
            }
            .pickerStyle(.menu)
            .accessibilityIdentifier("screen.gesture.swipe.mode")
            if mode == .direct || supportsDirect == false {
                Text(supportsDirect == false
                     ? LocalizedStringKey("screen.gesture.swipe.unavailable")
                     : LocalizedStringKey("screen.gesture.swipe.direct.hint"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
