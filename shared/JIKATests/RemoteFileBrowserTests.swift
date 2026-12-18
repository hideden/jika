import CryptoKit
import SwiftUI
import WebKit
import XCTest
#if os(macOS)
import AppKit
#else
import UIKit
#endif
@testable import JIKA

/// Renders the file browser against a fake shared folder that the transport page serves.
@MainActor
final class RemoteFileBrowserTests: XCTestCase {
    private var suites: [String] = []

    override func tearDown() async throws {
        for suite in suites { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        suites = []
        try await super.tearDown()
    }

    // MARK: - Fake folder

    /// Paths are joined with "/" and map to the entries the host would list. Dates are fixed so images stay stable.
    static let sampleTree: [String: [[String: Any]]] = {
        let base = Date(timeIntervalSinceReferenceDate: 786_000_000)
        func file(_ name: String, _ size: Int64, _ days: Double) -> [String: Any] {
            ["name": name, "isDirectory": false, "size": size,
             "modified": base.addingTimeInterval(-days * 86_400).timeIntervalSinceReferenceDate]
        }
        func folder(_ name: String, _ days: Double) -> [String: Any] {
            ["name": name, "isDirectory": true, "size": 0,
             "modified": base.addingTimeInterval(-days * 86_400).timeIntervalSinceReferenceDate]
        }
        return [
            "": [
                folder("assets", 1), folder("docs", 3), folder("drafts", 12), folder("src", 0.2),
                file("README.md", 4_812, 0.4), file("release-notes.pdf", 182_330, 2),
                file("screenshot-2026-12-08.png", 2_431_112, 0.1), file("Custom.jikakey.json", 3_120, 6),
                file("build-1.0.0.zip", 48_219_004, 0.05)
            ],
            "assets": [folder("icons", 4), file("logo.pdf", 92_100, 9), file("splash.png", 1_204_400, 9)],
            "assets/icons": [file("app-icon-1024.png", 402_118, 4)],
            "docs": [file("design-notes.md", 12_004, 3), file("keyboard.html", 88_112, 5)],
            "src": [folder("Models", 0.3), file("main.swift", 6_120, 0.2), file("App.swift", 2_048, 1)],
            "src/Models": [file("Session.swift", 18_220, 0.3)],
            "drafts": []
        ]
    }()

    private func connectedViewer(tree: [String: [[String: Any]]] = sampleTree,
                                 access: FileTransferAccess = .readWrite) async throws -> (SessionModel, UUID) {
        let suite = "JIKA.files.browser." + UUID().uuidString
        suites.append(suite)
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        func identity() throws -> PairingIdentity {
            let keys = Curve25519.Signing.PrivateKey().rawRepresentation +
                Curve25519.KeyAgreement.PrivateKey().rawRepresentation
            return try PairingIdentity(keyMaterial: keys, defaults: preferences, now: Date.init)
        }
        let local = try identity()
        let peerSuite = suite + ".peer"
        suites.append(peerSuite)
        let peerPreferences = try XCTUnwrap(UserDefaults(suiteName: peerSuite))
        let peerKeys = Curve25519.Signing.PrivateKey().rawRepresentation +
            Curve25519.KeyAgreement.PrivateKey().rawRepresentation
        let peer = try PairingIdentity(keyMaterial: peerKeys, defaults: peerPreferences, now: Date.init)
        try local.pair(with: peer.pairingCode)
        try peer.pair(with: local.pairingCode)
        let model = SessionModel(role: .phone, identityProvider: { local }, cloudPreferences: preferences)
        let transport = model.transport.webView
        try await waitUntil {
            (try? await transport.evaluateJavaScript("typeof window.jika === 'object'")) as? Bool == true
        }
        let treeJSON = String(decoding: try JSONSerialization.data(withJSONObject: tree), as: UTF8.self)
        _ = try await transport.callAsyncJavaScript("""
            window.jika.createOffer = () => 'test offer';
            window.jika.acceptAnswer = () => '';
            window.fileTree = JSON.parse(tree);
            window.fileRequests = [];
            window.jika.sendFileFrame = (token, {text}) => {
                const request = JSON.parse(text).request;
                if (!request) return;
                const operation = Object.keys(request.body)[0];
                window.fileRequests.push(operation === 'list' ? 'list:' + request.body.list.path.join('/') : operation);
                let body;
                if (operation === 'list') {
                    const entries = window.fileTree[request.body.list.path.join('/')];
                    body = entries ? {listing: {_0: entries}} : {failure: {_0: 'No such folder'}};
                } else if (operation === 'openRead') {
                    const path = request.body.openRead.path;
                    const parent = window.fileTree[path.slice(0, -1).join('/')] || [];
                    const file = parent.find(entry => entry.name === path[path.length - 1]);
                    window.readsServed = 0;
                    body = file ? {opened: {size: file.size}} : {failure: {_0: 'No such file'}};
                } else if (operation === 'read') {
                    // Serve the first 40 chunks slowly, then stall so the transfer stays on screen.
                    if (window.readsServed >= 40) return;
                    window.readsServed += 1;
                    window.chunk ??= btoa(Array.from({length: 32768}, () => 'A').join(''));
                    const value = JSON.stringify({response: {id: request.id, body: {chunk: {_0: window.chunk}}}});
                    setTimeout(() => window.webkit.messageHandlers.peerEvents.postMessage({token, event: 'fileFrame', value}),
                               window.readsServed * 20);
                    return;
                } else if (operation === 'cancel') {
                    return;
                } else {
                    body = {failure: {_0: 'Not available in this test'}};
                }
                window.webkit.messageHandlers.peerEvents.postMessage({token, event: 'fileFrame',
                    value: JSON.stringify({response: {id: request.id, body}})});
            };
            window.jika.sendFileBatch = (token, {texts}) => texts.forEach(text => window.jika.sendFileFrame(token, {text}));
            """, arguments: ["tree": treeJSON], in: nil, contentWorld: .page)
        await model.createOffer()
        let offer = try peer.readOffer(model.outbound)
        model.inbound = try peer.makeAnswer(sdp: "test answer", for: offer.id)
        await model.acceptAnswer()
        let deliver = try XCTUnwrap(model.transport.onEvent)
        deliver(.connected(route: "test"))
        let grant = UUID()
        let frame = try XCTUnwrap(model.transport.onFileTransferFrame)
        frame(.permission(grant: grant, access: access, name: "Builds"))
        try await waitUntil { model.files.hasFolder(grant) }
        return (model, grant)
    }

    private func waitUntil(timeout: Duration = .seconds(8), file: StaticString = #filePath, line: UInt = #line,
                           _ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !(await condition()) {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out", file: file, line: line)
                throw CocoaError(.userCancelled)
            }
            try await Task.sleep(for: .milliseconds(25))
        }
    }

