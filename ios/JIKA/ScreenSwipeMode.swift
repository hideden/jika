import SwiftUI
import UIKit

enum ScreenSwipeFingerCount: Int, CaseIterable {
    case three = 3, four = 4

    static let preferenceKey = "screen.swipe.fingerCount"
}

enum ScreenSwipeMode: String {
    case shortcut, direct

    static let preferenceKey = "screen.swipe.mode"

    static func migratePreferences(in defaults: UserDefaults) {
        guard defaults.object(forKey: ScreenSwipeFingerCount.preferenceKey) == nil else { return }
        let useThree = defaults.bool(forKey: "screen.threeFingerSwipe.shortcuts")
        if defaults.object(forKey: preferenceKey) == nil {
            let oldMode = defaults.string(forKey: "screen.fourFingerSwipe.mode").flatMap(Self.init(rawValue:))
            if let mode = useThree ? .shortcut : oldMode {
                defaults.set(mode.rawValue, forKey: preferenceKey)
            }
        }
        let count: ScreenSwipeFingerCount = useThree ? .three : .four
        defaults.set(count.rawValue, forKey: ScreenSwipeFingerCount.preferenceKey)
    }

    static func defaultMode(for idiom: UIUserInterfaceIdiom) -> Self {
        idiom == .pad ? .direct : .shortcut
    }

    @MainActor static var deviceDefault: Self { defaultMode(for: UIDevice.current.userInterfaceIdiom) }

    func effective(supportsDirect: Bool) -> Self {
        supportsDirect ? self : .shortcut
    }

    func controlHint(fingerCount: ScreenSwipeFingerCount) -> String {
        switch self {
        case .direct: L(.screenGestureControlDirectHint(fingerCount.rawValue))
        case .shortcut: L(.screenGestureControlHint(fingerCount.rawValue))
        }
    }
}

struct ScreenSwipeModePicker: View {
    var directSwipeFingerCounts: Set<Int>?
    @AppStorage(ScreenSwipeMode.preferenceKey) private var mode = ScreenSwipeMode.deviceDefault
    @AppStorage(ScreenSwipeFingerCount.preferenceKey) private var fingerCount = ScreenSwipeFingerCount.four

    private var supportsDirect: Bool {
        directSwipeFingerCounts?.contains(fingerCount.rawValue) ?? true
    }

    var body: some View {
        LabeledContent("screen.gesture.swipe.fingers") {
            Picker("screen.gesture.swipe.fingers", selection: $fingerCount) {
                ForEach(ScreenSwipeFingerCount.allCases, id: \.self) { count in
                    Text(.screenGestureSwipeFingerCount(count.rawValue)).tag(count)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .accessibilityIdentifier("screen.gesture.swipe.fingers")
        }

        VStack(alignment: .leading, spacing: 4) {
            LabeledContent("screen.gesture.swipe.mode") {
                Picker("screen.gesture.swipe.mode", selection: $mode) {
                    Text("screen.gesture.swipe.direct").tag(ScreenSwipeMode.direct)
                    Text("screen.gesture.swipe.shortcut").tag(ScreenSwipeMode.shortcut)
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .accessibilityIdentifier("screen.gesture.swipe.mode")
            }
            Group {
                if mode == .direct && !supportsDirect {
                    Text(.screenGestureSwipeUnavailable(fingerCount.rawValue))
                } else if mode == .direct {
                    Text("screen.gesture.swipe.direct.hint")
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
