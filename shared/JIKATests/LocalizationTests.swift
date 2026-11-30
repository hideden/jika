import XCTest
#if os(macOS)
import WebKit
#endif
@testable import JIKA

final class LocalizationTests: XCTestCase {
    func testBothAppLanguagesIncludeInterfaceAndPermissionText() throws {
        for (language, region, action, cameraPhrase) in [
            ("en", "en-GB", "Disconnect", "camera"),
            ("ja", "ja-JP", "切断", "カメラ")
        ] {
            XCTAssertEqual(Bundle.preferredLocalizations(from: Bundle.main.localizations, forPreferences: [region]).first, language)
            let directory = try XCTUnwrap(Bundle.main.url(forResource: language, withExtension: "lproj"))
            let bundle = try XCTUnwrap(Bundle(url: directory))
            XCTAssertEqual(bundle.localizedString(forKey: "切断", value: "切断", table: nil), action)
            XCTAssertTrue(bundle.localizedString(forKey: "NSCameraUsageDescription", value: "", table: "InfoPlist").contains(cameraPhrase))
        }
    }

    func testTabConfirmationFormatsNumberAndPreservesUserSuppliedTitle() throws {
        let title = "作業用 zsh"
        let number = 42
        let message = L("タブ \(number)「\(title)」を閉じますか？")
        switch Bundle.main.preferredLocalizations.first {
        case "en": XCTAssertEqual(message, "Close tab 42 “作業用 zsh”?")
        case "ja": XCTAssertEqual(message, "タブ 42「作業用 zsh」を閉じますか？")
        default: XCTFail("Unexpected app language")
        }
    }

    @MainActor
    func testConnectionSummaryTranslatesEveryWebRTCState() {
        let states = ["new", "connecting", "connected", "disconnected", "failed", "closed"]
        let expected = Bundle.main.preferredLocalizations.first == "ja"
            ? ["接続を準備中", "端末間で接続中", "接続済み", "未接続", "接続できませんでした", "接続が終了しました"]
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
            const names = ['Esc', 'Tab', 'ShiftTab', 'Left', 'Down', 'Up', 'Right', 'Enter'].map(
                key => closed.querySelector('[data-key="' + key + '"]').getAttribute('aria-label'));
            names.push(custom.querySelector('[data-key="Backspace"]').getAttribute('aria-label'));
            names.push(document.querySelector('#keys [data-pinned]').getAttribute('aria-label'));
            return names;
            """, arguments: [:], in: nil, contentWorld: .page)
        let names = try XCTUnwrap(result as? [String])
        let expected = Bundle.main.preferredLocalizations.first == "ja"
            ? ["エスケープ", "タブキー", "シフト＋タブ", "左矢印", "下矢印", "上矢印", "右矢印", "リターン", "バックスペース", "リターン"]
            : ["Escape", "Tab key", "Shift+Tab", "Left arrow", "Down arrow", "Up arrow", "Right arrow", "Return", "Backspace", "Return"]
        XCTAssertEqual(names, expected)
    }

    func testSavedDeviceNamesUseTheCurrentLanguageOnlyForGeneratedNames() {
        let id = "0123456789ABCDEF"
        let fallback = L("端末 \(String(id.prefix(8)))")
        XCTAssertEqual(TerminalPerson.Device(id: id, name: "").displayName, fallback)
        XCTAssertEqual(TerminalPerson.Device(id: id, name: "端末 01234567").displayName, fallback)
        XCTAssertEqual(TerminalPerson.Device(id: id, name: "作業用 Mac").displayName, "作業用 Mac")
    }
    #endif
}