    // MARK: - Rendering

    private func listRequests(_ model: SessionModel) async -> [String] {
        let value = try? await model.transport.webView.evaluateJavaScript("window.fileRequests.filter(r => r.startsWith('list:'))")
        return (value as? [String])?.map { String($0.dropFirst(5)) } ?? []
    }

    #if os(macOS)
    private func attach(_ window: NSWindow, named name: String) throws {
        let content = try XCTUnwrap(window.contentView)
        content.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds))
        content.cacheDisplay(in: content.bounds, to: bitmap)
        let attachment = XCTAttachment(data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])),
                                      uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func table(in view: NSView) -> NSTableView? {
        if let table = view as? NSTableView { return table }
        return view.subviews.lazy.compactMap { self.table(in: $0) }.first
    }

    /// Clicks a point measured from the top-left corner of the window's content.
    private func click(_ point: CGPoint, in window: NSWindow) throws {
        let content = try XCTUnwrap(window.contentView)
        let y = content.isFlipped ? point.y : content.bounds.height - point.y
        let location = content.convert(NSPoint(x: point.x, y: y), to: nil)
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                                             timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: window.windowNumber, context: nil,
                                             eventNumber: 1, clickCount: 1, pressure: 1))
        }
        NSApp.postEvent(try event(.leftMouseUp), atStart: true)
        window.sendEvent(try event(.leftMouseDown))
    }

    /// Clicks inside the name cell of a row, `offset` points from its leading edge.
    private func click(row: Int, offset: CGFloat, count: Int = 1, in table: NSTableView, window: NSWindow) throws {
        let cell = table.frameOfCell(atColumn: 0, row: row)
        let point = table.convert(NSPoint(x: cell.minX + offset, y: cell.midY), to: nil)
        for click in 1...count {
            func event(_ type: NSEvent.EventType) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                                 timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: window.windowNumber, context: nil,
                                                 eventNumber: click, clickCount: click, pressure: 1))
            }
            NSApp.postEvent(try event(.leftMouseUp), atStart: true)
            window.sendEvent(try event(.leftMouseDown))
        }
    }

    private func browserWindow(_ model: SessionModel, opening: SharedFolderLocation? = nil,
                               appearance: NSAppearance.Name = .darkAqua) -> NSWindow {
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 780, height: 480),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: appearance)
        window.contentView = NSHostingView(rootView: RemoteFileBrowser(model: model, opening: opening, inWorkspace: true))
        window.makeKeyAndOrderFront(nil)
        return window
    }

    private func withLayout(_ layout: MacFileBrowserLayout, _ body: () async throws -> Void) async rethrows {
        let key = "files.browser.layout"
        let previous = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.set(layout.rawValue, forKey: key)
        defer { UserDefaults.standard.set(previous, forKey: key) }
        try await body()
    }

    func testMacListOpensFoldersAndOutlineExpandsThemInPlace() async throws {
        try await withLayout(.list) {
            let (model, _) = try await connectedViewer()
            let window = browserWindow(model)
            defer { window.orderOut(nil) }
            var table: NSTableView?
            try await waitUntil {
                table = self.table(in: window.contentView!)
                return table?.numberOfRows == 9
            }
            let rows = try XCTUnwrap(table)
            try await Task.sleep(for: .milliseconds(300))
            try attach(window, named: "mac-files-list")

            // Double-clicking a folder in the list opens it, with the path above.
            try click(row: 3, offset: 60, count: 2, in: rows, window: window)
            try await waitUntil { rows.numberOfRows == 3 }
            let opened = await listRequests(model)
            XCTAssertEqual(opened, ["", "src"])
            try await Task.sleep(for: .milliseconds(300))
            try attach(window, named: "mac-files-list-src")
            // The back button sits at the leading edge of the 36-point header.
            try click(CGPoint(x: 22, y: 18), in: window)
            try await waitUntil { rows.numberOfRows == 9 }

            // The outline keeps the folder and expands folders under it, loading each one once.
            UserDefaults.standard.set(MacFileBrowserLayout.outline.rawValue, forKey: "files.browser.layout")
            try await Task.sleep(for: .milliseconds(200))
            try click(row: 0, offset: 7, in: rows, window: window)
            try await waitUntil { rows.numberOfRows == 12 }
            // NSTableView publishes its new row count before the disclosure
            // buttons in the inserted rows have finished moving into place.
            try await Task.sleep(for: .milliseconds(300))
            try click(row: 1, offset: 16 + 7, in: rows, window: window)
            try await waitUntil { rows.numberOfRows == 13 }
            try await Task.sleep(for: .milliseconds(300))
            try click(row: 7, offset: 7, in: rows, window: window)
            try await waitUntil { rows.numberOfRows == 16 }
            let expanded = await listRequests(model)
            XCTAssertEqual(expanded, ["", "src", "", "assets", "assets/icons", "src"])
            try await Task.sleep(for: .milliseconds(300))
            try attach(window, named: "mac-files-outline-dark")
            window.appearance = NSAppearance(named: .aqua)
            try await Task.sleep(for: .milliseconds(300))
            try attach(window, named: "mac-files-outline-light")

            // Collapsing hides the children without reading the folder again.
            try click(row: 0, offset: 7, in: rows, window: window)
            try await waitUntil { rows.numberOfRows == 12 }
            try click(row: 0, offset: 7, in: rows, window: window)
            try await waitUntil { rows.numberOfRows == 16 }
            let reopened = await listRequests(model)
            XCTAssertEqual(reopened, expanded)
        }
    }

    func testMacLinkOpensTheFolderAndSelectsTheFile() async throws {
        try await withLayout(.list) {
            let (model, grant) = try await connectedViewer()
            let window = browserWindow(model, opening: SharedFolderLocation(grant: grant, path: ["src", "Models", "Session.swift"]),
                                       appearance: .aqua)
            defer { window.orderOut(nil) }
            var table: NSTableView?
            try await waitUntil {
                table = self.table(in: window.contentView!)
                return table?.numberOfRows == 1 && table?.selectedRow == 0
            }
            try await Task.sleep(for: .milliseconds(300))
            try attach(window, named: "mac-files-link")
        }
    }
    func testMacTransferShowsProgressInTheStatusBarAndCancels() async throws {
        try await withLayout(.list) {
            let (model, _) = try await connectedViewer()
            let window = browserWindow(model)
            defer { window.orderOut(nil) }
            var table: NSTableView?
            try await waitUntil {
                table = self.table(in: window.contentView!)
                return table?.numberOfRows == 9
            }
            let rows = try XCTUnwrap(table)
            // build-1.0.0.zip cannot be previewed, so a double-click downloads it.
            try click(row: 4, offset: 60, count: 2, in: rows, window: window)
            try await waitUntil { (model.files.progress?.transferredBytes ?? 0) > 0 }
            try await Task.sleep(for: .milliseconds(900))
            try attach(window, named: "mac-files-transfer")
            // Cancel sits at the trailing edge of the status bar.
            let height = try XCTUnwrap(window.contentView).bounds.height
            try click(CGPoint(x: 780 - 44, y: height - 17), in: window)
            try await waitUntil { model.files.progress == nil }
        }
    }

    #else
    private func attach(_ view: UIView, named name: String) {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        let image = UIGraphicsImageRenderer(bounds: view.bounds, format: format).image { _ in
            view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func collectionView(in view: UIView) -> UICollectionView? {
        if let list = view as? UICollectionView, list.numberOfSections > 0 { return list }
        return view.subviews.lazy.compactMap { self.collectionView(in: $0) }.first
    }

    /// The list on the page in front, not one left behind on an earlier page.
    private func frontList(in host: UIViewController) -> UICollectionView? {
        let page = findNavigationController(host)?.topViewController?.view ?? host.view
        return page.flatMap { collectionView(in: $0) }
    }

    private func select(_ item: Int, in host: UIViewController) throws {
        let list = try XCTUnwrap(frontList(in: host))
        list.delegate?.collectionView?(list, didSelectItemAt: IndexPath(item: item, section: 0))
    }

    private func navigationBar(in view: UIView) -> UINavigationBar? {
        if let bar = view as? UINavigationBar { return bar }
        return view.subviews.lazy.compactMap { self.navigationBar(in: $0) }.first
    }

    private func show(_ browser: RemoteFileBrowser) throws -> (UIWindow, UIHostingController<RemoteFileBrowser>) {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: browser)
        window.rootViewController = host
        window.makeKeyAndVisible()
        return (window, host)
    }

    private func visibleRows(in host: UIViewController) -> Int {
        guard let list = frontList(in: host) else { return -1 }
        return (0..<list.numberOfSections).reduce(0) { $0 + list.numberOfItems(inSection: $1) }
    }

    private func title(in host: UIViewController) -> String? {
        findNavigationController(host)?.topViewController?.navigationItem.title ?? navigationBar(in: host.view)?.topItem?.title
    }

    func testPhoneBrowserPushesEachFolderAsItsOwnPage() async throws {
        UserDefaults.standard.set(FileBrowserSort.name.rawValue, forKey: "files.browser.sort")
        let (model, _) = try await connectedViewer()
        let previous = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first?.keyWindow
        let (window, host) = try show(RemoteFileBrowser(model: model))
        defer { window.isHidden = true; previous?.makeKey() }
        try await waitUntil { self.visibleRows(in: host) == 9 }
        XCTAssertEqual(title(in: host), "Builds")
        try await Task.sleep(for: .milliseconds(400))
        attach(host.view, named: "phone-files-root")

        // Selecting a folder pushes a page for it. Back returns to the parent.
        try select(3, in: host)
        try await waitUntil { self.title(in: host) == "src" && self.visibleRows(in: host) == 3 }
        let opened = await listRequests(model)
        XCTAssertEqual(opened, ["", "src"])
        try await Task.sleep(for: .milliseconds(500))
        attach(host.view, named: "phone-files-src")

        try select(0, in: host)
        try await waitUntil { self.title(in: host) == "Models" && self.visibleRows(in: host) == 1 }
        let navigation = try XCTUnwrap(findNavigationController(host))
        navigation.popViewController(animated: false)
        try await waitUntil { self.title(in: host) == "src" && self.visibleRows(in: host) == 3 }
        navigation.popViewController(animated: false)
        try await waitUntil { self.title(in: host) == "Builds" && self.visibleRows(in: host) == 9 }
        try await Task.sleep(for: .milliseconds(300))

        // An empty folder says so and offers an upload.
        try select(2, in: host)
        do {
            try await waitUntil {
                guard self.title(in: host) == "drafts" else { return false }
                return await self.listRequests(model).last == "drafts"
            }
        } catch {
            attach(host.view, named: "phone-files-empty-timeout")
            XCTFail("Title \(title(in: host) ?? "nil"), requests \(await listRequests(model))")
            throw error
        }
        try await Task.sleep(for: .milliseconds(500))
        attach(host.view, named: "phone-files-empty")
    }

    private func findNavigationController(_ controller: UIViewController) -> UINavigationController? {
        if let navigation = controller as? UINavigationController { return navigation }
        return controller.children.lazy.compactMap { self.findNavigationController($0) }.first
    }

    /// SwiftUI builds no accessibility tree in unit tests, so a row's own download button can't be pressed here.
    /// The Mac test covers starting and cancelling a transfer; this one shows the bar on a page.
    func testPhoneTransferBarSitsAboveTheList() async throws {
        let data = try JSONSerialization.data(withJSONObject: try XCTUnwrap(Self.sampleTree[""]))
        let entries = FileBrowserSort.name.sorted(try JSONDecoder().decode([FileTransferEntry].self, from: data))
        let page = NavigationStack {
            List(entries) { PhoneFileRow(entry: $0, locale: Locale(identifier: "ja_JP")) }
                .listStyle(.plain)
                .navigationTitle(Text(verbatim: "Builds"))
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    PhoneTransferBar(activity: L(.filesDownloading("build-1.0.0.zip")), fraction: 0.026,
                                     details: "1.2 MB / 48.2 MB (2%)", cancel: {})
                }
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: page)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; previous?.makeKey() }
        try await Task.sleep(for: .milliseconds(600))
        attach(host.view, named: "phone-files-transfer")
    }

    func testPhoneFolderThatFailsToLoadWaitsForTryAgain() async throws {
        UserDefaults.standard.set(FileBrowserSort.name.rawValue, forKey: "files.browser.sort")
        var tree = Self.sampleTree
        tree["docs"] = nil
        let (model, _) = try await connectedViewer(tree: tree)
        let previous = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first?.keyWindow
        let (window, host) = try show(RemoteFileBrowser(model: model))
        defer { window.isHidden = true; previous?.makeKey() }
        try await waitUntil { self.visibleRows(in: host) == 9 }
        try select(1, in: host)
        try await waitUntil {
            guard self.title(in: host) == "docs" else { return false }
            return await self.listRequests(model).last == "docs"
        }
        try await Task.sleep(for: .seconds(1))
        let requests = await listRequests(model)
        XCTAssertEqual(requests.filter { $0 == "docs" }.count, 1, "A failed folder is not read again on its own")
        attach(host.view, named: "phone-files-failed")
    }

    func testPhoneLinkOpensNestedPagesWithTheFileHighlighted() async throws {
        let (model, grant) = try await connectedViewer(access: .readOnly)
        let previous = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first?.keyWindow
        let link = SharedFolderLocation(grant: grant, path: ["src", "Models", "Session.swift"])
        let (window, host) = try show(RemoteFileBrowser(model: model, opening: link))
        defer { window.isHidden = true; previous?.makeKey() }
        try await waitUntil { self.title(in: host) == "Models" && self.visibleRows(in: host) == 1 }
        let navigation = try XCTUnwrap(findNavigationController(host))
        XCTAssertEqual(navigation.viewControllers.count, 3, "Builds, src and Models")
        try await Task.sleep(for: .milliseconds(500))
        attach(host.view, named: "phone-files-link-read-only")
        navigation.popViewController(animated: false)
        try await waitUntil { self.title(in: host) == "src" && self.visibleRows(in: host) == 3 }
        // The link reads the file's folder first. Each parent page is read by the time it is shown.
        let requests = await listRequests(model)
        XCTAssertEqual(requests.first, "src/Models")
        XCTAssertTrue(requests.contains("src"))
    }
    #endif
}
