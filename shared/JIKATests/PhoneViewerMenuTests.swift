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
        let settings = NavigationStack { PhoneSettings(connections: connections) }
            .environmentObject(PhoneAppLock(defaults: defaults))
            .defaultAppStorage(defaults)
        let rows = try await renderedRows(settings, height: 560, named: "Unpaired phone settings")
        let text = rows.joined().filter { !$0.isWhitespace }
        XCTAssertTrue(text.contains(identity.fingerprint), rows.description)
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
        for rows in [terminalRows, screenRows] {
            XCTAssertFalse(rows.contains { $0.localizedCaseInsensitiveContains("Keyboard on tap") }, rows.description)
            XCTAssertTrue(rows.contains { $0.localizedCaseInsensitiveContains("JIKA Keyboard") }, rows.description)
            XCTAssertTrue(rows.joined(separator: " ").localizedCaseInsensitiveContains("Change for this session"), rows.description)
            XCTAssertTrue(rows.joined(separator: " ").localizedCaseInsensitiveContains("Edit defaults"), rows.description)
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
            let rows = try await renderedRows(settings, height: 410, named: "Three-finger swipes \(enabled)")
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
        let rows = try await renderedRows(screen.menu, height: 350, named: "Screen sharing menu") { view in
            let control = try XCTUnwrap(self.findView(UISwitch.self, in: view))
            XCTAssertTrue(control.isEnabled)
            XCTAssertFalse(control.isOn)
            XCTAssertFalse(viewer.screenAudioEnabled)
            for enabled in [true, false] {
                control.setOn(enabled, animated: false)
                control.sendActions(for: .valueChanged)
                XCTAssertEqual(viewer.screenAudioEnabled, enabled)
            }
        }
        // The four stream metrics share one unlabelled monospaced line.
        try assertOrder(["Screen Sharing", "Listen to Mac Audio", "Screen sharing settings", "Back to connection"], in: rows)
        XCTAssertFalse(rows.contains { $0.localizedCaseInsensitiveContains("Dictation") }, rows.description)
        XCTAssertFalse(rows.contains { $0.localizedCaseInsensitiveContains("Open Terminal") })
        XCTAssertFalse(rows.contains { $0.localizedCaseInsensitiveContains("Paste") }, rows.description)
    }

    func testControllableScreenMenuShowsClipboardAndHistoryActions() async throws {
        let screen = ScreenFloatingMenu(page: .constant(.main), screen: GuestConnectionModel(),
                                        receivedSize: CGSize(width: 1280, height: 800), inputTarget: UUID(), onReturn: {})
        try await assertPasteButtonsSideBySide(in: screen.menu, height: 354, named: "Screen sharing paste menu")
    }

    private func findView<T: UIView>(_ type: T.Type, in view: UIView) -> T? {
        if let control = view as? T { return control }
        return view.subviews.lazy.compactMap { self.findView(type, in: $0) }.first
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
