#if os(iOS)
import CoreMedia
import CoreVideo
import CryptoKit
import SwiftUI
import UIKit
import WebKit
import XCTest
@testable import JIKA

/// Takes the App Store screenshots from the phone's real screens.
///
/// A demo Mac runs in this process and talks to the phone over the real connection, so each screen is the
/// app as shipped, showing made-up content instead of anyone's Mac. Only
/// design/appstore-2026-12-09/capture.py runs it: it passes the folders through TEST_RUNNER_ variables and
/// photographs the simulator each time a scene asks. Without them the test is skipped.
@MainActor
final class AppStoreScreenshotTests: XCTestCase {
    func testCaptureAppStoreScreens() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let output = environment["JIKA_SCREENSHOT_DIR"], let demo = environment["JIKA_SCREENSHOT_DEMO"] else {
            throw XCTSkip("Runs from design/appstore-2026-12-09/capture.py")
        }
        let content = try ScreenshotContent(folder: URL(fileURLWithPath: demo, isDirectory: true))
        let scenes = (environment["JIKA_SCREENSHOT_SCENES"] ?? "terminal,split,screen,keys-full,keys-snippets,keys-commands")
            .split(separator: ",").map(String.init)
        let studio = ScreenshotStudio(content: content, output: URL(fileURLWithPath: output, isDirectory: true))
        do {
            try await studio.start()
            for scene in scenes { try await studio.show(scene) }
        } catch {
            note("failed: \(error)")
            for entry in DebugLogStore.shared.entries.suffix(80) { note("log " + entry.line) }
            try? await studio.captureFailure()
            await studio.stop()
            throw error
        }
        await studio.stop()
    }
}

/// The made-up Mac, files, terminal sessions and site, read from the demo folder for one language.
private struct ScreenshotContent {
    struct Tab: Decodable {
        let title: String
        let file: String
    }

    struct Folder: Decodable {
        let name: String
        /// Entries by folder path, "" for the shared folder itself.
        let entries: [String: [Entry]]
    }

    struct Entry: Decodable {
        let name: String
        let folder: Bool?
        let size: Int64?
        let modified: String?
    }

    struct Settings: Decodable {
        let macName: String
        let otherMacName: String
        let tabs: [Tab]
        let folder: Folder
        let sitePort: UInt16
        let imagePath: String
    }

    let folder: URL
    let settings: Settings

    init(folder: URL) throws {
        self.folder = folder
        settings = try JSONDecoder().decode(Settings.self, from: Data(contentsOf: folder.appendingPathComponent("demo.json")))
    }

    func terminal(_ file: String) throws -> Data {
        try Data(contentsOf: folder.appendingPathComponent("terminal").appendingPathComponent(file))
    }

    func sitePage(_ path: String) -> (Data, String)? {
        var relative = path.split(separator: "?").first.map(String.init) ?? "/"
        if relative.hasSuffix("/") { relative += "index.html" }
        let file = folder.appendingPathComponent("site").appendingPathComponent(String(relative.dropFirst()))
        guard !relative.contains(".."), let data = try? Data(contentsOf: file) else { return nil }
        let type = switch file.pathExtension {
        case "html": "text/html; charset=utf-8"
        case "css": "text/css; charset=utf-8"
        case "js": "text/javascript; charset=utf-8"
        case "svg": "image/svg+xml"
        case "png": "image/png"
        default: "application/octet-stream"
        }
        return (data, type)
    }

    /// The home page with its stylesheet inlined, for a page loaded without the relay.
    func sitePageWithStyles() -> String? {
        guard let (page, _) = sitePage("/"), let (css, _) = sitePage("/assets/site.css") else { return nil }
        return String(decoding: page, as: UTF8.self).replacingOccurrences(
            of: #"<link rel="stylesheet" href="/assets/site.css">"#,
            with: "<style>" + String(decoding: css, as: UTF8.self) + "</style>")
    }

    /// A keyboard layout file, as a person imports one into the app.
    func keyboard(_ name: String) throws -> Data {
        try Data(contentsOf: folder.appendingPathComponent("keyboards").appendingPathComponent(name + ".jikakey.json"))
    }

