import XCTest
@testable import JIKA

final class ScreenQualityPreferencesTests: XCTestCase {
    func testMinimumFPSDefaultsToTenAndIsPersistedWithinSupportedSteps() throws {
        let suite = "JIKA.ScreenFPS.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(ScreenQualityPreferences.minimumFPS(in: defaults), 10)
        defaults.set(15, forKey: ScreenQualityPreferences.minimumFPSKey)
        XCTAssertEqual(ScreenQualityPreferences.minimumFPS(in: defaults), 15)
        for (value, expected) in [(-2.0, 0.5), (2.5, 2.5), (11, 11), (13.24, 13), (13.25, 13.5), (100, 30), (Double.nan, 10)] {
            ScreenQualityPreferences.saveMinimumFPS(value, in: defaults)
            XCTAssertEqual(ScreenQualityPreferences.minimumFPS(in: defaults), expected)
            XCTAssertEqual(defaults.double(forKey: ScreenQualityPreferences.minimumFPSKey), expected)
        }
        defaults.set("unrecognized", forKey: ScreenQualityPreferences.minimumFPSKey)
        XCTAssertEqual(ScreenQualityPreferences.minimumFPS(in: defaults), 10)
        defaults.set(60, forKey: ScreenQualityPreferences.minimumFPSKey)
        XCTAssertEqual(ScreenQualityPreferences.minimumFPS(in: defaults), 30)
    }

    func testStepperlessSliderValuesSnapToSupportedSteps() {
        // The iOS slider reports any position along its track and relies on this to stay on 0.5 fps steps.
        for (value, expected) in [(0.5, 0.5), (0.74, 0.5), (0.75, 1), (10.26, 10.5), (29.76, 30), (30, 30)] {
            XCTAssertEqual(ScreenQualityPreferences.normalizedMinimumFPS(value), expected)
        }
    }

    func testPreferenceWireFormatCarriesQualityAndCadence() {
        for quality in GuestVideoQuality.allCases {
            XCTAssertEqual(ScreenVideoPreference(wireValue: quality.rawValue), .init(quality: quality, minimumFPS: 10))
            for floor in stride(from: 0.5, through: 30, by: 0.5) {
                let preference = ScreenVideoPreference(quality: quality, minimumFPS: floor)
                XCTAssertEqual(ScreenVideoPreference(wireValue: preference.wireValue), preference)
            }
        }
        XCTAssertEqual(ScreenVideoPreference(quality: .high, minimumFPS: 0.5).wireValue, "high:0.5")
        XCTAssertEqual(ScreenVideoPreference(quality: .medium, minimumFPS: 11).wireValue, "medium:11")
        for invalid in ["high:0", "low:60", "medium:6.25", "low:", "high:15:30", "low:05", "low:+5",
                        "low:NaN", "low:inf", "low:.5", "low:0.50", "low:5.0", "low:1e1"] {
            XCTAssertNil(ScreenVideoPreference(wireValue: invalid))
        }
    }

    func testNewAndUnrecognizedSettingsUseHighQualityAndDirectionsAreIndependent() throws {
        let suite = "JIKA.ScreenQuality.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(ScreenQualityPreferences.quality(for: .receive, in: defaults), .high)
        XCTAssertEqual(ScreenQualityPreferences.quality(for: .send, in: defaults), .high)
        ScreenQualityPreferences.save(.medium, in: defaults)
        ScreenQualityPreferences.save(.low, for: .send, in: defaults)
        let reopened = try XCTUnwrap(UserDefaults(suiteName: suite))
        XCTAssertEqual(ScreenQualityPreferences.quality(for: .receive, in: reopened), .medium)
        XCTAssertEqual(ScreenQualityPreferences.quality(for: .send, in: reopened), .low)
        defaults.set("unknown", forKey: ScreenQualityPreferences.Direction.receive.key)
        XCTAssertEqual(ScreenQualityPreferences.quality(for: .receive, in: defaults), .high)
        XCTAssertEqual(ScreenQualityPreferences.quality(for: .send, in: defaults), .low)
    }
}
