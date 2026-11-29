import Foundation
#if os(macOS)
import Security
#endif

enum PushEnvironment {
    /// APNs assigns different tokens to development-signed apps and distribution builds.
    static var current: String {
        #if os(macOS)
        if let task = SecTaskCreateFromSelf(nil),
           let entitlement = SecTaskCopyValueForEntitlement(task, "com.apple.developer.aps-environment" as CFString, nil) as? String {
            return entitlement == "development" ? "sandbox" : "production"
        }
        return "production"
        #elseif targetEnvironment(simulator)
        return "sandbox"
        #else
        // App Store builds omit the development provisioning profile. Inspect the
        // embedded plist only to select the routing environment, never for authorization.
        if let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
           let bytes = try? Data(contentsOf: url),
           let start = bytes.range(of: Data("<?xml".utf8)),
           let end = bytes.range(of: Data("</plist>".utf8), in: start.lowerBound..<bytes.endIndex),
           let profile = try? PropertyListSerialization.propertyList(from: bytes[start.lowerBound..<end.upperBound],
                                                                      format: nil) as? [String: Any],
           let entitlements = profile["Entitlements"] as? [String: Any],
           entitlements["aps-environment"] as? String == "development" {
            return "sandbox"
        }
        return "production"
        #endif
    }
}
