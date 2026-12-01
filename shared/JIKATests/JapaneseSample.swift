import Foundation

/// Fixed test data for Japanese text input and localized UI assertions.
final class JapaneseSample {
    private static let bundle: Bundle = {
        let tests = Bundle(for: JapaneseSample.self)
        guard let url = tests.url(forResource: "ja", withExtension: "lproj"), let bundle = Bundle(url: url) else {
            preconditionFailure("Missing Japanese test samples")
        }
        return bundle
    }()

    static func text(_ key: String) -> String {
        let value = bundle.localizedString(forKey: key, value: nil, table: "TestSamples")
        precondition(value != key, "Missing Japanese test sample: \(key)")
        return value
    }
}
