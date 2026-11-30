import XCTest
@testable import JIKA

final class TerminalProfileTests: XCTestCase {
    @MainActor
    func testLegacyPreferencesMigrateAndPersistWithoutOverwritingOtherSettings() throws {
        let suite = "JIKA.terminal.profile." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(4, forKey: "terminal.appearance.fontSize")
        defaults.set("#FFAACC", forKey: "terminal.appearance.foreground")
        defaults.set("invalid", forKey: "terminal.appearance.background")
        let profiles = TerminalProfileStore(defaults: defaults)
        XCTAssertEqual(profiles.profile.fontSize, 4)
        XCTAssertEqual(profiles.profile.foreground, "#ffaacc")
        XCTAssertEqual(profiles.profile.background, TerminalTheme.jika.background)
        XCTAssertEqual(profiles.profile.scrollback, 10_000)
        var custom = profiles.profile
        custom.selectTheme(.solarizedLight)
        custom.optionAsMeta = true
        custom.scrollback = 1_000
        custom.backgroundOpacity = 68
        profiles.save(custom)
        XCTAssertEqual(TerminalProfileStore(defaults: defaults).profile, custom)
    }

    func testInvalidRemoteProfileIsIdentifiableAndLocalRangesAreBounded() throws {
        var custom = TerminalAppearance.standard
        custom.background = "#010203;body{opacity:0}"
        custom.fontSize = 100
        custom.backgroundOpacity = 0
        custom.scrollback = 200_000
        XCTAssertFalse(custom.isValid)
        let normalized = custom.normalized()
        XCTAssertTrue(normalized.isValid)
        XCTAssertEqual(normalized.fontSize, TerminalAppearance.fontSizeRange.upperBound)
        XCTAssertEqual(normalized.scrollback, TerminalAppearance.scrollbackRange.upperBound)
        XCTAssertEqual(normalized.backgroundOpacity, TerminalAppearance.opacityRange.lowerBound)
        for theme in TerminalTheme.allCases {
            XCTAssertEqual(theme.ansi.count, 16)
        }
    }
}