    /// How a layout is shown: with the number row (the keyboard's "full" setting), and after pressing keys that
    /// move to a page other than the one it opens on.
    struct KeyboardScene: Decodable {
        var full: Bool?
        var taps: [String]?
    }

    func keyboardScene(_ name: String) throws -> KeyboardScene {
        let file = folder.appendingPathComponent("keyboards").appendingPathComponent(name + ".scene.json")
        guard FileManager.default.fileExists(atPath: file.path) else { return KeyboardScene() }
        return try JSONDecoder().decode(KeyboardScene.self, from: Data(contentsOf: file))
    }

    func image(_ name: String) throws -> Data {
        try Data(contentsOf: folder.appendingPathComponent(name))
    }
}

@MainActor
private final class ScreenshotStudio {
    private let content: ScreenshotContent
    private let output: URL
    private var suites: [String] = []
    private var savedDisplayName: Any?
    private var savedTerminalProfile: TerminalAppearance?
    /// The layout a "keys-" scene imported, and the terminal's keyboard settings before it.
    private var importedKeyboard: (id: UUID, previous: KeyboardLayoutChoice?, settings: [(String, Any?)])?
    private let isPad = UIDevice.current.userInterfaceIdiom == .pad
    private var fixedOrientation = false
    private var stun: LoopbackSTUN?
    private var connections: OutgoingConnections!
    private var mac: DemoMac!
    private var link: OutgoingConnections.Link!
    private var window: UIWindow?
    private var root: UIViewController?
    private var tool: UIViewController?
    private let presenter = PhonePeerPresenter()
    private var appLock: PhoneAppLock!

    init(content: ScreenshotContent, output: URL) {
        self.content = content
        self.output = output
    }

    // MARK: Setup

    private func identity() throws -> (PairingIdentity, UserDefaults) {
        let name = "JIKA.screenshots." + UUID().uuidString
        suites.append(name)
        let defaults = UserDefaults(suiteName: name)!
        let keys = Curve25519.Signing.PrivateKey().rawRepresentation + Curve25519.KeyAgreement.PrivateKey().rawRepresentation
        return (try PairingIdentity(keyMaterial: keys, defaults: defaults, now: Date.init), defaults)
    }

    func start() async throws {
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let settings = content.settings
        // The demo Mac shares this process, so it announces the name saved for this device.
        savedDisplayName = UserDefaults.standard.object(forKey: DeviceDisplayName.preferenceKey)
        if isPad {
            // The app's own text-size setting: the default suits a phone, and reads small on a 13-inch iPad.
            savedTerminalProfile = TerminalProfileStore.shared.profile
            var larger = TerminalProfileStore.shared.profile
            larger.fontSize = 17
            TerminalProfileStore.shared.save(larger)
        }
        UserDefaults.standard.set(settings.macName, forKey: DeviceDisplayName.preferenceKey)

        let mailbox = TestCloudMailbox(sharesAppleAccount: true)
        let (phone, phonePreferences) = try identity()
        let (macIdentity, macPreferences) = try identity()
        let (other, _) = try identity()
        try phone.pair(with: macIdentity.pairingCode)
        try macIdentity.pair(with: phone.pairingCode)
        try phone.pair(with: other.pairingCode)
        let directory = InMemoryPersonalDirectory()
        let devices = [PersonalDevice(id: macIdentity.fingerprint, name: settings.macName, kind: .mac),
                       PersonalDevice(id: other.fingerprint, name: settings.otherMacName, kind: .mac)]
        for device in devices { _ = try await directory.register(device) }

        let setup = SessionModel(role: .phone, identityProvider: { phone }, cloudStore: mailbox,
                                 cloudPollInterval: .milliseconds(25), cloudPreferences: phonePreferences,
                                 personalDirectoryFactory: { directory }, pushRouteStore: TestPushRoutes())
        setup.personalDevices = devices
        connections = OutgoingConnections(setup: setup, localDiscovery: nil, resumePreferences: phonePreferences)
        let host = SessionModel(role: .mac, identityProvider: { macIdentity }, cloudStore: mailbox,
                                cloudPollInterval: .milliseconds(25), cloudPreferences: macPreferences)
        mac = DemoMac(session: host, content: content)
        let stun = try LoopbackSTUN()
        self.stun = stun
        setup.stunAddress = stun.url
        host.stunAddress = stun.url

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        appLock = PhoneAppLock(defaults: phonePreferences)
        let home = ContentView(connections: connections, lifecycle: PhoneConnectionLifecycle(connections: connections),
                               appLock: appLock)
            .environment(\.scenePhase, .active)
        let root = UIHostingController(rootView: home)
        window.rootViewController = root
        window.makeKeyAndVisible()
        host.transport.webView.frame = CGRect(x: 0, y: 0, width: 1, height: 1)
        window.insertSubview(host.transport.webView, at: 0)
        self.window = window
        self.root = root

        mac.install()
        host.enableAutomaticCloudListening()
        link = try XCTUnwrap(connections.connect(to: macIdentity.fingerprint))
        let model = link.model
        try await waitUntil("connection", timeout: .seconds(40)) {
            model.phase == .connected && model.terminalChannelReady && host.terminalChannelReady
        }
        try await mac.grantTools()
        try await waitUntil("tools", timeout: .seconds(20)) {
            model.remoteTerminalAllowed && !model.remoteTerminalTabs.isEmpty && model.remoteScreenAvailable &&
                model.files.access != .off && model.files.supportsTerminalImages && model.browser.allowed
        }
    }

