import XCTest
@testable import JIKA

@MainActor
final class ScreenMicrophoneSessionTests: XCTestCase {
    func testReservationRequiresBothGrantsAndStopsOnPreferenceRevocation() throws {
        guard #available(macOS 14.2, *) else { throw XCTSkip("Process taps require macOS 14.2") }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        // Upgrades from build 146 may still carry the retired routing preference.
        defaults.set(true, forKey: "mac.screen.useMicrophoneAsDefault")
        let transport = Transport()
        let session = ScreenMicrophoneSession()
        var screenAllowed = true
        session.bind(transport, screenID: nil, isHost: true, defaults: defaults) { screenAllowed }
        defer { session.unbind() }
        transport.onScreenMicrophoneRequest?(true)
        XCTAssertEqual(session.state, .off)
        XCTAssertEqual(session.message, L("screen.microphone.host.disabled"))
        transport.onScreenMicrophoneRequest?(false)
        XCTAssertEqual(session.message, L("screen.microphone.host.disabled"))
        defaults.set(true, forKey: MacScreenSharingPreferences.receiveMicrophoneKey)
        screenAllowed = false
        transport.onScreenMicrophoneRequest?(true)
        XCTAssertEqual(session.state, .off)
        XCTAssertEqual(session.message, L("screen.microphone.host.screen"))
        screenAllowed = true
        transport.onScreenMicrophoneRequest?(true)
        XCTAssertEqual(session.state, .requesting)
        XCTAssertNil(session.message)
        // A reservation holds the slot without starting the device.
        let second = ScreenMicrophoneSession()
        let otherTransport = Transport()
        second.bind(otherTransport, screenID: nil, isHost: true, defaults: defaults) { true }
        defer { second.unbind() }
        otherTransport.onScreenMicrophoneRequest?(true)
        XCTAssertEqual(second.state, .off)
        XCTAssertEqual(second.message, L("screen.microphone.host.busy"))
        defaults.set(false, forKey: MacScreenSharingPreferences.receiveMicrophoneKey)
        NotificationCenter.default.post(name: MacScreenSharingPreferences.microphoneDidChange, object: nil)
        XCTAssertEqual(session.state, .off)
        let next = try XCTUnwrap(ScreenMicrophoneHost.reserve(onReady: {}, onFailure: { _ in }))
        next.stop()
    }
}
