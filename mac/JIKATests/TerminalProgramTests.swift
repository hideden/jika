import SwiftUI
import XCTest
@testable import JIKA

final class TerminalProgramTests: XCTestCase {
    @MainActor
    func testOnlyLatestStillRelevantNoticePerPhoneAndTabIsPrepared() async throws {
        let sender = TerminalAlertSender(), tab = UUID()
        var sent: [String] = []
        sender.send = { request in sent.append(request.url?.lastPathComponent ?? "") }
        sender.schedule(tab: tab, phone: "one", status: .permission) {
            XCTFail("Superseded prompts must not be sealed or sent")
            return nil
        }
        sender.schedule(tab: tab, phone: "one", status: .done) {
            URLRequest(url: URL(string: "https://example.invalid/one")!)
        }
        sender.schedule(tab: tab, phone: "two", status: .done) {
            URLRequest(url: URL(string: "https://example.invalid/two")!)
        }
        sender.schedule(tab: UUID(), phone: "two", status: .permission) { nil }
        let deadline = ContinuousClock.now + .seconds(3)
        while sent.count < 2 && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertEqual(sent.sorted(), ["one", "two"])
    }

    @MainActor
    func testWorkspaceKeepsIndependentStatusesForBackgroundShells() async throws {
        let suite = "JIKA.TerminalProgram." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = SessionModel(role: .mac, identityProvider: { throw PairingError.missingPeer }, cloudPreferences: defaults)
        let workspace = TerminalWorkspace(model: model)
        defer { workspace.closeAll() }
        let directory = FileManager.default.temporaryDirectory
        let reports = ["state=working:app=codex", "state=blocked:app=claude-code:kind=permission:msg=V3JpdGU=",
                       "state=done:app=codex", "state=error"]
        var terminals: [LocalTerminalSession] = []
        for report in reports {
            let id = try XCTUnwrap(workspace.createLocalTerminalForPeer(in: directory, environment: [
                "SHELL": "/bin/sh", "HOME": directory.path, "PATH": "/usr/bin:/bin", "ENV": "/dev/null"
            ]))
            let terminal = try XCTUnwrap(workspace.activeLocalTerminals.first { $0.id == id })
            terminals.append(terminal)
            terminal.display.append(Data("\u{1b}]7501;\(report)\u{1b}\\".utf8))
        }
        let deadline = ContinuousClock.now + .seconds(8)
        while terminals.contains(where: { $0.programStatus == nil }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(terminals.map(\.programStatus), [.working, .permission, .done, .error])
        let bar = MacWorkspaceBar(workspace: workspace, page: .terminal, openHome: {}, openSettings: {},
                                  openTab: { _ in }, newTab: {}) { EmptyView() }
        let host = NSHostingView(rootView: bar)
        host.safeAreaRegions.remove(.container)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1024, height: 32),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.configureMainWindowChrome()
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        for width in [1024, 640] {
            window.setContentSize(NSSize(width: width, height: 32))
            try await Task.sleep(for: .milliseconds(100))
            host.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let preview = XCTAttachment(data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])),
                                        uniformTypeIdentifier: "public.png")
            preview.name = "Terminal notifications – Mac tabs \(width)"
            preview.lifetime = .keepAlways
            add(preview)
        }
        terminals[2].sendInput(Data("\n".utf8))
        XCTAssertNil(terminals[2].programStatus)
        XCTAssertEqual(terminals[3].programStatus, .error)
    }

    func testTurnsPermissionAndCompletion() {
        var reports = TerminalProgramReports()
        XCTAssertNil(reports.receive("app=codex:state=idle"))
        XCTAssertEqual(reports.status, .idle)
        XCTAssertNil(reports.receive("app=codex:state=working:progress=15"))
        XCTAssertEqual(reports.status, .working)
        XCTAssertEqual(reports.receive("state=blocked:kind=permission:app=codex"), .permission)
        XCTAssertNil(reports.receive("state=blocked:kind=permission:progress=50"))
        XCTAssertEqual(reports.status, .permission)
        XCTAssertNil(reports.receive("state=working"))
        XCTAssertEqual(reports.receive("state=done:msg=5a6M5LqG"), .done)
        XCTAssertNil(reports.receive("state=done"))
        reports.prompt()
        XCTAssertEqual(reports.status, .done)
        reports.acknowledge()
        XCTAssertNil(reports.status)
        for (kind, status) in [("question", TerminalProgramStatus.question), ("auth", .auth), ("newkind", .waiting)] {
            XCTAssertEqual(reports.receive("state=blocked:kind=" + kind), status)
            XCTAssertEqual(reports.status, status)
            reports.prompt()
            XCTAssertNil(reports.status)
        }
        XCTAssertEqual(reports.receive("state=error"), .error)
        reports.prompt()
        XCTAssertEqual(reports.status, .error)
        reports.receive("state=clear")
        XCTAssertNil(reports.status)
    }

    func testHierarchyAndReplacement() {
        var reports = TerminalProgramReports()
        reports.receive("state=working:app=claude-code")
        reports.receive("state=working:id=build:app=cargo")
        XCTAssertNil(reports.receive("state=done:id=builder"))
        XCTAssertEqual(reports.receive("state=blocked:kind=permission:id=build/test"), .permission)
        XCTAssertEqual(reports.app, "cargo")
        reports.receive("state=working:id=build")
        XCTAssertEqual(reports.app, "claude-code")
        reports.receive("state=clear:id=build")
        XCTAssertEqual(reports.status, .done, "The sibling named builder must survive")
        reports.receive("state=clear:id=builder")
        XCTAssertEqual(reports.status, .working)
        reports.receive("state=working:id=build/test")
        reports.receive("state=clear")
        XCTAssertNil(reports.status)
    }

    func testNamesOnlyReplaceARecognizedLauncherOrVersion() {
        var reports = TerminalProgramReports()
        XCTAssertEqual(reports.tabTitle(process: "2.1.348"), "2.1.348")
        reports.receive("state=working:app=claude-code")
        XCTAssertEqual(reports.tabTitle(process: "2.1.348"), "claude")
        XCTAssertEqual(reports.tabTitle(process: "node"), "claude")
        XCTAssertEqual(reports.tabTitle(process: "ssh"), "ssh")
        reports.receive("state=working:app=codex")
        XCTAssertEqual(reports.tabTitle(process: "node"), "codex")
        reports.receive("state=working:app=untrusted")
        XCTAssertEqual(reports.tabTitle(process: "node"), "node")
    }

    func testInvalidReportsNeverClearOrReplaceAnotherTask() {
        var reports = TerminalProgramReports()
        reports.receive("app=codex:state=working")
        let bad = [
            "kind=permission", "state=new", "state=clear:id=", "state=clear:id=/bad", "state=clear:id=bad?",
            "state=clear:id=a//b", "state=clear:id=a/b/c/d/e/f/g/h/i", "state=clear:id=" + String(repeating: "a", count: 33),
            "state=clear:id=" + Array(repeating: String(repeating: "a", count: 20), count: 7).joined(separator: "/"),
            "state=clear:app=" + String(repeating: "b", count: 33), "state=clear:abcdefghijklmnopq=1",
            "state=clear:unknown=" + String(repeating: "a", count: 4096), "state=clear:msg=/w==", "state=clear:msg=Z",
            "state=clear:msg=YQo=:msg=b2s=", "state=clear:title=" + Data([194, 159]).base64EncodedString(),
            "state=clear:title=" + Data(repeating: 65, count: 193).base64EncodedString(),
            "state=clear:msg=" + Data(repeating: 65, count: 2049).base64EncodedString()
        ]
        for body in bad {
            XCTAssertNil(reports.receive(body))
            XCTAssertEqual(reports.status, .working, String(body.prefix(60)))
        }
        XCTAssertEqual(reports.receive(" :broken:=:future=1: state = idle : state = done :msg=b2s"), .done)
        XCTAssertNil(reports.app)
    }

    func testLeastRecentlyUpdatedRecordIsEvicted() {
        var reports = TerminalProgramReports()
        reports.receive("state=blocked:kind=auth:id=one")
        reports.receive("state=blocked:kind=permission:id=two")
        for id in 3...256 { reports.receive("state=working:id=t\(id)") }
        XCTAssertEqual(reports.status, .permission)
        reports.receive("state=blocked:kind=auth:id=one")
        reports.receive("state=working:id=last")
        reports.receive("state=clear:id=one")
        XCTAssertEqual(reports.status, .working)
    }
}
