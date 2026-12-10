import Darwin
import SwiftUI
import XCTest
@testable import JIKA

@MainActor
final class MCPTests: XCTestCase {
    private func defaults() throws -> UserDefaults {
        let name = UUID().uuidString
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: name) }
        return try XCTUnwrap(UserDefaults(suiteName: name))
    }

    func testRegistrationCommandsQuoteTheBundledHelperForEachClient() {
        let installed = URL(fileURLWithPath: "/Applications/JIKA dev.app")
        XCTAssertEqual(MCPRegistrationClient.codex.command(for: installed),
                       "codex mcp add jika -- '/Applications/JIKA dev.app/Contents/Helpers/jika' mcp")
        XCTAssertEqual(MCPRegistrationClient.claude.command(for: installed),
                       "claude mcp add --transport stdio jika -- '/Applications/JIKA dev.app/Contents/Helpers/jika' mcp")
        let renamed = URL(fileURLWithPath: "/Applications/Dev's JIKA.app")
        for client in MCPRegistrationClient.allCases {
            XCTAssertTrue(client.command(for: renamed).hasSuffix(#" -- '/Applications/Dev'\''s JIKA.app/Contents/Helpers/jika' mcp"#))
        }
    }

    func testManualPermissionsPersistIndependentlyForEachMac() throws {
        let store = try defaults()
        let settings = MCPSettings(defaults: store)
        let a = UUID(), b = UUID()
        XCTAssertFalse(settings.config.enabled)
        settings.set(.keyboard, enabled: true, for: a)
        settings.set(.terminalInput, enabled: true, for: a)
        let expected: Set<MCPAccess> = [.screenView, .keyboard, .terminalView, .terminalInput]
        XCTAssertEqual(settings.permissions(a), expected)
        settings.set(.upload, enabled: true, for: b)
        settings.set(.terminalView, enabled: false, for: a)
        let restored = MCPSettings(defaults: store)
        XCTAssertEqual(restored.permissions(a), [.screenView, .keyboard])
        XCTAssertEqual(restored.permissions(b), [.upload])
        XCTAssertTrue(restored.permissions(UUID()).isEmpty)
        XCTAssertFalse(restored.config.enabled)
    }

    func testExportFolderSectionExplainsWhatTheFolderIsFor() async throws {
        let settings = MCPSettings(defaults: try defaults())
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("MCP Exports \(UUID().uuidString.prefix(4))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 1_400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        for (language, chosen) in [("ja", false), ("ja", true), ("en", false), ("en", true)] {
            settings.update { $0.exportFolder = chosen ? try? MacSharedFolderGrant(url: folder, access: .readOnly) : nil }
            XCTAssertEqual(settings.config.exportFolder != nil, chosen)
            let form = Form { MCPSettingsView(settings: settings) }
                .formStyle(.grouped)
                .environment(\.locale, Locale(identifier: language))
            window.contentViewController = NSHostingController(rootView: form)
            window.setContentSize(NSSize(width: 560, height: 1_400))
            window.orderFront(nil)
            let content = try XCTUnwrap(window.contentView)
            content.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(200))
            content.displayIfNeeded()
            let bitmap = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds))
            content.cacheDisplay(in: content.bounds, to: bitmap)
            let screenshot = XCTAttachment(data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])),
                                           uniformTypeIdentifier: "public.png")
            screenshot.name = "mcp-export-folder-\(language)-\(chosen ? "chosen" : "unset")"
            screenshot.lifetime = .keepAlways
            add(screenshot)
            window.contentViewController = nil
        }
    }

    func testApprovedProcessCountTracksDistinctLivePeersAcrossSessions() throws {
        let settings = MCPSettings(defaults: try defaults())
        let a = UUID(), b = UUID(), c = UUID()
        XCTAssertEqual(settings.approvedProcessCount, 0)
        settings.addSession(a, clientName: "Codex", processID: 101)
        settings.addSession(b, clientName: "Codex", processID: 101)
        settings.addSession(c, clientName: "Codex", processID: 102)
        XCTAssertEqual(settings.approvedProcessCount, 2)
        settings.removeSession(a)
        XCTAssertEqual(settings.approvedProcessCount, 2)
        settings.removeSession(b)
        XCTAssertEqual(settings.approvedProcessCount, 1)
        settings.removeSession(c)
        XCTAssertEqual(settings.approvedProcessCount, 0)
    }

    func testCommonMCPGrantsAreIndependentAndPersistWithoutPromotingLegacyConnect() throws {
        let store = try defaults()
        let id = UUID().uuidString
        let legacy: [String:Any] = ["enabled":true, "allowViewerBrowser":false, "allowViewerFile":false,
                                    "devices":[id:["connect","upload"]], "enabledDevices":[id], "presets":["old":["connect"]]]
        store.set(try JSONSerialization.data(withJSONObject: legacy), forKey: "mcp.configuration")
        let settings = MCPSettings(defaults: store)
        XCTAssertTrue(settings.config.common.isEmpty)
        XCTAssertEqual(settings.config.devices[id], [.upload])
        let service = MacMCPService(connections: OutgoingConnections(localDiscovery: nil), settings: settings)
        for access in MCPCommonAccess.allCases {
            settings.update { $0.common = [access] }
            let names = Set(service.tools.compactMap { $0["name"] as? String })
            XCTAssertEqual(names, Set(MCPTool.allCases.filter { $0.common == access }.map(\.rawValue)))
            XCTAssertEqual(MCPSettings(defaults: store).config.common, [access])
        }
        settings.update { $0.enabled = false }
        XCTAssertTrue(service.tools.isEmpty)
        XCTAssertFalse(MCPTool.localInput.accepts(["peer_id":"remote","tab_id":"local","text":"x"]))
        XCTAssertFalse(MCPTool.powerSet.accepts(["mode":"never"]))
        XCTAssertFalse(MCPTool.powerSet.accepts(["enabled":1]))
        XCTAssertFalse(MCPTool.guestInput.accepts(["kind":"unknown","value":"x"]))
    }

    func testConcurrentCallsShareOneApprovalUntilTheSessionIsRevoked() async throws {
        let session = MCPAuthorization()
        var prompts = 0
        var grants = 0
        func request() async throws {
            try await session.authorize(confirm: {
                prompts += 1
                try await Task.sleep(for: .milliseconds(50))
                return true
            }, onApproval: { grants += 1 })
        }

        let first = Task { try await request() }
        let second = Task { try await request() }
        try await first.value
        try await second.value
        try await request()
        XCTAssertEqual(prompts, 1)
        XCTAssertEqual(grants, 1)

        session.revoke()
        do {
            try await request()
            XCTFail("Revoked session regained access")
        } catch { XCTAssertEqual(error.localizedDescription, L("mcp.session.revoked")) }
        XCTAssertEqual(prompts, 1)
    }

    func testSessionApprovalNamesTheClientInItsOwnRow() async throws {
        let settings = MCPSettings(defaults: try defaults())
        settings.update { $0.enabled = true; $0.common.insert(.peers) }
        var requests: [CommandApprovalRequest] = []
        let service = MacMCPService(connections: OutgoingConnections(localDiscovery: nil), settings: settings) { request in
            requests.append(request)
            return true
        }
        _ = try await service.call(.peers, [:], session: MCPAuthorization(), clientName: "Codex")
        XCTAssertEqual(requests.count, 1)
        let request = try XCTUnwrap(requests.first)
        XCTAssertEqual(request.title, L("mcp.session.approve"))
        XCTAssertEqual(request.rows.map(\.label), [L("command.field.requester")])
        XCTAssertEqual(request.rows.map(\.value), [String(format: L("command.requester.mcp"), "Codex")])
        XCTAssertEqual(request.note, L("mcp.session.approve.details"))
        XCTAssertEqual(request.details, L("command.field.requester") + ": " + String(format: L("command.requester.mcp"), "Codex")
                       + "\n" + L("mcp.session.approve.details"))
    }

    func testApprovalPanelKeepsEveryRowInViewForALongPath() {
        func height(file: String) -> CGFloat {
            let request = CommandApprovalRequest(title: L("command.sendonce"), rows: [
                .init(label: L("command.field.destination"), value: "Office Mac · 0a1b2c3d / inbox / build.zip"),
                .init(label: L("command.field.file"), value: file),
                .init(label: L("command.field.size"), value: "12 MB"),
                .init(label: L("command.field.requester"), value: String(format: L("command.requester.cli"), "jika send"))
            ])
            let view = CommandApprovalView(request: request, deadline: Date(timeIntervalSinceNow: 90)) { _ in }
            let size = NSHostingController(rootView: view).sizeThatFits(in: CGSize(width: 2000, height: 4000))
            XCTAssertEqual(size.width, 490, accuracy: 0.5)
            return size.height
        }
        let short = height(file: "/Users/me/build.zip")
        let long = height(file: "/" + String(repeating: "深い階層のフォルダ/", count: 100) + "build.zip")
        // A long path wraps inside its own row. Without a limit it would need more than thirty lines.
        XCTAssertGreaterThan(long, short)
        XCTAssertLessThan(long - short, 60)
    }

    func testLegacyGrantsMigrateAndTurningOffADestinationPreservesItsSettings() throws {
        let store = try defaults()
        let mac = UUID(), viewer = UUID(), discoverOnly = UUID()
        let legacy: [String: Any] = ["enabled": true, "devices": [
            mac.uuidString: ["upload", "presentFile"], viewer.uuidString: ["presentBrowser"], discoverOnly.uuidString: ["status"]
        ], "presets": ["Build": ["upload", "presentFile"]]]
        store.set(try JSONSerialization.data(withJSONObject: legacy), forKey: "mcp.configuration")
        let settings = MCPSettings(defaults: store)
        XCTAssertTrue(settings.config.enabled)
        XCTAssertEqual(settings.config.enabledDevices, [mac.uuidString, discoverOnly.uuidString])
        XCTAssertTrue(settings.config.permits(.upload, on: mac))
        settings.setEnabled(false, for: mac)
        let restored = MCPSettings(defaults: store)
        let saved = try XCTUnwrap(store.data(forKey: "mcp.configuration"))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: saved) as? [String: Any])
        XCTAssertNil(object["presets"])
        XCTAssertTrue(restored.permissions(viewer).isEmpty)
        XCTAssertEqual(restored.permissions(mac), [.upload])
        XCTAssertFalse(restored.config.permits(.upload, on: mac))
        XCTAssertFalse(restored.config.permits(.upload, on: viewer))
        restored.setEnabled(true, for: mac)
        XCTAssertTrue(restored.config.permits(.upload, on: mac))
    }

    func testViewerPermissionsPersistIndependentlyAndPreservePreviouslyEnabledMCP() throws {
        let store = try defaults()
        let settings = MCPSettings(defaults: store)
        XCTAssertFalse(settings.config.permitsViewer(.presentURL))
        XCTAssertFalse(settings.config.permitsViewer(.presentFile))
        settings.update {
            $0.enabled = true
            $0.allowViewerFile = true
        }
        let restored = MCPSettings(defaults: store)
        XCTAssertFalse(restored.config.permitsViewer(.presentURL))
        XCTAssertTrue(restored.config.permitsViewer(.presentFile))
        let old: [String: Any] = ["enabled": true, "devices": [:], "presets": [:], "enabledDevices": []]
        store.set(try JSONSerialization.data(withJSONObject: old), forKey: "mcp.configuration")
        let upgraded = MCPSettings(defaults: store)
        XCTAssertTrue(upgraded.config.permitsViewer(.presentURL))
        XCTAssertTrue(upgraded.config.permitsViewer(.presentFile))
    }

    func testRevocationCancelsAnApprovalInProgress() async {
        let session = MCPAuthorization()
        do {
            try await session.authorize(confirm: {
                session.revoke()
                return true
            }, onApproval: { XCTFail("Revoked pending approval registered a session") })
            XCTFail("Pending approval survived revocation")
        } catch { XCTAssertTrue(error is CancellationError) }
    }

    func testExportOnlyOpensRegularFilesInsideSelectedDirectory() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let content = Data("development build".utf8)
        try content.write(to: root.appendingPathComponent("build.zip"))
        let grant = try MacSharedFolderGrant(url: root, access: .readOnly)
        let file = try grant.openExportFile(["build.zip"])
        defer { try? file.close() }
        XCTAssertEqual(try file.readToEnd(), content)
        try fm.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: root)
        XCTAssertThrowsError(try grant.openExportFile(["link", "build.zip"]))
        XCTAssertThrowsError(try grant.openExportFile(["..", "build.zip"]))
    }

    func testBundledExecutableSpeaksMCPOverStdio() async throws {
        let settings = MCPSettings(defaults: try defaults())
        settings.update { $0.enabled = true; $0.common.insert(.peers) }
        var approvals = 0
        let service = MacMCPService(connections: OutgoingConnections(localDiscovery: nil), settings: settings) { _ in
            approvals += 1
            return approvals <= 2
        }
        let folder = URL(fileURLWithPath: "/tmp/mcp-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let endpoint = folder.appendingPathComponent(try XCTUnwrap(Bundle.main.bundleIdentifier) + ".mcp.sock")
        let listener = MCPListener(service: service, path: endpoint.path)
        try listener.start()
        defer { listener.stop() }

        let executable = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/jika")
        func exchange(revoke: Bool = false) async throws -> [[String: Any]] {
            try await Task.detached {
                let process = Process()
                process.executableURL = executable
                process.arguments = ["mcp"]
                var env = ProcessInfo.processInfo.environment
                env["JIKA_MCP_SOCKET"] = endpoint.path
                // XCTest injects code into the host app. Launch the actual stdio executable without that injection.
                for key in Array(env.keys) where key.hasPrefix("XCTest") || key == "DYLD_INSERT_LIBRARIES" { env[key] = nil }
                process.environment = env
                let input = Pipe(), output = Pipe()
                process.standardInput = input
                process.standardOutput = output
                try process.run()
                defer {
                    try? input.fileHandleForWriting.close()
                    if process.isRunning { process.terminate() }
                }
                let requests = [
                    #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","clientInfo":{"name":"test","version":"1"},"capabilities":{}}}"#,
                    #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#,
                    #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"screen_click","arguments":{"peer_id":"x","screen_id":"y","x":true,"y":1}}}"#,
                    #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"list_peers"}}"#,
                    #"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"list_peers"}}"#
                ]
                var results: [[String: Any]] = []
                for request in requests {
                    try input.fileHandleForWriting.write(contentsOf: Data((request + "\n").utf8))
                    var buffer = Data()
                    var fd = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
                    while !buffer.contains(10) {
                        guard poll(&fd, 1, 5000) > 0 else { throw POSIXError(.ETIMEDOUT) }
                        var chunk = [UInt8](repeating: 0, count: 4096)
                        let count = Darwin.read(fd.fd, &chunk, chunk.count)
                        guard count > 0 else { throw POSIXError(.ECONNRESET) }
                        buffer.append(contentsOf: chunk.prefix(count))
                    }
                    results.append(try XCTUnwrap(JSONSerialization.jsonObject(with: buffer) as? [String: Any]))
                    if results.count == 1 {
                        let ready = #"{"jsonrpc":"2.0","method":"notifications/initialized"}"# + "\n"
                        try input.fileHandleForWriting.write(contentsOf: Data(ready.utf8))
                    }
                    if results.count == 4 && revoke {
                        try await MainActor.run {
                            XCTAssertEqual(settings.sessions.count, 1)
                            XCTAssertEqual(settings.approvedProcessCount, 1)
                            let session = try XCTUnwrap(settings.sessions.first)
                            XCTAssertEqual(session.clientName, "test")
                            XCTAssertEqual(session.processID, process.processIdentifier)
                            settings.revokeSession(session.id)
                            XCTAssertTrue(settings.sessions.isEmpty)
                            XCTAssertEqual(settings.approvedProcessCount, 0)
                        }
                    }
                }
                return results
            }.value
        }
        let responses = try await exchange()
        XCTAssertEqual((responses[0]["result"] as? [String: Any])?["protocolVersion"] as? String, "2025-11-25")
        let advertised = try XCTUnwrap((responses[1]["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        XCTAssertEqual(Set(advertised.compactMap { $0["name"] as? String }), ["list_peers"])
        XCTAssertEqual((responses[2]["error"] as? [String: Any])?["code"] as? Int, -32602)
        XCTAssertNil((responses[3]["result"] as? [String: Any])?["isError"])
        XCTAssertNil((responses[4]["result"] as? [String: Any])?["isError"])
        XCTAssertEqual(approvals, 1)
        let deadline = ContinuousClock.now + .seconds(5)
        while !settings.sessions.isEmpty && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(settings.sessions.isEmpty)
        let revoked = try await exchange(revoke: true)
        XCTAssertNil((revoked[3]["result"] as? [String: Any])?["isError"])
        XCTAssertEqual((revoked[4]["result"] as? [String: Any])?["isError"] as? Bool, true)
        XCTAssertEqual(approvals, 2)
        let nextConnection = try await exchange()
        XCTAssertEqual((nextConnection[3]["result"] as? [String: Any])?["isError"] as? Bool, true)
        XCTAssertEqual((nextConnection[4]["result"] as? [String: Any])?["isError"] as? Bool, true)
        XCTAssertEqual(approvals, 3)
    }
}