    func stop() async {
        await close()
        removeImportedKeyboard()
        await rotate(to: .portrait)
        if let link { await connections.disconnect(link.id) }
        mac?.stop()
        stun?.stop()
        window?.isHidden = true
        window = nil
        if let savedTerminalProfile { TerminalProfileStore.shared.save(savedTerminalProfile) }
        if let savedDisplayName {
            UserDefaults.standard.set(savedDisplayName, forKey: DeviceDisplayName.preferenceKey)
        } else {
            UserDefaults.standard.removeObject(forKey: DeviceDisplayName.preferenceKey)
        }
        for suite in suites { UserDefaults.standard.removePersistentDomain(forName: suite) }
    }

    // MARK: Scenes

    func show(_ scene: String) async throws {
        note("scene \(scene)")
        mac.scene = scene
        let model = link.model
        let drawn = mac.drawnAttachments
        let listed = mac.listedFolders
        switch scene {
        case "home":
            await close()
            await rotate(to: .portrait)
            try await settle(.seconds(2))
        case let name where name == "terminal" || name == "paste" || name.hasPrefix("keys-"):
            await rotate(to: .portrait)
            let keyboard = name.hasPrefix("keys-") ? String(name.dropFirst("keys-".count)) : nil
            let keyboardScene = try keyboard.map(content.keyboardScene) ?? ScreenshotContent.KeyboardScene()
            if let keyboard {
                // "keys-<file>": the terminal with an imported layout as its keyboard, removed after the picture.
                let library = KeyboardLayoutLibrary.shared
                let file = try library.add(try content.keyboard(keyboard))
                let fullKeys = [TerminalKeyboardPreferences.portraitFullKey, TerminalKeyboardPreferences.landscapeFullKey]
                importedKeyboard = (file.id, library.defaultChoice(for: .terminal),
                                    fullKeys.map { ($0, UserDefaults.standard.object(forKey: $0)) })
                library.setDefault(KeyboardLayoutChoice(fileID: file.id), for: .terminal)
                for key in fullKeys { UserDefaults.standard.set(keyboardScene.full ?? false, forKey: key) }
            }
            XCTAssertTrue(TerminalLaunchButton.open(model))
            try await present(PhoneRegisteredTerminal(model: model, browser: model.browser,
                                                      peerName: link.name, onReturn: {}))
            let terminal = try await terminalWebView()
            try await waitUntil("terminal output") { self.mac.drawnAttachments > drawn }
            try await settle(.seconds(1))
            _ = try? await terminal.evaluateJavaScript(
                "document.querySelector('#terminal-closed-keys [data-key=OpenCustom]')?.click(); true")
            try await settle(.seconds(1))
            for key in keyboardScene.taps ?? [] {
                // A click without a pointer is the keyboard's accessibility path for a key's tap.
                let pressed = try? await terminal.callAsyncJavaScript(
                    "const key = document.querySelector(`button[data-definition-key=\"${id}\"]`); key?.click(); return key != null;",
                    arguments: ["id": key], in: nil, contentWorld: .page) as? Bool
                XCTAssertEqual(pressed, true, "No key \(key) on the keyboard")
                try await settle(.seconds(1))
            }
            if scene == "paste" {
                mac.receivedImage = false
                let target = try XCTUnwrap(model.terminalImagePasteTarget)
                model.pasteTerminalImage(.success(try content.image("paste.png")), into: target)
                try await waitUntil("image path", timeout: .seconds(20)) { self.mac.receivedImage }
                try await waitUntil("typed path") { !model.terminalDisplay.uploadingTerminalImage }
            }
            try await settle(.seconds(1.5))
        case "split", "browser":
            // "browser": the site alone on an upright phone, for the official site's feature list.
            await rotate(to: scene == "split" ? .landscapeRight : .portrait)
            XCTAssertTrue(TerminalLaunchButton.open(model))
            try await present(PhoneRegisteredTerminal(model: model, browser: model.browser,
                                                      peerName: link.name, onReturn: {}))
            let terminal = try await terminalWebView()
            try await waitUntil("terminal output") { self.mac.drawnAttachments > drawn }
            try await settle(.seconds(1))
            let address = "http://localhost:\(content.settings.sitePort)/"
            _ = try await terminal.callAsyncJavaScript(
                "window.webkit.messageHandlers.terminalEvents.postMessage({type: 'openURL', url: address})",
                arguments: ["address": address], in: nil, contentWorld: .page)
            var page: WKWebView?
            var tab: RemoteBrowserTab?
            try await waitUntil("site", timeout: .seconds(20)) {
                // The browser's page, not the terminal's: in the split it is a BrowserKeyboardWebView, and on an
                // upright phone a plain web view that covers the terminal.
                let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
                page = windows.flatMap { descendants(WKWebView.self, in: $0) }.first { $0.navigationDelegate is RemoteBrowserTab }
                tab = page?.navigationDelegate as? RemoteBrowserTab
                guard let page, let tab else { return false }
                return tab.pageError != nil || (page.url != nil && !page.isLoading && page.estimatedProgress >= 1)
            }
            if let page, let tab, tab.pageError != nil {
                // On the iOS 27.2 simulator the phone's localhost relay drops WebKit's connections
                // (its listener accepts local connections only, and the simulator's loopback does not
                // count), so nothing reaches the demo Mac. Show the page the Mac would have served.
                note("relay unavailable: \(tab.pageError?.message ?? "")")
                tab.stopLoading()
                page.loadSimulatedRequest(URLRequest(url: try XCTUnwrap(URL(string: address))),
                                          responseHTML: try XCTUnwrap(content.sitePageWithStyles()))
                try await waitUntil("simulated site") {
                    tab.pageError == nil && page.url?.absoluteString == address && !page.isLoading
                }
            }
            if let page {
                // Scroll as a person would when the browser's toolbar covers the button the agent just changed.
                // The page's height leaves out the toolbar once the turn to landscape has settled; read it then.
                for _ in 0..<5 {
                    try await settle(.seconds(0.6))
                    let covered = try? await page.callAsyncJavaScript("""
                        const button = document.querySelector(".cta"); if (!button) return false;
                        const bottom = button.getBoundingClientRect().bottom, limit = innerHeight - 16;
                        if (bottom <= limit + 1) return false;
                        // The demo page can be too short to scroll that far: give it room below.
                        document.body.style.paddingBottom = innerHeight + "px";
                        scrollBy(0, bottom - limit); return true;
                        """, in: nil, contentWorld: .page) as? Bool
                    if covered != true { break }
                }
            }
            try await settle(.seconds(2))
        case "screen":
            await rotate(to: .landscapeRight)
            try await present(RegisteredPeerScreenContent(model: model, onReturn: {}))
            try await waitUntil("screen", timeout: .seconds(20)) { model.registeredScreen?.receivedImage != nil }
            try await settle(.seconds(2))
        case "files":
            await rotate(to: .portrait)
            try await present(RemoteFileBrowser(model: model))
            try await waitUntil("listing") { self.mac.listedFolders > listed }
            try await settle(.seconds(1.5))
        default:
            XCTFail("Unknown scene \(scene)")
            return
        }
        try await capture(scene)
        if importedKeyboard != nil {
            await close()
            removeImportedKeyboard()
        }
    }

