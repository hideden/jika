import Foundation
import IOKit.pwr_mgt

@MainActor
enum GuestDisplayWake {
    private static var assertionID = IOPMAssertionID(kIOPMNullAssertionID)

    /// Reports a remote user's explicit wake tap. The display-wake notification
    /// confirms the outcome, and macOS applies its normal display idle timeout.
    static func request() -> Bool {
        IOPMAssertionDeclareUserActivity("JIKA remote display wake" as CFString,
                                        kIOPMUserActiveRemote,
                                        &assertionID) == kIOReturnSuccess
    }
}
