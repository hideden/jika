#if os(iOS)
import SwiftUI
import Vision
import XCTest
@testable import JIKA

@MainActor
final class PhoneViewerMenuTests: XCTestCase {
    func testUnpairedPhoneSettingsShowTheCompleteLocalFingerprint() async throws {
        let suite = "JIKA.PhoneSettingsFingerprint." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let identity = try PairingIdentity(keyMaterial: Data(repeating: 0, count: 64), defaults: defaults, now: Date.init)
        let model = SessionModel(role: .phone, identityProvider: { identity }, cloudPreferences: defaults)
        XCTAssertTrue(model.registeredPeerFingerprints.isEmpty)
        let connections = OutgoingConnections(setup: model, localDiscovery: nil)
        // The fingerprint moved from the settings root to the Connections page.
        let settings = NavigationStack { PhoneSettings(connections: connections).connectionSettings }
            .environmentObject(PhoneAppLock(defaults: defaults))
            .defaultAppStorage(defaults)
        let rows = try await renderedRows(settings, height: 560, named: "Unpaired phone settings")
        let text = rows.joined().filter { !$0.isWhitespace }
        XCTAssertTrue(text.contains(identity.fingerprint), rows.description)
    }

    func testConnectionMethodsSayWhatTheyAreForAndFoldTheWiFiList() async throws {
        let suite = "JIKA.PhoneRouteSettings." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let identity = try PairingIdentity(keyMaterial: Data(repeating: 0, count: 64), defaults: defaults, now: Date.init)
        let model = SessionModel(role: .phone, identityProvider: { identity }, cloudPreferences: defaults)
        func letters(_ rows: [String]) -> String { rows.joined().lowercased().filter(\.isLetter) }

        let methods = Form { ConnectionRouteSettings(model: model) }.defaultAppStorage(defaults)
        let methodRows = try await renderedRows(methods, height: 600, named: "Connection methods")
        for phrase in ["pushnotifications", "guestconnection", "appleaccount"] {
            XCTAssertTrue(letters(methodRows).contains(phrase), methodRows.description)
        }
        XCTAssertFalse(letters(methodRows).contains("apns"), methodRows.description)

        let direct = Form { LANConnectionSettings { EmptyView() } }
        let directRows = try await renderedRows(direct, height: 420, named: "Direct connection on Wi-Fi")
        XCTAssertTrue(letters(directRows).contains("connectdirectlyonthesamewifi"), directRows.description)
        // The list follows the app-wide switch, which this test leaves as it found it.
        XCTAssertEqual(letters(directRows).contains("addwifi"), LANConnectionMonitor.shared.rules.isEnabled,
                       directRows.description)
        if !LANConnectionMonitor.shared.rules.isEnabled {
            XCTAssertFalse(letters(directRows).contains("ssid"), directRows.description)
        }
    }

    func testDirectStatusNamesTheWiFiThatQualifies() {
        var rules = LANConnectionRules()
        rules.isEnabled = true
        rules.addSSID("home-5G")
        XCTAssertEqual(LANDirectStatus(allowed: true, currentSSIDs: ["home-5G"], rules: rules), .wifi("home-5G"))
        XCTAssertEqual(LANDirectStatus(allowed: false, currentSSIDs: ["cafe"], rules: rules), .unlistedWiFi("cafe"))
        XCTAssertEqual(LANDirectStatus(allowed: false, currentSSIDs: [], rules: rules), .unavailable)
        XCTAssertTrue(LANDirectStatus.wifi("home-5G").qualifies)
        XCTAssertFalse(LANDirectStatus.unlistedWiFi("cafe").qualifies)
    }

    func testScreenSharingSettingsSplitQualityAndControlWithoutRepeatingThePageTitle() async throws {
        let suite = "JIKA.ScreenSettingsPage." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let page = Form { ScreenQualitySettings() }.defaultAppStorage(defaults)
        let rows = try await renderedRows(page, height: 560, named: "Screen sharing settings page")
        try assertOrder(["Quality", "Minimum frame rate", "Control", "Cursor", "swipes"], in: rows)
        let text = rows.joined().lowercased().filter(\.isLetter)
        XCTAssertFalse(text.contains("screensharing"), rows.description)
        for phrase in ["sharpertext", "smoothermotion", "maccursor"] {
            XCTAssertTrue(text.contains(phrase), rows.description)
        }
        XCTAssertFalse(text.contains("usethemaccursor"), rows.description)
    }

