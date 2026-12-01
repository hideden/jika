import Foundation
import IOKit.pwr_mgt

enum MacClosedLidSession {
    static var hasLid: Bool {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != IO_OBJECT_NULL else { return false }
        defer { IOObjectRelease(root) }
        return IORegistryEntryCreateCFProperty(root, kAppleClamshellStateKey as CFString, nil, 0)?
            .takeRetainedValue() is Bool
    }
}
