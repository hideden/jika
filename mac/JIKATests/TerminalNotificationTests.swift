import AppKit
import CryptoKit
import UserNotifications
import XCTest
@testable import JIKA

@MainActor
final class TerminalNotificationTests: XCTestCase {
    private func identity() throws -> (PairingIdentity, UserDefaults) {
        let name = "JIKA.Notifications." + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: name) }
        let keys = Curve25519.Signing.PrivateKey().rawRepresentation + Curve25519.KeyAgreement.PrivateKey().rawRepresentation
        return (try PairingIdentity(keyMaterial: keys, defaults: preferences, now: Date.init), preferences)
    }

    private func directory() throws -> URL {
        let directory = URL(fileURLWithPath: "/tmp/notify-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func environment(_ root: URL) -> [String: String] {
        ["SHELL": "/bin/sh", "HOME": root.path, "PATH": "/usr/bin:/bin", "ENV": "/dev/null",
         "HISTFILE": "/dev/null", "PS1": "> ", "LC_CTYPE": "UTF-8",
         "JIKA_TAB_ID": UUID().uuidString, "JIKA_MCP_SOCKET": root.appendingPathComponent("cli.sock").path]
    }

    private func wait(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("The expected change did not arrive.", file: file, line: line)
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    func testBundledCLIInRealPTYBindsToItsOwnBellAndOnlyAnAllowedDevice() async throws {
        let (host, preferences) = try identity(), (phone, _) = try identity()
        try host.pair(with: phone.pairingCode)
        try phone.pair(with: host.pairingCode)
        let model = SessionModel(role: .mac, identityProvider: { host }, cloudPreferences: preferences)
        let preview = TerminalNotificationPreview.Key(macVerifier: try APNSGateway.decodeBase64URL(host.apnsOwnerPublicKey))
        let proof = try APNSGateway.terminalGrant(identity: phone, mac: host.fingerprint,
                                                 local: (String(repeating: "ab", count: 32), "sandbox"), subscription: UUID(),
                                                 previewKey: try XCTUnwrap(preview.publicKey), notificationActions: true)
        XCTAssertTrue(model.updateReceiverDevice(phone.fingerprint) {
            $0.name = "Duo"
            $0.isListed = true
            $0.terminalEnabled = true
            $0.terminalNotificationsEnabled = false
            $0.terminalAlertGrant = proof
        })
        let root = try directory()
        let registry = TrustedTerminals()
        let first = LocalTerminalSession(directory: root, trusted: registry)
        let second = LocalTerminalSession(directory: root, trusted: registry)
        first.start(environment: environment(root))
        second.start(environment: environment(root))
        defer { first.close(); second.close() }
        model.setLocalTerminals([first, second])
        let service = MacMCPService(connections: OutgoingConnections(setup: model, localDiscovery: nil),
                                    settings: MCPSettings(defaults: preferences), terminals: registry) { _ in
            XCTFail("The verified tab does not require additional approval")
            return false
        }
        let listener = MCPListener(service: service, path: root.appendingPathComponent("cli.sock").path)
        try listener.start()
        defer { listener.stop() }
        var local: [TerminalNotice] = [], pushes: [URLRequest] = []
        model.onLocalTerminalAlert = { local.append($0) }
        model.terminalAlertSender.send = { pushes.append($0) }
        let executable = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/jika").path
        func command(_ args: String, override: String = "", success: Bool = true) async throws -> String {
            let marker = UUID().uuidString
            let location = root.appendingPathComponent(marker)
            let command = "\(override) '\(executable)' \(args) > '\(marker).txt' 2>&1; echo $? > '\(marker).tmp'; mv '\(marker).tmp' '\(marker)'\n"
            first.sendInput(Data(command.utf8))
            try await wait { FileManager.default.fileExists(atPath: location.path) }
            let reply = try String(contentsOf: location.appendingPathExtension("txt"), encoding: .utf8)
            let status = try String(contentsOf: location, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
            XCTAssertEqual(status, success ? "0" : "1", reply)
            return reply
        }
        let status = try await command("notification status")
        XCTAssertTrue(status.contains("notifications: off"), status)
        _ = try await command("notification on")
        XCTAssertTrue(first.notificationsEnabled)
        XCTAssertFalse(second.notificationsEnabled)
        _ = try await command("notification off", override: "JIKA_TAB_ID=\(second.id)", success: false)
        XCTAssertTrue(first.notificationsEnabled)
        _ = try await command("notification off")
        XCTAssertFalse(first.notificationsEnabled)
        _ = try await command("notify 'local only'")
        XCTAssertEqual(local.count, 1)
        XCTAssertEqual(local.first?.tab, first.id)
        XCTAssertEqual(local.first?.message, "local only")
        XCTAssertFalse(first.notificationsEnabled)
        XCTAssertTrue(pushes.isEmpty)
        _ = try await command("notify --to Duo 'not allowed'", success: false)
        _ = try await command("notify --to ''", success: false)
        let enabled = try await command("notification device Duo on")
        XCTAssertTrue(enabled.contains("preview-key: registered"), enabled)
        let list = try await command("list")
        XCTAssertTrue(list.contains("NOTIFY") && list.contains("DELIVERY") && list.contains("Duo") &&
                      list.contains("push") && list.contains(phone.fingerprint), list)
        _ = try await command("notify --to Duo 'build complete'")
        let body = try TerminalTestPush.decode(XCTUnwrap(pushes.first))
        let notice = try APNSGateway.readTerminalAlert(signal: body.signal, kind: body.kind, identity: phone)
        XCTAssertEqual(notice.tab, first.id)
        XCTAssertEqual(notice.message, "build complete")
        XCTAssertEqual(try TerminalNotificationPreview.open(XCTUnwrap(body.preview), signal: body.signal) { _ in preview },
                       "build complete")
        XCTAssertEqual(local.count, 1, "An explicit target narrows the audience")
        _ = try await command("notify --open files --to Duo", success: false)
        _ = try await command("notify --open screen --to Duo", success: false)
        _ = try await command("notify --open file:///etc --to Duo", success: false)
        _ = try await command("notify --open home --open files --to Duo", success: false)
        _ = try await command("notify --open home --to Duo", override: "JIKA_TAB_ID=\(second.id)", success: false)
        model.setBrowserAllowed(true, for: phone.fingerprint)
        let demo = "http://localhost:3000/ready?data=private"
        _ = try await command("notify 'screen' --open '\(demo)' --to Duo")
        let browserPush = try TerminalTestPush.decode(XCTUnwrap(pushes.last))
        let browser = try APNSGateway.readTerminalAlert(signal: browserPush.signal, kind: browserPush.kind, identity: phone)
        XCTAssertEqual(browser.action, .browser(demo))
        XCTAssertNil(browser.tab)
        XCTAssertEqual(browser.message, "screen")
        XCTAssertFalse(first.notificationsEnabled)
        _ = try await command("notification device \(phone.fingerprint) off")
        _ = try await command("notify 'wrong shell'", override: "JIKA_TAB_ID=\(second.id)", success: false)
        _ = try await command("notify --to unknown", success: false)
        registry.remove(first.id)
        _ = try await command("notify", success: false)
        XCTAssertEqual(local.count, 1)
        XCTAssertEqual(pushes.count, 2)
        XCTAssertNil(model.terminalNotificationRoute(for: phone.fingerprint))
    }

    func testDirectMCPSendNeedsItsOwnPermissionAndNoShellAndCannotGrantItselfAccess() async throws {
        let (mac, preferences) = try identity(), (phone, _) = try identity()
        try mac.pair(with: phone.pairingCode)
        try phone.pair(with: mac.pairingCode)
        let model = SessionModel(role: .mac, identityProvider: { mac }, cloudPreferences: preferences)
        let grant = try APNSGateway.terminalGrant(identity: phone, mac: mac.fingerprint,
            local: (String(repeating: "42", count: 32), "sandbox"), subscription: UUID(), notificationActions: true)
        let peer = phone.fingerprint
        XCTAssertTrue(model.updateReceiverDevice(peer) {
            $0.isListed = true
            $0.name = "Viewer"
            $0.terminalEnabled = false
            $0.terminalNotificationsEnabled = false
            $0.terminalAlertGrant = grant
        })
        var sent: [APNSGateway.TerminalAlert] = []
        model.terminalAlertSender.send = { request in
            let push = try TerminalTestPush.decode(request)
            sent.append(try APNSGateway.readTerminalAlert(signal: push.signal, kind: push.kind, identity: phone))
        }
        model.onLocalTerminalAlert = { _ in XCTFail("An explicit target must not fall back to this Mac") }
        let settings = MCPSettings(defaults: preferences)
        settings.update { $0.enabled = true }
        let registry = TrustedTerminals()
        var approvals = [CommandApprovalRequest]()
        let service = MacMCPService(connections: OutgoingConnections(setup: model, localDiscovery: nil),
                                    settings: settings, terminals: registry) { request in
            approvals.append(request)
            return request.title == L("mcp.session.approve")
        }
        let session = MCPAuthorization()
        func rejected(_ args: [String: Any]) async {
            do { _ = try await service.call(.notify, args, session: session); XCTFail("Unexpected send") } catch {}
        }
        let send = ["peer_id":peer, "message":"build completed"]
        await rejected(send)
        XCTAssertTrue(approvals.isEmpty)
        settings.update { $0.common = [.notify] }
        XCTAssertEqual(service.tools.compactMap { $0["name"] as? String }, ["send_notification"])
        await rejected(send)
        XCTAssertTrue(model.setReceiverTerminalNotifications(true, for: peer))
        XCTAssertNil(model.terminalNotificationRoute(for: peer))
        XCTAssertTrue(TerminalNotificationPreference(model: model, peer: peer).supportsActions)
        await rejected(["peer_id":"Viewer"])
        await rejected(["peer_id":peer, "open":"files"])
        await rejected(["peer_id":peer, "open":"screen"])
        await rejected(["peer_id":peer, "open":"http://localhost:3040"])
        await rejected(["peer_id":peer, "open":"terminal"])
        await rejected(["peer_id":peer, "open":"home", "tab_id":UUID().uuidString])
        await rejected(["peer_id":peer, "tab_id":UUID().uuidString])
        await rejected(["peer_id":peer, "message":"too\nmany"])
        XCTAssertTrue(sent.isEmpty)
        _ = try await service.call(.notify, send, session: session)
        XCTAssertEqual(sent.count, 1)
        XCTAssertNil(sent.first?.tab)
        XCTAssertEqual(sent.first?.action, .home)
        XCTAssertEqual(sent.first?.message, "build completed")
        XCTAssertTrue(registry.terminals.isEmpty)
        XCTAssertFalse(model.receiverServices(for: peer).terminalEnabled)
        XCTAssertEqual(approvals.map(\.title), [L("mcp.session.approve")])
        settings.update { $0.common = [.peerNotifications] }
        await rejected(send)
        do {
            _ = try await service.notifyOnce(tab: nil, message: "not accepted", target: "Viewer", terminal: nil)
            XCTFail("An external CLI must obtain its own local approval")
        } catch {}
        XCTAssertEqual(approvals.last?.title, L("command.notify"))
        XCTAssertTrue(approvals.last?.details.contains("not accepted") == true)
        XCTAssertEqual(sent.count, 1)
    }

    func testMultipleRecipientsHaveIndependentPreviewsAndCanBeMutedWhileQueued() async throws {
        let (host, preferences) = try identity()
        let first = try identity().0, second = try identity().0
        let phones = [first, second]
        let model = SessionModel(role: .mac, identityProvider: { host }, cloudPreferences: preferences)
        let verifier = try APNSGateway.decodeBase64URL(host.apnsOwnerPublicKey)
        let keys = phones.map { _ in TerminalNotificationPreview.Key(macVerifier: verifier) }
        for (index, phone) in phones.enumerated() {
            try host.pair(with: phone.pairingCode)
            try phone.pair(with: host.pairingCode)
            let registration = (String(repeating: index == 0 ? "ab" : "cd", count: 32), "sandbox")
            let grant = try APNSGateway.terminalGrant(identity: phone, mac: host.fingerprint, local: registration,
                                                     subscription: UUID(), previewKey: XCTUnwrap(keys[index].publicKey))
            XCTAssertTrue(model.updateReceiverDevice(phone.fingerprint) {
                $0.name = "Phone"
                $0.isListed = true
                $0.terminalEnabled = true
                $0.terminalNotificationsEnabled = true
                $0.terminalAlertGrant = grant
            })
        }
        let registry = TrustedTerminals(), root = try directory()
        let terminal = LocalTerminalSession(directory: root, trusted: registry)
        terminal.start(environment: environment(root))
        defer { terminal.close() }
        model.setLocalTerminals([terminal])
        let service = MacMCPService(connections: OutgoingConnections(setup: model, localDiscovery: nil),
                                    settings: MCPSettings(defaults: preferences), terminals: registry) { _ in false }
        XCTAssertThrowsError(try service.notificationPeer(named: "Phone"))
        XCTAssertEqual(try service.notificationPeer(named: first.fingerprint).id, first.fingerprint)
        var local: [TerminalNotice] = [], pushes: [TerminalTestPush] = []
        model.onLocalTerminalAlert = { local.append($0) }
        model.terminalAlertSender.send = { pushes.append(try TerminalTestPush.decode($0)) }
        let once = TerminalNotice(tab: terminal.id, status: .done, message: "一度だけ")
        let count = try await model.notifyTerminalOnce(once, target: nil)
        XCTAssertEqual(count, 3)
        XCTAssertEqual(local, [once])
        XCTAssertFalse(terminal.notificationsEnabled)
        XCTAssertEqual(pushes.count, 2)
        for (index, phone) in phones.enumerated() {
            let addressed = pushes.filter {
                (try? APNSGateway.readTerminalAlert(signal: $0.signal, kind: $0.kind, identity: phone))?.tab == terminal.id
            }
            XCTAssertEqual(addressed.count, 1)
            let push = try XCTUnwrap(addressed.first)
            let preview = try XCTUnwrap(push.preview)
            XCTAssertEqual(try TerminalNotificationPreview.open(preview, signal: push.signal) { _ in keys[index] }, once.message)
            XCTAssertThrowsError(try TerminalNotificationPreview.open(preview, signal: push.signal) { _ in keys[1 - index] })
        }
        terminal.notificationsEnabled = true
        terminal.sendInput(Data("printf '\\033]7501;app=codex:state=blocked:kind=permission\\007'\n".utf8))
        try await wait { terminal.programStatus == .permission }
        XCTAssertTrue(model.setReceiverTerminalNotifications(false, for: second.fingerprint))
        try await wait { local.count == 2 && pushes.count == 3 }
        XCTAssertEqual(local.last?.status, .permission)
        let push = try XCTUnwrap(pushes.last)
        XCTAssertNil(push.preview)
        XCTAssertEqual(try APNSGateway.readTerminalAlert(signal: push.signal, kind: push.kind, identity: first).status, .permission)
        XCTAssertTrue(model.setReceiverTerminalNotifications(false, for: first.fingerprint))
        terminal.sendInput(Data("printf '\\033]7501;app=codex:state=done\\007'\n".utf8))
        try await wait { local.count == 3 }
        XCTAssertEqual(local.last?.status, .done, "No remote recipients must still notify this Mac")
        terminal.sendInput(Data("printf '\\033]7501;app=codex:state=blocked:kind=question\\007'\n".utf8))
        try await wait { terminal.programStatus == .question }
        terminal.notificationsEnabled = false
        try await Task.sleep(for: .milliseconds(850))
        XCTAssertEqual(local.count, 3)
        XCTAssertEqual(pushes.count, 3)
    }

    func testLocalNotificationClicksFollowThePTYAcrossWindowsAndIgnoreClosedTabs() async throws {
        let (host, preferences) = try identity()
        let model = SessionModel(role: .mac, identityProvider: { host }, cloudPreferences: preferences)
        let root = try directory(), workspace = TerminalWorkspace(model: model)
        let sibling = workspace.makeSibling()
        defer { workspace.closeAll(); sibling.closeAll() }
        let first = try XCTUnwrap(workspace.createLocalTerminalForPeer(in: root, environment: environment(root)))
        let other = try XCTUnwrap(workspace.createLocalTerminalForPeer(in: root, environment: environment(root)))
        let third = try XCTUnwrap(sibling.createLocalTerminalForPeer(in: root, environment: environment(root)))
        let notices = MacTerminalNotifications()
        var submitted: [UNNotificationRequest] = []
        notices.submit = { submitted.append($0); return true }
        var activated = 0
        sibling.onActivate = { activated += 1 }
        let event = TerminalNotice(tab: first, status: .permission)
        await notices.post(event, from: nil) { XCTAssertTrue(workspace.revealLocalNotification(first)) }
        let request = try XCTUnwrap(submitted.first)
        XCTAssertEqual(request.content.body, L("notification.terminal.permission"))
        XCTAssertTrue(request.content.userInfo.isEmpty)
        XCTAssertNotEqual(request.identifier, first.uuidString)
        XCTAssertTrue(workspace.transferTab(first, to: sibling, at: 0, select: false))
        workspace.selectTab(other)
        sibling.selectTab(third)
        notices.open(UUID().uuidString)
        XCTAssertEqual(activated, 0)
        notices.open(request.identifier)
        XCTAssertEqual(activated, 1)
        XCTAssertEqual(workspace.selectedTabID, other)
        XCTAssertEqual(sibling.selectedTabID, first)
        notices.open(request.identifier)
        XCTAssertEqual(activated, 1)
        sibling.closeTab(first)
        XCTAssertFalse(workspace.revealLocalNotification(first))
        XCTAssertEqual(sibling.selectedTabID, third)
        notices.submit = { _ in false }
        await notices.post(TerminalNotice(tab: other, status: .done, message: "check"), from: nil) {
            XCTAssertTrue(workspace.revealLocalNotification(other))
        }
        let fallback = try XCTUnwrap(notices.fallback)
        XCTAssertEqual(fallback.body, "check")
        notices.open(fallback.id)
        XCTAssertNil(notices.fallback)
    }
}
