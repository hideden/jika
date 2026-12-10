import XCTest
#if os(macOS)
import WebKit
#endif
@testable import JIKA

final class LocalizationTests: XCTestCase {
    func testCompiledCatalogContainsBothTranslationsForEveryKey() throws {
        func entries(in language: String) throws -> [String: String] {
            let url = try XCTUnwrap(Bundle.main.url(forResource: "Localizable", withExtension: "strings",
                                                    subdirectory: nil, localization: language))
            let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil)
            return try XCTUnwrap(plist as? [String: String])
        }
        let english = try entries(in: "en")
        let japanese = try entries(in: "ja")
        XCTAssertFalse(english.isEmpty)
        XCTAssertEqual(Set(english.keys), Set(japanese.keys))
        for (key, value) in english {
            XCTAssertNotNil(key.range(of: #"^[a-z]+(?:\.[a-z]+)+$"#, options: .regularExpression), key)
            XCTAssertFalse(value.isEmpty, key)
            XCTAssertFalse(japanese[key, default: ""].isEmpty, key)
        }
    }

    func testMacBannerBodiesResolveInEachShippedLocalization() throws {
        for language in ["en", "ja"] {
            let directory = try XCTUnwrap(Bundle.main.url(forResource: language, withExtension: "lproj"))
            let bundle = try XCTUnwrap(Bundle(url: directory))
            for kind in ["connection", "registration", "guest"] {
                for event in ["request", "response"] {
                    let key = "notification.\(kind).\(event).body"
                    let body = bundle.localizedString(forKey: key, value: nil, table: nil)
                    XCTAssertNotEqual(body, key, "\(language): \(key)")
                    XCTAssertFalse(body.isEmpty, "\(language): \(key)")
                }
            }
        }
    }

    func testBothAppLanguagesIncludeInterfaceAndPermissionText() throws {
        for (language, region, action, cameraPhrase) in [
            ("en", "en-GB", "Disconnect", "camera"),
            ("ja", "ja-JP", JapaneseSample.text("action.disconnect"), JapaneseSample.text("permission.camera"))
        ] {
            XCTAssertEqual(Bundle.preferredLocalizations(from: Bundle.main.localizations, forPreferences: [region]).first, language)
            let directory = try XCTUnwrap(Bundle.main.url(forResource: language, withExtension: "lproj"))
            let bundle = try XCTUnwrap(Bundle(url: directory))
            XCTAssertEqual(bundle.localizedString(forKey: "connection.disconnect", value: nil, table: nil), action)
            XCTAssertTrue(bundle.localizedString(forKey: "NSCameraUsageDescription", value: "", table: "InfoPlist").contains(cameraPhrase))
        }
    }

    func testTabConfirmationFormatsNumberAndPreservesUserSuppliedTitle() throws {
        let title = "Café 100% zsh"
        let number = 42
        let message = L(.terminalTabCloseConfirm(number, title))
        switch Bundle.main.preferredLocalizations.first {
        case "en": XCTAssertEqual(message, "Close tab 42 “Café 100% zsh”?")
        case "ja": XCTAssertEqual(message, JapaneseSample.text("tab.close.confirmation"))
        default: XCTFail("Unexpected app language")
        }
    }

    @MainActor
    func testConnectionSummaryTranslatesEveryWebRTCState() {
        let states = ["new", "connecting", "connected", "disconnected", "failed", "closed"]
        let expected = Bundle.main.preferredLocalizations.first == "ja"
            ? states.map { JapaneseSample.text("connection." + $0) }
            : ["Preparing to connect", "Connecting the devices", "Connected", "Disconnected", "Couldn’t Connect", "Connection ended"]
        XCTAssertEqual(states.map { ConnectionDetailsView.connectionStateLabel($0) }, expected)
        XCTAssertEqual(ConnectionDetailsView.connectionStateLabel("future-state"), "future-state")
    }

    #if os(macOS)
    @MainActor
    func testBundledKeyboardUsesTheAppLanguageForSpokenKeyNames() async throws {
        let display = TerminalDisplay()
        _ = try await display.snapshot()
        let web = try XCTUnwrap(display.desktopWebView)
        let result = try await web.callAsyncJavaScript("""
            const closed = document.getElementById('terminal-closed-keys');
            const custom = document.getElementById('terminal-custom-keys');
            TerminalKeyboardLayout.render(custom, closed, {width: 390, height: 844, full: true});
            const names = ['Esc', 'Left', 'Down', 'Up', 'Right', 'Enter'].map(
                key => closed.querySelector('[data-key="' + key + '"]').getAttribute('aria-label'));
            names.push(custom.querySelector('[data-key="Tab"]').getAttribute('aria-label'));
            names.push(custom.querySelector('[data-key="Backspace"]').getAttribute('aria-label'));
            names.push(document.querySelector('#keys [data-pinned]').getAttribute('aria-label'));
            return names;
            """, arguments: [:], in: nil, contentWorld: .page)
        let names = try XCTUnwrap(result as? [String])
        let keys = ["keyboard.escape", "keyboard.left", "keyboard.down", "keyboard.up", "keyboard.right",
                    "keyboard.return", "keyboard.tab", "keyboard.backspace", "keyboard.return"]
        let expected = keys.map { Bundle.main.localizedString(forKey: $0, value: nil, table: nil) }
        XCTAssertTrue(zip(keys, expected).allSatisfy { $0 != $1 })
        XCTAssertEqual(names, expected)
    }

    func testSavedDeviceNamesUseTheCurrentLanguageOnlyForGeneratedNames() {
        let id = "0123456789ABCDEF"
        let fallback = L(.deviceGeneratedName(String(id.prefix(8))))
        XCTAssertEqual(TerminalPerson.Device(id: id, name: "", registrationID: UUID()).displayName, fallback)
        XCTAssertEqual(TerminalPerson.Device(id: id, name: "Café Mac", registrationID: UUID()).displayName, "Café Mac")
    }
    #endif
}