    func testTerminalMenuShowsSettingsConnectionDetailsAndReturn() async throws {
        let model = SessionModel(role: .phone)
        let terminal = TerminalPage(model: model, peerName: "hideden-macbook")
        let rows = try await renderedRows(terminal.menu, height: 270, named: "Terminal menu")
        try assertOrder(["Terminal", "Terminal settings", "Connected to", "Round-trip time",
                         "Back to connection"], in: rows)
        XCTAssertFalse(rows.contains { $0.localizedCaseInsensitiveContains("Dictation") }, rows.description)
        XCTAssertTrue(rows.contains { $0.contains("hideden-macbook") }, rows.description)
        XCTAssertFalse(rows.contains { $0.localizedCaseInsensitiveContains("Open Screen Sharing") })
        XCTAssertFalse(rows.contains { $0.localizedCaseInsensitiveContains("Paste History") }, rows.description)
    }

    func testTerminalAndScreenKeepCustomKeyboardSettingsWithoutKeyboardOnTap() async throws {
        let suite = "jika.test.keyboard-on-tap." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let terminal = CustomKeyboardSettings(scope: .terminal, session: KeyboardLayoutSession(.terminal)).defaultAppStorage(defaults)
        let terminalRows = try await renderedRows(terminal, height: 440, named: "Terminal keyboard settings")
        let screen = CustomKeyboardSettings(scope: .screen, session: KeyboardLayoutSession(.screen)).defaultAppStorage(defaults)
        let screenRows = try await renderedRows(screen, height: 440, named: "Screen sharing keyboard settings")
        for (rows, layout) in [(terminalRows, "Terminal Standard"), (screenRows, "Screen Sharing Standard")] {
            let text = rows.joined(separator: " ")
            XCTAssertFalse(rows.contains { $0.localizedCaseInsensitiveContains("Keyboard on tap") }, rows.description)
            XCTAssertTrue(rows.contains { $0.localizedCaseInsensitiveContains("JIKA Keyboard") }, rows.description)
            // The row names the layout in use, and the note says a choice here lasts only for this connection.
            XCTAssertTrue(text.localizedCaseInsensitiveContains(layout), rows.description)
            XCTAssertTrue(text.localizedCaseInsensitiveContains("only for this connection"), rows.description)
        }
    }

    func testKeyboardLayoutDownloadLinkIsShownBeforeAndAfterImport() async throws {
        let suite = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let library = KeyboardLayoutLibrary(directory: directory, preferences: defaults)
        let view = NavigationStack { KeyboardLayoutLibraryView(library: library) }
        let empty = try await renderedRows(view, height: 560, named: "Empty keyboard layout library")

        let url = try XCTUnwrap(Bundle(for: type(of: self)).url(forResource: "jika-standard-terminal.jikakey", withExtension: "json"))
        try await library.importFile(at: url)
        let populated = try await renderedRows(view, height: 560, named: "Populated keyboard layout library")

        for rows in [empty, populated] {
            let text = rows.joined().lowercased().filter(\.isLetter)
            XCTAssertTrue(text.contains("importalayout"), rows.description)
            XCTAssertTrue(text.contains("browseofficiallayouts"), rows.description)
        }
    }

    func testThreeFingerSwitchShowsSendMethodOnlyWhenEnabled() async throws {
        let suite = "JIKA.SwipeSettingsMenu." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for enabled in [false, true] {
            defaults.set(enabled, forKey: ThreeFingerSwipePreferences.enabledKey)
            let settings = ScreenViewerSettings(receivedSize: nil, directSwipeFingerCounts: [3])
                .defaultAppStorage(defaults)
            // The slider's two end labels add a line to this panel.
            let rows = try await renderedRows(settings, height: 440, named: "Three-finger swipes \(enabled)")
            let text = rows.joined().lowercased().filter(\.isLetter)
            XCTAssertTrue(text.contains("usethreefingerswipes"), rows.description)
            XCTAssertEqual(text.contains("sendas"), enabled, rows.description)
            XCTAssertEqual(text.contains("keyboard") && text.contains("shortcuts"), enabled, rows.description)
            XCTAssertFalse(text.contains("fourfinger"), rows.description)
        }
    }

