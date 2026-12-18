import CryptoKit
import Darwin
import SwiftUI
import XCTest
@testable import JIKA

@MainActor
final class TrustedTerminalsTests: XCTestCase {
    private func defaults() throws -> UserDefaults {
        let name = UUID().uuidString
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: name) }
        return try XCTUnwrap(UserDefaults(suiteName: name))
    }

    func testOnlyACommandUnderAnApprovedTerminalsHelperBelongsToIt() {
        let registry = TrustedTerminals()
        let first = LocalTerminalSession(trusted: registry), second = LocalTerminalSession(trusted: registry)
        registry.add(first, processID: 500)
        registry.add(second, processID: 600)
        // jika (900) ← zsh (800) ← helper (500); a tmux server's pane (901) hangs off launchd.
        let parents: [pid_t: pid_t] = [900: 800, 800: 500, 500: 400, 400: 1, 901: 1, 902: 600, 7: 8, 8: 7]
        let parent = { (pid: pid_t) in parents[pid] }
        XCTAssertEqual(registry.terminal(running: 900, parent: parent), first.id)
        XCTAssertEqual(registry.terminal(running: 902, parent: parent), second.id)
        XCTAssertNil(registry.terminal(running: 901, parent: parent))
        // The helper itself is not a command run in the terminal, and a parent loop ends the search.
        XCTAssertNil(registry.terminal(running: 500, parent: parent))
        XCTAssertNil(registry.terminal(running: 7, parent: parent))
        XCTAssertNil(registry.terminal(running: 12345, parent: parent))

        registry.remove(first.id)
        XCTAssertFalse(registry.isTrusted(first.id))
        XCTAssertNil(registry.terminal(running: 900, parent: parent))
        XCTAssertEqual(registry.terminals.map(\.id), [second.id])

        // A terminal that is gone is never trusted, even before anything removes its entry.
        var released: LocalTerminalSession? = LocalTerminalSession(trusted: registry)
        let releasedID = released!.id
        registry.add(released!, processID: 700)
        released = nil
        XCTAssertFalse(registry.isTrusted(releasedID))
        XCTAssertNil(registry.terminal(running: 950, parent: { [950: 700][$0] }))
        XCTAssertEqual(registry.terminals.map(\.id), [second.id])
    }

    func testARealShellsCommandsBelongToItsTerminalUntilRevokedOrClosed() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        let environment = ["SHELL": "/bin/sh", "HOME": directory.path, "PATH": "/usr/bin:/bin", "ENV": "/dev/null",
                           "HISTFILE": "/dev/null", "PS1": "> ", "LC_CTYPE": "UTF-8"]
        let registry = TrustedTerminals()
        let terminal = LocalTerminalSession(directory: directory, trusted: registry)
        let other = LocalTerminalSession(directory: directory, trusted: registry)
        defer { terminal.close(); other.close() }
        terminal.start(environment: environment)
        other.start(environment: environment)
        XCTAssertEqual(terminal.state, .active)
        XCTAssertEqual(Set(registry.terminals.map(\.id)), [terminal.id, other.id])

        // A command two levels below the login shell, like jika run from a script.
        let marker = directory.appendingPathComponent("pid")
        terminal.sendInput(Data("/bin/sh -c 'echo $$ > pid.tmp; mv pid.tmp pid; exec /bin/sleep 30'\n".utf8))
        let deadline = ContinuousClock.now + .seconds(8)
        while !FileManager.default.fileExists(atPath: marker.path) {
            guard ContinuousClock.now < deadline else { return XCTFail("The command did not start.") }
            try await Task.sleep(for: .milliseconds(20))
        }
        let command = try XCTUnwrap(pid_t(String(decoding: try Data(contentsOf: marker), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)))
        XCTAssertEqual(registry.terminal(running: command), terminal.id)
        // This test process is outside every terminal.
        XCTAssertNil(registry.terminal(running: getpid()))

        registry.remove(terminal.id)
        XCTAssertNil(registry.terminal(running: command))
        XCTAssertEqual(registry.terminals.map(\.id), [other.id])
        other.close()
        XCTAssertTrue(registry.terminals.isEmpty)
    }

    func testAGuestsShellIsNeverApprovedButTheOwnersShellsAre() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        let environment = ["SHELL": "/bin/sh", "HOME": directory.path, "PATH": "/usr/bin:/bin", "ENV": "/dev/null",
                           "HISTFILE": "/dev/null", "PS1": "> ", "LC_CTYPE": "UTF-8"]
        let preferences = try defaults()
        let keys = Curve25519.Signing.PrivateKey().rawRepresentation + Curve25519.KeyAgreement.PrivateKey().rawRepresentation
        let identity = try PairingIdentity(keyMaterial: keys, defaults: preferences, now: Date.init)
        let owner = TerminalWorkspace(model: SessionModel(role: .mac, identityProvider: { identity }, cloudPreferences: preferences))
        let guest = TerminalWorkspace(model: SessionModel(guestConnection: GuestConnectionModel()))
        defer { owner.closeAll(); guest.closeAll() }

        let ownerShell = try XCTUnwrap(owner.createLocalTerminalForPeer(in: directory, environment: environment))
        let guestShell = try XCTUnwrap(guest.createLocalTerminalForPeer(in: directory, environment: environment))
        XCTAssertEqual(guest.localTerminals.first?.state, .active)
        XCTAssertTrue(TrustedTerminals.shared.isTrusted(ownerShell))
        XCTAssertFalse(TrustedTerminals.shared.isTrusted(guestShell))
        owner.closeAll()
        XCTAssertFalse(TrustedTerminals.shared.isTrusted(ownerShell))
    }

    func testOnlyAnApprovedTerminalSkipsTheCommandApproval() async throws {
        let registry = TrustedTerminals()
        var asked = 0
        let service = MacMCPService(connections: OutgoingConnections(localDiscovery: nil),
                                    settings: MCPSettings(defaults: try defaults()), terminals: registry) { _ in
            asked += 1
            return false
        }
        let terminal = LocalTerminalSession(trusted: registry)
        registry.add(terminal, processID: 4242)
        let request = CommandApprovalRequest(title: L("command.sendonce"))

        let fromTerminal = try await service.approve(request, terminal: terminal.id)
        XCTAssertTrue(fromTerminal)
        XCTAssertEqual(asked, 0)
        let fromElsewhere = try await service.approve(request, terminal: nil)
        let fromUnknown = try await service.approve(request, terminal: UUID())
        XCTAssertFalse(fromElsewhere)
        XCTAssertFalse(fromUnknown)
        XCTAssertEqual(asked, 2)

        XCTAssertTrue(terminal.automaticallyApprovesCommands)
        terminal.revokeCommandApproval()
        XCTAssertFalse(terminal.automaticallyApprovesCommands)
        let afterRevoking = try await service.approve(request, terminal: terminal.id)
        XCTAssertFalse(afterRevoking)
        XCTAssertEqual(asked, 3)
    }

    func testApprovedSessionsOnlyShowMCPClientsWhileThreeShellsStayTrusted() async throws {
        let settings = MCPSettings(defaults: try defaults())
        settings.update { $0.enabled = true }
        let registry = TrustedTerminals.shared
        let shells = (0..<3).map { index in
            let shell = LocalTerminalSession(trusted: registry)
            registry.add(shell, processID: pid_t(4242 + index))
            return shell
        }
        defer { for shell in shells { registry.remove(shell.id) } }
        XCTAssertEqual(settings.approvedProcessCount, 0)
        XCTAssertTrue(shells.allSatisfy(\.automaticallyApprovesCommands))
        let session = UUID()
        settings.addSession(session, clientName: "Codex · JIKA dev 通知テスト", processID: 4343)
        XCTAssertEqual(settings.approvedProcessCount, 1)
        XCTAssertEqual(settings.sessions.map(\.id), [session])
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 520), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        for language in ["ja", "en"] {
            let form = Form { MCPSettingsView(settings: settings) }
                .formStyle(.grouped)
                .environment(\.locale, Locale(identifier: language))
            window.contentViewController = NSHostingController(rootView: form)
            window.setContentSize(NSSize(width: 560, height: 520))
            window.orderFront(nil)
            let content = try XCTUnwrap(window.contentView)
            content.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(200))
            content.displayIfNeeded()
            let bitmap = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds))
            content.cacheDisplay(in: content.bounds, to: bitmap)
            let screenshot = XCTAttachment(data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])),
                                           uniformTypeIdentifier: "public.png")
            screenshot.name = "approved-sessions-\(language)"
            screenshot.lifetime = .keepAlways
            add(screenshot)
            window.contentViewController = nil
        }
        shells[1].revokeCommandApproval()
        XCTAssertTrue(shells[0].automaticallyApprovesCommands)
        XCTAssertFalse(shells[1].automaticallyApprovesCommands)
        XCTAssertTrue(shells[2].automaticallyApprovesCommands)
        XCTAssertEqual(settings.approvedProcessCount, 1)
        settings.removeSession(session)
        XCTAssertEqual(settings.approvedProcessCount, 0)
        XCTAssertTrue(shells[0].automaticallyApprovesCommands)
    }
}