    private func removeImportedKeyboard() {
        guard let imported = importedKeyboard else { return }
        let library = KeyboardLayoutLibrary.shared
        library.setDefault(imported.previous, for: .terminal)
        try? library.remove(imported.id)
        for (key, value) in imported.settings {
            if let value { UserDefaults.standard.set(value, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
        }
        importedKeyboard = nil
    }

    private func present<Content: View>(_ view: Content) async throws {
        await close()
        let controller = UIHostingController(rootView: view
            .environmentObject(presenter)
            .environmentObject(appLock))
        // Keep the home and its connections mounted underneath, as the app's full-screen covers do.
        controller.modalPresentationStyle = .overFullScreen
        let root = try XCTUnwrap(root)
        await withCheckedContinuation { done in root.present(controller, animated: false) { done.resume() } }
        tool = controller
    }

    private func close() async {
        guard let tool else { return }
        await withCheckedContinuation { done in tool.dismiss(animated: false) { done.resume() } }
        self.tool = nil
        try? await settle(.milliseconds(300))
    }

    private func terminalWebView() async throws -> WKWebView {
        var found: WKWebView?
        try await waitUntil("terminal view") {
            guard let view = self.tool?.view else { return false }
            found = descendants(WKWebView.self, in: view).first { $0.url?.lastPathComponent == "terminal.html" }
            return found != nil
        }
        return try XCTUnwrap(found)
    }

    private func rotate(to orientation: UIInterfaceOrientationMask) async {
        // iPadOS, and iOS on the iPhone Duo's inner screen, refuse an app's own rotation in their windowing
        // modes: those screens are photographed in the orientation the simulator has, and every scene fits.
        guard !isPad, !fixedOrientation, let scene = window?.windowScene else { return }
        let landscape = orientation != .portrait
        guard scene.effectiveGeometry.interfaceOrientation.isLandscape != landscape else { return }
        var refused = false
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: orientation)) { error in
            // A view controller's refusal names the orientations; the windowing mode's does not.
            let text = error.localizedDescription
            guard !text.contains("portrait"), !text.contains("landscape") else {
                XCTFail("Rotation failed: \(error)")
                return
            }
            note("orientation stays: \(text)")
            refused = true
        }
        for controller in [root, tool].compactMap({ $0 }) { controller.setNeedsUpdateOfSupportedInterfaceOrientations() }
        try? await waitUntil("rotation") { refused || scene.effectiveGeometry.interfaceOrientation.isLandscape == landscape }
        if refused { fixedOrientation = true }
        try? await settle(.seconds(1))
    }