    func testViewOnlyScreenMenuCanToggleAudioAndShowsSettingsMetricsAndReturn() async throws {
        let session = SessionModel(role: .phone)
        let viewer = GuestConnectionModel(registeredSession: session, id: UUID(), isHost: false,
                                          preference: ScreenVideoPreference(), qualityPreferences: .standard, onEnd: {})
        defer { viewer.stop() }
        XCTAssertFalse(viewer.canSendRemoteControl)
        let screen = ScreenFloatingMenu(page: .constant(.main), screen: viewer,
                                        receivedSize: nil, onReturn: {})
        let rows = try await renderedRows(screen.menu, height: 394, named: "Screen sharing menu") { view in
            let switches = self.switches(in: view).sorted {
                $0.convert($0.bounds, to: view).midY < $1.convert($1.bounds, to: view).midY
            }
            XCTAssertEqual(switches.count, 2)
            let control = try XCTUnwrap(switches.first)
            let mic = try XCTUnwrap(switches.last)
            XCTAssertTrue(control.isEnabled)
            XCTAssertFalse(control.isOn)
            XCTAssertFalse(viewer.screenAudioEnabled)
            for enabled in [true, false] {
                control.setOn(enabled, animated: false)
                control.sendActions(for: .valueChanged)
                XCTAssertEqual(viewer.screenAudioEnabled, enabled)
                XCTAssertEqual(viewer.microphone.state, .off)
            }
            XCTAssertTrue(mic.isEnabled)
            XCTAssertFalse(mic.isOn)
            // A request can be cancelled before any host accepts or iOS starts recording.
            mic.setOn(true, animated: false)
            mic.sendActions(for: .valueChanged)
            XCTAssertEqual(viewer.microphone.state, .requesting)
            XCTAssertFalse(viewer.screenAudioEnabled)
            mic.setOn(false, animated: false)
            mic.sendActions(for: .valueChanged)
            XCTAssertEqual(viewer.microphone.state, .off)
        }
        // The four stream metrics share one unlabelled monospaced line.
        // The microphone label can wrap onto two OCR lines at phone widths.
        XCTAssertTrue(rows.joined(separator: " ").contains("Send Microphone to Mac"), rows.description)
        try assertOrder(["Screen Sharing", "Listen to Mac Audio", "Send Microphone",
                         "Screen sharing settings", "Back to connection"], in: rows)
        XCTAssertFalse(rows.contains { $0.localizedCaseInsensitiveContains("Dictation") }, rows.description)
        XCTAssertFalse(rows.contains { $0.localizedCaseInsensitiveContains("Open Terminal") })
        XCTAssertFalse(rows.contains { $0.localizedCaseInsensitiveContains("Paste") }, rows.description)
    }

    func testControllableScreenMenuShowsClipboardAndHistoryActions() async throws {
        let screen = ScreenFloatingMenu(page: .constant(.main), screen: GuestConnectionModel(),
                                        receivedSize: CGSize(width: 1280, height: 800), inputTarget: UUID(), onReturn: {})
        try await assertPasteButtonsSideBySide(in: screen.menu, height: 398, named: "Screen sharing paste menu")
    }

    func testPasteActionsLayOutWithoutReadingTheClipboard() {
        let actions = ViewerMenuPasteActions(menuID: "test.menu", readClipboard: {
            XCTFail("Displaying paste actions must not access the clipboard")
            return []
        }, onPaste: { _ in XCTFail("Unexpected paste") }, openHistory: {})
        func height(_ size: DynamicTypeSize) -> CGFloat {
            let host = UIHostingController(rootView: actions.dynamicTypeSize(size))
            return host.sizeThatFits(in: CGSize(width: 308, height: 400)).height
        }
        XCTAssertEqual(height(.large), ViewerMenuPasteActions.idealHeight, accuracy: 1)
        XCTAssertGreaterThanOrEqual(height(.accessibility2), 2 * 44 + 8, "Both actions need full tap targets")
    }

