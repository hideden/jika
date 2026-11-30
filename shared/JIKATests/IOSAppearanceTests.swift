#if os(iOS)
import UIKit
import XCTest
@testable import JIKA

@MainActor
final class IOSAppearanceTests: XCTestCase {
    func testOpenAppFollowsSystemChangesAndReleasesExplicitThemeOverrides() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let view = try XCTUnwrap(scene.keyWindow?.rootViewController?.view)
        let defaults = UserDefaults.standard
        let key = JIKAStyle.appearancePreferenceKey
        let priorValue = defaults.persistentDomain(forName: try XCTUnwrap(Bundle.main.bundleIdentifier))?[key]
        let priorTraits = scene.traitOverrides
        defer {
            defaults.set(priorValue, forKey: key)
            scene.traitOverrides = priorTraits
        }

        func check(_ expected: UIUserInterfaceStyle, line: UInt = #line) async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            while view.traitCollection.userInterfaceStyle != expected && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(view.traitCollection.userInterfaceStyle, expected, line: line)
        }

        defaults.removeObject(forKey: key)
        scene.traitOverrides.userInterfaceStyle = .light
        try await check(.light)
        scene.traitOverrides.userInterfaceStyle = .dark
        try await check(.dark)

        defaults.set(JIKAAppearance.light.rawValue, forKey: key)
        try await check(.light)
        scene.traitOverrides.userInterfaceStyle = .light
        defaults.set(JIKAAppearance.dark.rawValue, forKey: key)
        try await check(.dark)

        defaults.set(JIKAAppearance.system.rawValue, forKey: key)
        try await check(.light)
        scene.traitOverrides.userInterfaceStyle = .dark
        try await check(.dark)
    }
}
#endif