    func captureFailure() async throws {
        try await capture("failure")
    }

    /// Asks capture.py for a picture of the simulator and waits until it has one.
    private func capture(_ name: String) async throws {
        let request = output.appendingPathComponent(name + ".request")
        let done = output.appendingPathComponent(name + ".done")
        try? FileManager.default.removeItem(at: done)
        try Data().write(to: request)
        try await waitUntil("capture of \(name)", timeout: .seconds(90)) {
            FileManager.default.fileExists(atPath: done.path)
        }
        try? FileManager.default.removeItem(at: done)
    }

    private func settle(_ duration: Duration) async throws {
        try await Task.sleep(for: duration)
    }
}

/// The Mac end of the connection, answering the phone with the demo content instead of a real shell,
/// shared folder, web server or display.
@MainActor
private final class DemoMac {
    let session: SessionModel
    private let content: ScreenshotContent
    private var transport: Transport { session.transport }
    var scene = ""
    private(set) var drawnAttachments = 0
    private(set) var listedFolders = 0
    var receivedImage = false

    private let tabs: [TerminalTabInfo]
    private struct Attachment {
        let tab: UUID
        var columns: Int
        var rows: Int
        var typed = Data()
    }
    private var attachments: [UUID: Attachment] = [:]

    private let folderGrant = UUID()
    private let imageGrant = UUID()
    private var imageUpload: (operation: UUID, size: Int64)?