    private func switches(in view: UIView) -> [UISwitch] {
        if let control = view as? UISwitch { return [control] }
        return view.subviews.flatMap { switches(in: $0) }
    }
}

@MainActor
extension XCTestCase {
    func assertPasteButtonsSideBySide(in menu: some View, height: CGFloat, named name: String,
                                      file: StaticString = #filePath, line: UInt = #line) async throws {
        for (language, paste, history) in [("en", "Paste", "Paste History"), ("ja", "ペースト", "貼り付け履歴")] {
            let image = try await capture(menu, height: height, named: name, language: language)
            let cgImage = try XCTUnwrap(image.cgImage)
            func labelBounds(_ label: String, inHalfStartingAt x: CGFloat) throws -> CGRect {
                let request = VNRecognizeTextRequest()
                request.recognitionLanguages = [language == "ja" ? "ja-JP" : "en-US"]
                request.regionOfInterest = CGRect(x: x, y: 0, width: 0.5, height: 1)
                try VNImageRequestHandler(cgImage: cgImage).perform([request])
                let match = request.results?.first {
                    let text = $0.topCandidates(1).first?.string.filter { !$0.isWhitespace } ?? ""
                    return text.contains(label.filter { !$0.isWhitespace })
                }
                return try XCTUnwrap(match?.boundingBox, "Missing \(label) in \(name)", file: file, line: line)
            }
            let left = try labelBounds(paste, inHalfStartingAt: 0)
            let right = try labelBounds(history, inHalfStartingAt: 0.5)
            XCTAssertEqual(left.midY, right.midY, accuracy: min(left.height, right.height) / 2, file: file, line: line)
        }
    }

    func assertOrder(_ labels: [String], in lines: [String], file: StaticString = #filePath,
                     line: UInt = #line) throws {
        var remaining = lines[...]
        for label in labels {
            let index = try XCTUnwrap(remaining.firstIndex { $0.localizedCaseInsensitiveContains(label) },
                                      "Missing or out of order: \(label) in \(lines)", file: file, line: line)
            remaining = remaining.suffix(from: remaining.index(after: index))
        }
    }

    func renderedRows(_ menu: some View, height: CGFloat, named name: String,
                      inspect: (@MainActor (UIView) throws -> Void)? = nil) async throws -> [String] {
        let image = try await capture(menu, height: height, named: name, language: "en", inspect: inspect)
        _ = try await capture(menu, height: height, named: name, language: "ja")
        let request = VNRecognizeTextRequest()
        request.recognitionLanguages = ["en-US"]
        let cgImage = try XCTUnwrap(image.cgImage)
        try VNImageRequestHandler(cgImage: cgImage).perform([request])
        return (request.results ?? []).sorted { $0.boundingBox.midY > $1.boundingBox.midY }
            .compactMap { $0.topCandidates(1).first?.string }
    }

    private func capture(_ menu: some View, height: CGFloat, named name: String, language: String,
                         inspect: (@MainActor (UIView) throws -> Void)? = nil) async throws -> UIImage {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let container = UIViewController()
        window.rootViewController = container
        window.isHidden = false
        defer { window.isHidden = true }
        let size = CGSize(width: 320, height: height)
        let host = UIHostingController(rootView: menu
            .frame(width: size.width, height: size.height)
            .background(Color.black)
            .environment(\.locale, Locale(identifier: language))
            .environment(\.colorScheme, .dark)
            .dynamicTypeSize(.large)
            .ignoresSafeArea())
        container.addChild(host)
        container.view.layoutIfNeeded()
        let available = container.view.safeAreaLayoutGuide.layoutFrame
        host.view.bounds.size = size
        // A popover lives inside the safe area. Under the status bar UIKit
        // applies a scroll-edge blur to the header in the rendered image.
        host.view.center = CGPoint(x: available.midX, y: available.midY)
        container.view.addSubview(host.view)
        host.didMove(toParent: container)
        host.view.layoutIfNeeded()
        await Task.yield()
        try inspect?(host.view)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        let image = UIGraphicsImageRenderer(bounds: host.view.bounds, format: format).image { _ in
            host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = "\(name) (\(language))"
        attachment.lifetime = .keepAlways
        add(attachment)

        return image
    }
}
#endif
