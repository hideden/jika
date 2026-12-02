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
        let settings = NavigationStack { PhoneSettings(connections: connections) }.defaultAppStorage(defaults)
        let rows = try await renderedRows(settings, height: 560, named: "Unpaired phone settings")
        let text = rows.joined().filter { !$0.isWhitespace }
        XCTAssertTrue(text.contains(identity.fingerprint), rows.description)
    }

    func testTerminalMenuShowsSettingsConnectionDetailsAndReturn() async throws {
        let model = SessionModel(role: .phone)
        let terminal = TerminalPage(model: model, display: model.terminalDisplay, peerName: "hideden-macbook")
        let rows = try await renderedRows(terminal.menu, height: 270, named: "Terminal menu")
        try assertOrder(["Terminal", "Terminal settings", "Connected to", "Round-trip time",
                         "Back to connection"], in: rows)
        XCTAssertFalse(rows.contains { $0.localizedCaseInsensitiveContains("Dictation") }, rows.description)
        XCTAssertTrue(rows.contains { $0.contains("hideden-macbook") }, rows.description)
        XCTAssertFalse(rows.contains { $0.localizedCaseInsensitiveContains("Open Screen Sharing") })
        XCTAssertFalse(rows.contains { $0.localizedCaseInsensitiveContains("Paste History") }, rows.description)
    }

    func testScreenMenuShowsSettingsVideoMetricsAndReturn() async throws {
        let screen = ScreenFloatingMenu(page: .constant(.main), screen: GuestConnectionModel(),
                                        receivedSize: nil, onReturn: {})
        let rows = try await renderedRows(screen.menu, height: 304, named: "Screen sharing menu")
        try assertOrder(["Screen Sharing", "Screen sharing settings", "Incoming video bitrate",
                         "Display frame rate", "Video resolution", "Video codec", "Back to connection"], in: rows)
        XCTAssertFalse(rows.contains { $0.localizedCaseInsensitiveContains("Dictation") }, rows.description)
        XCTAssertFalse(rows.contains { $0.localizedCaseInsensitiveContains("Open Terminal") })
        XCTAssertFalse(rows.contains { $0.localizedCaseInsensitiveContains("Paste") }, rows.description)
    }

    func testControllableScreenMenuShowsClipboardAndHistoryActions() async throws {
        let screen = ScreenFloatingMenu(page: .constant(.main), screen: GuestConnectionModel(),
                                        receivedSize: CGSize(width: 1280, height: 800), inputTarget: UUID(), onReturn: {})
        let rows = try await renderedRows(screen.menu, height: 400, named: "Screen sharing paste menu") { view in
            @MainActor func findPasteControl(in view: UIView) -> UIPasteControl? {
                if let control = view as? UIPasteControl { return control }
                for child in view.subviews {
                    if let control = findPasteControl(in: child) { return control }
                }
                return nil
            }
            // UIKit can omit the system paste button from rendered images.
            let control = try XCTUnwrap(findPasteControl(in: view))
            XCTAssertNotNil(control.window)
            XCTAssertNotNil(control.target)
            XCTAssertFalse(control.isHidden)
            XCTAssertGreaterThan(control.bounds.width, 0)
            XCTAssertGreaterThan(control.bounds.height, 0)
        }
        try assertOrder(["Screen sharing settings", "Paste History", "Incoming video bitrate"], in: rows)
    }

    private func assertOrder(_ labels: [String], in lines: [String], file: StaticString = #filePath,
                             line: UInt = #line) throws {
        var remaining = lines[...]
        for label in labels {
            let index = try XCTUnwrap(remaining.firstIndex { $0.localizedCaseInsensitiveContains(label) },
                                      "Missing or out of order: \(label) in \(lines)", file: file, line: line)
            remaining = remaining.suffix(from: remaining.index(after: index))
        }
    }
}

@MainActor
extension XCTestCase {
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