    private let browserGrant = UUID()
    private var browserRequests: [UUID: Data] = [:]
    private var browserCredit: [UUID: Int] = [:]
    private var creditWaiters: [UUID: [CheckedContinuation<Void, Never>]] = [:]

    private let screenGrant = UUID()
    private let controlGrant = UUID()
    private var screenID: UUID?
    private var encoder: GuestVideoEncoder?
    private var frames: Task<Void, Never>?

    init(session: SessionModel, content: ScreenshotContent) {
        self.session = session
        self.content = content
        tabs = content.settings.tabs.enumerated().map { index, tab in
            TerminalTabInfo(id: UUID(), number: index + 1, title: tab.title)
        }
    }

    func install() {
        let events = transport.onEvent
        transport.onEvent = { [weak self] event in
            if case .terminal(let frame) = event {
                self?.receiveTerminal(frame)
            } else {
                events?(event)
            }
        }
        transport.onFileTransferFrame = { [weak self] frame in self?.receiveFile(frame) }
        transport.onBrowserFrame = { [weak self] frame in self?.receiveBrowser(frame) }
        transport.onRegisteredScreenRequested = { [weak self] id, grant, preference in
            self?.openScreen(id, grant: grant, preference: preference)
        }
        transport.onGuestVideoKeyframeRequested = { [weak self] in self?.encoder?.forceKeyFrame() }
    }

    func grantTools() async throws {
        try await sendTerminal(.permission(true, allowsInput: true, supportsSplit: true,
                                           maximumAttachments: TerminalTabInfo.maximumOpenTabs))
        try await sendTerminal(.tabs(tabs, allowsCreation: true))
        try await transport.sendFileFrame(.permission(grant: folderGrant, access: .readWrite,
                                                      name: content.settings.folder.name, terminalImageGrant: imageGrant))
        try await transport.sendBrowserFrame(.permission(grant: browserGrant, secureLoopback: false))
        try await transport.setRegisteredScreenGrant(screenGrant)
    }

    func stop() {
        frames?.cancel()
        encoder?.finish()
        encoder = nil
    }

    // MARK: Terminal

    private func sendTerminal(_ frame: TerminalFrame) async throws {
        _ = try await transport.sendTerminal(frame)
    }

    private func receiveTerminal(_ frame: TerminalFrame) {
        switch frame {
        case .requestPermission:
            Task { try? await sendTerminal(.permission(true, allowsInput: true, supportsSplit: true,
                                                       maximumAttachments: TerminalTabInfo.maximumOpenTabs)) }
        case .requestTabs:
            Task { try? await sendTerminal(.tabs(tabs, allowsCreation: true)) }
        case let .openTab(id, tabID, columns, rows, _, _):
            attachments[id] = Attachment(tab: tabID, columns: columns, rows: rows)
            Task {
                // As the Mac does: this viewer owns the size, and the grid follows its reports.
                try? await sendTerminal(.sizeControl(id: id, canResize: true, shared: false))
                try? await sendTerminal(.grid(id: id, columns: columns, rows: rows))
                try? await sendTerminal(.opened(id: id))
                await draw(id)
            }
        case let .resize(id, columns, rows):
            guard var attachment = attachments[id] else { return }
            guard attachment.columns != columns || attachment.rows != rows else { return }
            attachment.columns = columns
            attachment.rows = rows
            attachments[id] = attachment
            Task {
                try? await sendTerminal(.grid(id: id, columns: columns, rows: rows))
                await draw(id)
            }
        case let .input(id, bytes):
            guard attachments[id] != nil else { return }
            // Behave like the agent's prompt: show what was typed, without running it.
            let shown = Data(bytes.filter { $0 != 0x0d && $0 != 0x0a })
            attachments[id]?.typed.append(shown)
            Task { await output(shown, to: id) }
        case let .close(id):
            attachments[id] = nil
        default:
            break
        }
    }

