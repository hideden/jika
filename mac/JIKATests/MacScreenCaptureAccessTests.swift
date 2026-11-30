import XCTest
@testable import JIKA

@MainActor
final class MacScreenCaptureAccessTests: XCTestCase {
    func testGrantBecomingVisibleDuringRequestIsRecognized() {
        var permitted = false
        var requests = 0
        var access = MacScreenCaptureAccess()
        access.preflight = { permitted }
        access.request = {
            requests += 1
            permitted = true
            return false
        }

        XCTAssertTrue(access.check(requestIfNeeded: true))
        XCTAssertEqual(requests, 1)
        XCTAssertTrue(access.check(requestIfNeeded: true))
        XCTAssertEqual(requests, 1)

        permitted = false
        XCTAssertFalse(access.check(requestIfNeeded: false))
        XCTAssertEqual(requests, 1)
    }

    func testDeniedRequestDoesNotGrantRecordingAccess() {
        var access = MacScreenCaptureAccess()
        access.preflight = { false }
        access.request = { false }
        XCTAssertFalse(access.check(requestIfNeeded: true))
    }

    func testSettingsReturnResolvesOnlyTheWarningForTheNewlyGrantedPermission() {
        var permitted = false
        var trusted = false
        var access = MacScreenCaptureAccess()
        access.preflight = { permitted }
        access.request = { XCTFail("Returning to the app must not prompt"); return false }

        func isResolved(_ issue: ReceiverPermissionIssue) -> Bool {
            issue.isResolved(screenAccess: access, accessibilityTrusted: { trusted })
        }
        XCTAssertFalse(isResolved(.screenRecording))
        permitted = true
        XCTAssertTrue(isResolved(.screenRecording))
        XCTAssertFalse(isResolved(.accessibility))
        permitted = false
        trusted = true
        XCTAssertTrue(isResolved(.accessibility))
        XCTAssertFalse(isResolved(.screenRecording))
    }
}
