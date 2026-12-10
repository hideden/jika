import AVFoundation
import SwiftUI
import XCTest
@testable import JIKA

@MainActor
final class QRScannerSettingsTests: XCTestCase {
    func testOnlyADeniedCameraOffersSettings() throws {
        XCTAssertTrue(QRScanner.offersCameraSettings(for: .denied))
        for authorization in [AVAuthorizationStatus.notDetermined, .restricted, .authorized] {
            XCTAssertFalse(QRScanner.offersCameraSettings(for: authorization), "\(authorization.rawValue)")
        }
        let destination = try XCTUnwrap(QRScanner.cameraSettingsURL).absoluteString
        #if os(macOS)
        XCTAssertTrue(destination.hasPrefix("x-apple.systempreferences:"), destination)
        XCTAssertTrue(destination.hasSuffix("?Privacy_Camera"), destination)
        #else
        XCTAssertEqual(destination, UIApplication.openSettingsURLString)
        #endif
    }
}
