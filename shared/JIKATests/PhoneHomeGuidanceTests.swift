#if os(iOS)
import XCTest
@testable import JIKA

@MainActor
final class PhoneHomeGuidanceTests: XCTestCase {
    func testDisabledRegistrationButtonsNameTheCauseTheUserCanFixFirst() {
        XCTAssertNil(PhoneRegistrationBlocker.current(canSetUpPush: true, pushRouteEnabled: true, cloudExchangeActive: false))
        XCTAssertEqual(PhoneRegistrationBlocker.current(canSetUpPush: false, pushRouteEnabled: false, cloudExchangeActive: true),
                       .pushRouteOff)
        XCTAssertEqual(PhoneRegistrationBlocker.current(canSetUpPush: false, pushRouteEnabled: true, cloudExchangeActive: true),
                       .cloudDevices)
        XCTAssertEqual(PhoneRegistrationBlocker.current(canSetUpPush: false, pushRouteEnabled: true, cloudExchangeActive: false),
                       .busy)
    }

    func testRegistrationBlockerFollowsTheSetupModel() throws {
        let suite = "JIKA.phone.home.guidance." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let setup = SessionModel(role: .phone, identityProvider: { throw CocoaError(.featureUnsupported) },
                                 cloudStore: TestCloudMailbox(), cloudPreferences: defaults, pushRouteStore: TestPushRoutes())
        XCTAssertTrue(setup.canSetUpPush)
        XCTAssertNil(PhoneRegistrationBlocker.current(for: setup))

        setup.personalDiscoveryBusy = true
        XCTAssertEqual(PhoneRegistrationBlocker.current(for: setup), .cloudDevices)
        setup.personalDiscoveryBusy = false
        XCTAssertNil(PhoneRegistrationBlocker.current(for: setup))

        ConnectionRoute.apns.setEnabled(false, in: defaults)
        ConnectionRoute.signaling.setEnabled(false, in: defaults)
        setup.connectionRoutesDidChange()
        XCTAssertFalse(setup.canSetUpPush)
        XCTAssertEqual(PhoneRegistrationBlocker.current(for: setup), .pushRouteOff)
    }

    func testGrantedTileCaptionsUseThePermissionWording() {
        XCTAssertEqual(PhoneToolKind.allCases, [.terminal, .screen, .files, .browser])
        for tool in [PhoneToolKind.terminal, .screen] {
            XCTAssertEqual(tool.accessCaption(allowsInput: true), L("peer.tool.access.control"))
            XCTAssertEqual(tool.accessCaption(allowsInput: false), L("peer.tool.access.view.only"))
        }
        XCTAssertEqual(PhoneToolKind.files.accessCaption(allowsInput: true), L("files.permission.read.write"))
        XCTAssertEqual(PhoneToolKind.files.accessCaption(allowsInput: false), L("files.permission.read.only"))
        XCTAssertEqual(PhoneToolKind.browser.accessCaption(allowsInput: false), L("browser.via.connected.mac"))
    }

    // These screens name their text by key, which the compiler cannot check against the catalog.
    func testGuidanceTextExistsInEachShippedLocalization() throws {
        let keys = ["home.empty.title", "home.empty.summary", "home.empty.step.open", "home.empty.get.mac",
                    "home.empty.step.show", "home.empty.step.scan", "home.empty.cloud.hint",
                    "home.registration.blocked.push", "home.registration.blocked.cloud", "home.registration.blocked.busy",
                    "guest.connect.summary", "peer.permissions.pending.title", "peer.permissions.pending.hint",
                    "peer.permissions.pending.guest", "peer.permissions.pending.automatic", "peer.tool.not.allowed",
                    "peer.tool.access.control", "peer.tool.access.view.only"]
        for language in ["en", "ja"] {
            let directory = try XCTUnwrap(Bundle.main.url(forResource: language, withExtension: "lproj"))
            let bundle = try XCTUnwrap(Bundle(url: directory))
            for key in keys {
                let text = bundle.localizedString(forKey: key, value: nil, table: nil)
                XCTAssertNotEqual(text, key, "\(language): \(key)")
                XCTAssertFalse(text.isEmpty, "\(language): \(key)")
            }
            // Both sentences name this iPhone or iPad.
            for key in ["home.empty.step.scan", "peer.permissions.pending.hint"] {
                XCTAssertTrue(bundle.localizedString(forKey: key, value: nil, table: nil).contains("%@"), "\(language): \(key)")
            }
        }
        XCTAssertTrue(L(.homeEmptyStepScan("Test iPad")).contains("Test iPad"))
        XCTAssertTrue(L(.peerPermissionsPendingHint("Test iPad")).contains("Test iPad"))
    }
}
#endif