    /// Repaints the tab as a full-screen program does after a resize.
    private func draw(_ id: UUID) async {
        guard let attachment = attachments[id],
              let index = tabs.firstIndex(where: { $0.id == attachment.tab }) else { return }
        let tab = content.settings.tabs[index]
        let variant = tab.file.replacingOccurrences(of: ".ans", with: "-\(scene).ans")
        guard let text = (try? content.terminal(variant)) ?? (try? content.terminal(tab.file)) else {
            XCTFail("Missing terminal content \(tab.file)")
            return
        }
        var bytes = Data("\u{1b}[H\u{1b}[2J\u{1b}[3J".utf8)
        bytes.append(text)
        bytes.append(attachment.typed)
        await output(bytes, to: id)
        drawnAttachments += 1
    }

    private func output(_ bytes: Data, to id: UUID) async {
        var offset = bytes.startIndex
        while offset < bytes.endIndex {
            let end = min(offset + TerminalFrame.maxChunk, bytes.endIndex)
            _ = try? await transport.sendTerminal(.output(id: id, bytes: bytes.subdata(in: offset..<end)))
            offset = end
        }
    }

    // MARK: Files

    private func receiveFile(_ frame: FileTransferFrame) {
        guard case let .request(grant, operation, id, body) = frame else { return }
        let response: FileTransferResponse
        switch body {
        case let .list(path, _) where grant == folderGrant:
            let entries = (content.settings.folder.entries[path.joined(separator: "/")] ?? []).map { entry in
                FileTransferEntry(name: entry.name, isDirectory: entry.folder ?? false, size: entry.size ?? 0,
                                  modified: entry.modified.flatMap { ISO8601DateFormatter().date(from: $0) })
            }
            listedFolders += 1
            response = .listing(entries, next: nil)
        case let .openTerminalImage(size) where grant == imageGrant:
            imageUpload = (operation, size)
            response = .ok
        case .write where grant == imageGrant && imageUpload?.operation == operation:
            response = .ok
        case .finish where grant == imageGrant && imageUpload?.operation == operation:
            imageUpload = nil
            receivedImage = true
            let name = "JIKA-\(UUID().uuidString).png"
            response = .savedTerminalImage(path: content.settings.imagePath + name)
        case .cancel:
            imageUpload = nil
            response = .ok
        default:
            response = .failure("Not available in the demo")
        }
        Task { try? await transport.sendFileFrame(.response(id: id, body: response)) }
    }

    // MARK: Browser

    private func receiveBrowser(_ frame: BrowserTunnelFrame) {
        switch frame {
        case let .open(id, grant, host, port), let .openSecureLoopback(id, grant, host, port):
            note("browser open \(host):\(port)")
            guard grant == browserGrant, port == content.settings.sitePort else {
                Task { try? await transport.sendBrowserFrame(.reset(id: id)) }
                return
            }
            browserRequests[id] = Data()
            browserCredit[id] = BrowserTunnelStream.window
            Task { try? await transport.sendBrowserFrame(.opened(id: id)) }
        case let .data(id, bytes):
            guard var request = browserRequests[id] else { return }
            Task { try? await transport.sendBrowserFrame(.consumed(id: id)) }
            request.append(bytes)
            browserRequests[id] = request
            if let end = request.range(of: Data("\r\n\r\n".utf8)) {
                browserRequests[id] = nil
                let head = String(decoding: request[..<end.lowerBound], as: UTF8.self)
                note("browser request \(head.split(separator: "\r\n").first ?? "")")
                Task { await respond(id, to: head) }
            }
        case let .consumed(id):
            browserCredit[id, default: 0] += 1
            if let waiter = creditWaiters[id]?.first {
                creditWaiters[id]?.removeFirst()
                waiter.resume()
            }
        case let .finish(id), let .reset(id):
            browserRequests[id] = nil
            browserCredit[id] = nil
            for waiter in creditWaiters.removeValue(forKey: id) ?? [] { waiter.resume() }
        default:
            break
        }
    }

    private func respond(_ id: UUID, to head: String) async {
        let parts = head.split(separator: "\r\n").first?.split(separator: " ") ?? []
        let path = parts.count > 1 ? String(parts[1]) : "/"
        var response: Data
        if let (body, type) = content.sitePage(path) {
            response = Data("HTTP/1.1 200 OK\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n".utf8)
            response.append(body)
        } else {
            response = Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
        }
        var offset = response.startIndex
        while offset < response.endIndex {
            guard browserCredit[id] != nil else { return }
            if browserCredit[id, default: 0] <= 0 {
                await withCheckedContinuation { creditWaiters[id, default: []].append($0) }
                continue
            }
            browserCredit[id, default: 0] -= 1
            let end = min(offset + BrowserTunnelStream.chunkSize, response.endIndex)
            try? await transport.sendBrowserFrame(.data(id: id, bytes: response.subdata(in: offset..<end)))
            offset = end
        }
        try? await transport.sendBrowserFrame(.finish(id: id))
    }

    // MARK: Screen

    private func openScreen(_ id: UUID, grant: UUID, preference: ScreenVideoPreference) {
        guard grant == screenGrant else {
            Task { await transport.closeRegisteredScreen(id) }
            return
        }
        frames?.cancel()
        encoder?.finish()
        Task {
            do {
                try await transport.openRegisteredScreen(id, hosting: true, grant: grant, preference: preference)
                transport.registeredScreenID = id
                screenID = id
                try await transport.setGuestControlGrant(controlGrant, screenID: id)
                try startFrames(screen: id)
            } catch {
                XCTFail("Demo screen failed: \(error)")
            }
        }
    }

    private func startFrames(screen id: UUID) throws {
        let image = try XCTUnwrap(UIImage(data: try content.image("desktop.png"))?.cgImage)
        let buffer = try pixelBuffer(from: image)
        let transport = transport
        let encoder = GuestVideoEncoder(onPacket: { packet in
            Task { @MainActor in _ = try? await transport.sendGuestVideoPacket(packet, screenID: id) }
        })
        self.encoder = encoder
        frames = Task { [buffer] in
            var index: Int64 = 0
            while !Task.isCancelled {
                encoder.encode(buffer, at: CMTime(value: index, timescale: 30))
                index += 1
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    private func pixelBuffer(from image: CGImage) throws -> CVPixelBuffer {
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        var created: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault, image.width, image.height, kCVPixelFormatType_32BGRA,
                                           attributes, &created), kCVReturnSuccess)
        let buffer = try XCTUnwrap(created)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let context = try XCTUnwrap(CGContext(
            data: CVPixelBufferGetBaseAddress(buffer), width: image.width, height: image.height, bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return buffer
    }
}

private func note(_ text: String) {
    NSLog("[shots] %@", text)
}

@MainActor
private func waitUntil(_ what: String, timeout: Duration = .seconds(10),
                       _ condition: () -> Bool) async throws {
    note("wait for \(what)")
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        guard ContinuousClock.now < deadline else { throw ScreenshotTimeout(what: what) }
        try await Task.sleep(for: .milliseconds(50))
    }
}

private struct ScreenshotTimeout: LocalizedError, CustomStringConvertible {
    let what: String
    var errorDescription: String? { description }
    var description: String { "Timed out waiting for \(what)" }
}

@MainActor
private func descendants<View: UIView>(_ type: View.Type, in view: UIView) -> [View] {
    var found: [View] = []
    if let match = view as? View { found.append(match) }
    for child in view.subviews { found += descendants(type, in: child) }
    return found
}
#endif
