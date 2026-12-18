import AppKit
import Combine
import SwiftUI
import XCTest
@testable import JIKA

@MainActor
final class MacWorkspaceSidebarTests: XCTestCase {
    func testSidebarRowsDescribeAllWorkspaceToolsAndKeepRemoteIdentity() throws {
        let model = SessionModel(role: .mac, identityProvider: { throw PairingError.missingPeer })
        let peer = TerminalWorkspace.RemotePeer(session: model, name: "Studio Mac")
        for kind in MacPeerToolTab.Kind.allCases {
            let tool = MacPeerToolTab(kind: kind, peer: peer)
            let row = MacSidebarTab(tab: .tool(tool), position: 7)
            XCTAssertEqual(row.icon, kind.icon)
            XCTAssertEqual(row.title, kind.title)
            XCTAssertEqual(row.detail, peer.name)
            XCTAssertTrue(row.label.contains(peer.name))
            XCTAssertTrue(row.label.contains("⌘7"))
            XCTAssertNil(row.status)
            tool.close()
        }
        let shell = TerminalTabInfo(id: UUID(), number: 5, title: "claude", status: .permission, statusStartedAt: 1_765_432_100)
        let tab = TerminalWorkspace.RemoteTab(id: UUID(), peer: peer, shell: shell)
        let row = MacSidebarTab(tab: .remote(tab), position: 11, remoteTitle: "2-5 claude")
        XCTAssertEqual(row.title, "2-5 claude")
        XCTAssertTrue(row.label.contains(TerminalProgramStatus.permission.label))
        XCTAssertFalse(row.label.contains("⌘"))
        XCTAssertEqual(row.status, .permission)
        XCTAssertEqual(row.statusStartedAt, shell.statusStartedAt)
        XCTAssertEqual(row.detail, peer.name)
    }

    func testVerticalDragGeometryTracksTabCountAndWindowSize() {
        let metrics = MacTabStripMetrics(width: 220, height: 78, vertical: true)
        XCTAssertEqual(metrics.insertionIndex(at: CGPoint(x: 210, y: 1), count: 3), 0)
        XCTAssertEqual(metrics.insertionIndex(at: CGPoint(x: 10, y: 62), count: 3), 1)
        XCTAssertEqual(metrics.insertionIndex(at: CGPoint(x: 20, y: 160), count: 3), 2)
        XCTAssertEqual(metrics.insertionIndex(at: CGPoint(x: 10, y: 360), count: 3), 3)
        XCTAssertNil(metrics.insertion(at: CGPoint(x: 255, y: 70), count: 3))
        XCTAssertEqual(metrics.insertion(at: CGPoint(x: 100, y: 70), count: 3)?.offset, 1)
        XCTAssertEqual(metrics.insertion(at: CGPoint(x: 100, y: 238), count: 3)?.offset, 3)
        XCTAssertEqual(MacSidebarTab.rowHeight(count: 4, available: 580), 78)
        XCTAssertEqual(MacSidebarTab.rowHeight(count: 8, available: 580), 72)
        XCTAssertEqual(MacSidebarTab.rowHeight(count: 10, available: 580), 58)
        XCTAssertEqual(MacSidebarTab.rowHeight(count: 10, available: 544), 54)
        XCTAssertEqual(MacSidebarTab.rowHeight(count: 20, available: 320), 50)
        XCTAssertEqual(MacWorkspaceTabLayout.width(400, available: 540), 180)
        XCTAssertEqual(MacWorkspaceTabLayout.width(400, available: 1400), 360)
        XCTAssertEqual(MacWorkspaceTabLayout.width(.nan, available: 980), MacWorkspaceTabLayout.defaultWidth)
    }

    func testSidebarMetadataUpdatesAfterCDAndCannotReplaceSharedProcessOrTriggerAlerts() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let terminal = try fixture.addShell(in: "Café App")
        var events = [TerminalProgramStatus]()
        terminal.onProgramEvent = { events.append($0) }
        _ = try await terminal.display.snapshot()
        let previous = terminal.tabTitle
        let target = try fixture.directory("作業 データ")
        terminal.sendInput(Data("cd '../作業 データ'\n".utf8))
        try await wait { URL(fileURLWithPath: terminal.shellDirectory).resolvingSymlinksInPath().path == target.resolvingSymlinksInPath().path }
        let title = "Fix the sidebar"
        let osc = "\u{1b}]2;" + title + "\u{7}"
        terminal.display.append(Data(osc.utf8.prefix(5)))
        terminal.display.append(Data(osc.utf8.dropFirst(5)))
        try await wait { terminal.sidebarTitle == title }
        XCTAssertEqual(terminal.tabTitle, previous)
        XCTAssertFalse(terminal.isRunningCommand)
        XCTAssertTrue(events.isEmpty)
        let task = "テストを更新"
        let encoded = Data(task.utf8).base64EncodedString()
        let report = "\u{1b}]7501;state=working:app=codex:title=" + encoded + "\u{1b}\\"
        terminal.display.append(Data(report.utf8))
        try await wait { terminal.sidebarTitle == task && terminal.programStatus == .working }
        let row = MacSidebarTab(tab: .local(terminal), position: 2, path: terminal.shellDirectory)
        let startedAt = try XCTUnwrap(terminal.statusStartedAt)
        XCTAssertEqual(row.statusStartedAt, startedAt)
        XCTAssertEqual(row.title, task)
        XCTAssertTrue(row.detail.hasSuffix("/作業 データ"))
        XCTAssertFalse(row.label.contains("Café"))
        XCTAssertEqual(row.program, previous)
        XCTAssertEqual(terminal.tabTitle, previous)
        XCTAssertTrue(events.isEmpty)
        terminal.display.append(Data("\u{1b}]7501;state=working:app=codex:progress=80\u{7}".utf8))
        try await wait { terminal.sidebarTitle == title }
        XCTAssertEqual(terminal.statusStartedAt, startedAt)
        terminal.display.append(Data("\u{1b}]7501;state=clear\u{7}".utf8))
        try await wait { terminal.sidebarTitle == title && terminal.programStatus == nil }
        XCTAssertNil(terminal.statusStartedAt)
        terminal.display.append(Data("\u{1b}]0;unsafe\u{202e}text\u{7}".utf8))
        try await wait { terminal.sidebarTitle == nil }
        XCTAssertNil(LocalTerminalSession.displayTitle("message\nnext"))
        XCTAssertNil(LocalTerminalSession.displayTitle(String(repeating: "x", count: 513)))
        XCTAssertNil(LocalTerminalSession.displayTitle(" \t "))
        XCTAssertEqual(LocalTerminalSession.displayTitle("  開発 🧑‍💻  "), "開発 🧑‍💻")
        let viewer = TerminalDisplay()
        viewer.onWindowTitle = { _ in XCTFail("A viewer must never receive a local tab title") }
        viewer.append(Data(osc.utf8))
        _ = try await viewer.snapshot()
    }

    func testOnlyViewingTheFinishedShellDimsItAndTheNextTurnStartsFresh() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let shell = try fixture.addShell(in: "results")
        _ = try await shell.display.snapshot()
        func report(_ value: String) {
            shell.display.append(Data("\u{1b}]7501;\(value)\u{7}".utf8))
        }
        report("state=done")
        try await wait { shell.programStatus == .done }
        let first = try XCTUnwrap(shell.statusStartedAt)
        func pane(active: Bool, selected: Bool) -> some View {
            ShellTerminalPane(terminal: shell, isSelected: selected).environment(\.appearsActive, active)
        }
        let host = NSHostingView(rootView: pane(active: true, selected: false))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        try await Task.sleep(for: .seconds(1))
        XCTAssertFalse(shell.completionViewed)
        host.rootView = pane(active: false, selected: true)
        try await Task.sleep(for: .seconds(1))
        XCTAssertFalse(shell.completionViewed)
        host.rootView = pane(active: true, selected: true)
        try await wait { shell.completionViewed }
        let row = MacSidebarTab(tab: .local(shell), position: 1)
        XCTAssertTrue(row.completionViewed)
        XCTAssertEqual(row.status, .done)
        XCTAssertTrue(row.label.contains(L("terminal.status.done.viewed")))
        host.rootView = pane(active: true, selected: false)
        report("state=done:title=UmVzdWx0")
        try await wait { shell.sidebarTitle == "Result" }
        XCTAssertEqual(shell.statusStartedAt, first)
        XCTAssertTrue(shell.completionViewed)
        report("state=working")
        try await wait { shell.programStatus == .working }
        XCTAssertFalse(shell.completionViewed)
        report("state=done")
        try await wait { shell.programStatus == .done }
        XCTAssertNotEqual(shell.statusStartedAt, first)
        shell.markCompletionViewed(startedAt: first)
        XCTAssertFalse(shell.completionViewed)
        shell.sendInput(Data("\n".utf8))
        XCTAssertNil(shell.programStatus)
        XCTAssertNil(shell.statusStartedAt)
    }

    func testGeneralSettingSwitchesLiveWindowsAndRestoresWithoutRestartingShells() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let shells = try populate(fixture)
        let workspace = fixture.workspace
        let ids = workspace.tabs.map(\.id)
        shells[0].notificationsEnabled = true
        shells[1].notificationsEnabled = true
        workspace.selectTab(shells[1].id)
        let window = fixture.show()
        let sibling = workspace.makeSibling()
        let other = try fixture.addShell(in: "Other", workspace: sibling)
        let secondary = fixture.show(sibling)
        secondary.orderBack(nil)
        window.makeKeyAndOrderFront(nil)
        _ = try await shells[1].display.snapshot()
        let web = try XCTUnwrap(shells[1].display.desktopWebView)
        try await wait { workspace.stripAnchor?.bounds.height == 32 && sibling.stripAnchor?.bounds.height == 32 }
        let frame = window.frame
        XCTAssertNil(fixture.defaults.string(forKey: MacWorkspaceTabLayout.key))
        try await attachWorkspacePreview(window, "top")
        window.navigation.showPreferences(.general)
        try await wait { self.layoutPicker(in: window) != nil }
        let picker = try XCTUnwrap(layoutPicker(in: window))
        XCTAssertEqual(picker.selectedSegment, 0)
        picker.selectedSegment = 1
        XCTAssertTrue(picker.sendAction(picker.action, to: picker.target))
        try await wait {
            fixture.defaults.string(forKey: MacWorkspaceTabLayout.key) == "sidebar"
        }
        XCTAssertEqual(sibling.selectedTabID, other.id)
        XCTAssertEqual(workspace.selectedTabID, shells[1].id)
        try await attachWorkspacePreview(window, "settings")
        try await wait {
            (workspace.stripAnchor?.bounds.height ?? 0) >= 4 * 78 &&
                (sibling.stripAnchor?.bounds.height ?? 0) > 32
        }
        window.closePage()
        try await wait { !web.isHidden && self.focused(web) }
        try await attachWorkspacePreview(window, "sidebar")
        XCTAssertEqual(window.frame, frame)
        XCTAssertEqual(workspace.tabs.map(\.id), ids)
        XCTAssertTrue(web === shells[1].display.desktopWebView)
        XCTAssertTrue(shells.allSatisfy { $0.state == .active })
        let snapshot = try await shells[1].display.snapshot()
        XCTAssertTrue(String(decoding: snapshot, as: UTF8.self).contains("SIDEBAR_READY"))
        window.setContentSize(NSSize(width: 540, height: 380))
        try await wait { workspace.stripAnchor?.bounds.width == 180 }
        try await attachWorkspacePreview(window, "sidebar-compact")
        window.navigation.showPreferences(.general)
        try await wait { self.layoutPicker(in: window) != nil }
        try await attachWorkspacePreview(window, "settings-compact")
        let compact = try XCTUnwrap(layoutPicker(in: window))
        XCTAssertEqual(compact.selectedSegment, 1)
        let bounds = compact.convert(compact.bounds, to: nil)
        XCTAssertGreaterThanOrEqual(bounds.minX, 180)
        XCTAssertLessThanOrEqual(bounds.maxX, 540)
        compact.selectedSegment = 0
        XCTAssertTrue(compact.sendAction(compact.action, to: compact.target))
        try await wait { workspace.stripAnchor?.bounds.height == 32 && sibling.stripAnchor?.bounds.height == 32 }
        window.closePage()
        try await wait { !web.isHidden && self.focused(web) }
        XCTAssertEqual(workspace.selectedTabID, shells[1].id)
        XCTAssertEqual(workspace.tabs.map(\.id), ids)
        XCTAssertEqual(fixture.defaults.string(forKey: MacWorkspaceTabLayout.key), "top")
        XCTAssertEqual(shells.map(\.programStatus), [.working, .permission, .done, nil])
    }

    func testTenTabsFitTheDefaultWindowAndKeepTheirKeyboardShortcuts() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        fixture.defaults.set("sidebar", forKey: MacWorkspaceTabLayout.key)
        var shells = try populate(fixture)
        for folder in ["api", "design", "tools", "release", "server", "tests"] {
            shells.append(try fixture.addShell(in: folder))
        }
        shells[0].notificationsEnabled = true
        let window = fixture.show()
        let workspace = fixture.workspace
        let ids = shells.map(\.id)
        try await wait { workspace.stripAnchor?.bounds.height == 540 && shells[2].programStatus == .done }
        let anchor = try XCTUnwrap(workspace.stripAnchor)
        let top = anchor.convert(NSPoint(x: 70, y: 16), to: nil)
        let bottom = anchor.convert(NSPoint(x: 70, y: 475), to: nil)
        XCTAssertTrue(workspace.sidebarContains(window.convertPoint(toScreen: top)))
        XCTAssertTrue(workspace.sidebarContains(window.convertPoint(toScreen: bottom)))
        XCTAssertEqual(anchor.visibleRect.height, anchor.bounds.height, accuracy: 1)
        try await attachWorkspacePreview(window, "ten-tabs")
        try clickWorkspace(bottom, window: window)
        try await wait { workspace.selectedTabID == ids[9] }
        XCTAssertTrue(window.performKeyEquivalent(with: try key("9", code: 25, modifiers: .command, window: window)))
        try await wait { workspace.selectedTabID == ids[8] }
        window.sendEvent(try key("\t", code: 48, modifiers: .control, window: window))
        try await wait { workspace.selectedTabID == ids[9] }
        try clickWorkspace(top, window: window)
        try await wait { workspace.selectedTabID == ids[0] }
        XCTAssertTrue(window.performKeyEquivalent(with: try key("3", code: 20, modifiers: .command, window: window)))
        let web = try XCTUnwrap(shells[2].display.desktopWebView)
        try await wait { workspace.selectedTabID == ids[2] && self.focused(web) }
        XCTAssertEqual(shells[2].programStatus, .done)
        XCTAssertEqual(workspace.tabs.map(\.id), ids)
    }

    func testTabContextMenuSwitchesLayoutsWithoutSelectingOrCreatingTabs() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let shells = try populate(fixture)
        let window = fixture.show()
        let workspace = fixture.workspace
        let ids = shells.map(\.id)
        try await wait { workspace.stripAnchor?.bounds.height == 32 }
        _ = try await shells[0].display.snapshot()
        window.contentView?.superview?.layoutSubtreeIfNeeded()
        window.contentView?.superview?.displayIfNeeded()
        let title = try XCTUnwrap(views(MacTitleBarDragRegion.DragView.self, in: window).first)
        let area = title.convert(title.bounds, to: nil)
        let blank = NSPoint(x: area.midX, y: area.midY)
        XCTAssertTrue(window.contentView?.hitTest(blank) === title)
        let frame = window.frame
        let moved = NSPoint(x: blank.x - 16, y: blank.y - 10)
        window.sendEvent(try mouse(.leftMouseDown, at: blank, window: window))
        window.sendEvent(try mouse(.leftMouseDragged, at: moved, window: window))
        window.sendEvent(try mouse(.leftMouseUp, at: moved, window: window))
        XCTAssertNotEqual(window.frame.origin, frame.origin)
        window.setFrameOrigin(frame.origin)
        try await chooseLayout(.sidebar, in: window, at: blank)
        try await wait { (workspace.stripAnchor?.bounds.height ?? 0) > 32 }
        let sidebar = try XCTUnwrap(workspace.stripAnchor)
        try await chooseLayout(.top, in: window, at: sidebar.convert(NSPoint(x: 64, y: 106), to: nil), control: true, shell: true)
        try await wait { workspace.stripAnchor?.bounds.height == 32 }
        XCTAssertEqual(workspace.selectedTabID, ids[0])
        let top = try XCTUnwrap(workspace.stripAnchor)
        let second = top.convert(NSPoint(x: workspace.tabSlotWidth * 1.5, y: 15), to: nil)
        try await chooseLayout(.sidebar, in: window, at: second, shell: true)
        try await wait { (workspace.stripAnchor?.bounds.height ?? 0) > 32 }
        XCTAssertEqual(workspace.selectedTabID, ids[0])
        let restored = try XCTUnwrap(workspace.stripAnchor)
        let empty = restored.convert(NSPoint(x: 46, y: restored.visibleRect.maxY - 22), to: nil)
        try await chooseLayout(.top, in: window, at: empty)
        try await wait { workspace.stripAnchor?.bounds.height == 32 }
        try await wait { window.contentView?.hitTest(blank) is MacTitleBarDragRegion.DragView }
        try await chooseLayout(.sidebar, in: window, at: blank, control: true)
        try await wait { (workspace.stripAnchor?.bounds.height ?? 0) > 32 }
        try await wait { window.contentView?.hitTest(blank) is MacTitleBarDragRegion.DragView }
        try await chooseLayout(.top, in: window, at: blank)
        try await wait { workspace.stripAnchor?.bounds.height == 32 }
        XCTAssertEqual(fixture.defaults.string(forKey: MacWorkspaceTabLayout.key), "top")
        XCTAssertEqual(window.frame, frame)
        XCTAssertEqual(workspace.selectedTabID, ids[0])
        XCTAssertEqual(workspace.tabs.map(\.id), ids)
        XCTAssertTrue(shells.allSatisfy { $0.state == .active })
    }

    private func chooseLayout(_ layout: MacWorkspaceTabLayout, in window: NSWindow, at point: NSPoint,
                              control: Bool = false, shell: Bool = false,
                              file: StaticString = #filePath, line: UInt = #line) async throws {
        let name = L(layout == .top ? "workspace.tabs.top" : "workspace.tabs.sidebar")
        let previous = L(layout == .top ? "workspace.tabs.sidebar" : "workspace.tabs.top")
        var choices: [String]?
        var checked: [String]?
        let subscription = NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)
            .compactMap { $0.object as? NSMenu }
            .sink { menu in
                let pick: @MainActor @Sendable () -> Void = {
                    choices = menu.items.map(\.title)
                    checked = menu.items.filter { $0.state == .on }.map(\.title)
                    let selected = menu.items.firstIndex { $0.title == name }
                    menu.cancelTracking()
                    if let selected { menu.performActionForItem(at: selected) }
                }
                RunLoop.main.perform(inModes: [.eventTracking, .default]) { MainActor.assumeIsolated(pick) }
            }
        defer { subscription.cancel() }
        let press = try XCTUnwrap(NSEvent.mouseEvent(with: control ? .leftMouseDown : .rightMouseDown,
            location: point, modifierFlags: control ? [.control] : [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        NSApp.postEvent(try mouse(control ? .leftMouseUp : .rightMouseUp, at: point, window: window), atStart: true)
        window.sendEvent(press)
        let deadline = ContinuousClock.now + .seconds(1)
        while choices == nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let labels = try XCTUnwrap(choices, "Missing contextual menu at \(point)", file: file, line: line)
        XCTAssertTrue(labels.contains(L("workspace.tabs.layout")), "\(labels)", file: file, line: line)
        XCTAssertTrue(labels.contains(name), "\(labels)", file: file, line: line)
        XCTAssertEqual(checked, [previous], "\(labels)", file: file, line: line)
        XCTAssertEqual(labels.contains(L("terminal.tab.revoke.commands")), shell, "\(labels)", file: file, line: line)
    }

    func testPinnedHomeAndSettingsAndInlinePlusKeepTheirOwnTargets() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        fixture.defaults.set("sidebar", forKey: MacWorkspaceTabLayout.key)
        let workspace = fixture.workspace
        let first = try fixture.addShell(in: "Project")
        let window = fixture.show()
        try await wait { workspace.stripAnchor?.bounds.width == 244 }
        let anchor = try XCTUnwrap(workspace.stripAnchor)
        let home = NSPoint(x: 60, y: window.frame.height - 54)
        let settings = NSPoint(x: 180, y: home.y)
        XCTAssertFalse(workspace.sidebarContains(window.convertPoint(toScreen: home)))
        XCTAssertTrue(window.contentView?.hitTest(NSPoint(x: 95, y: window.frame.height - 16)) is MacTitleBarDragRegion.DragView)
        try clickWorkspace(home, window: window)
        try await wait { window.navigation.page == .home }
        try await attachWorkspacePreview(window, "sidebar-home")
        try clickWorkspace(settings, window: window)
        try await wait { window.navigation.page == .settings }
        try await attachWorkspacePreview(window, "sidebar-settings")
        XCTAssertEqual(workspace.tabs.map(\.id), [first.id])
        let oldFooter = NSPoint(x: 122, y: 18)
        try clickWorkspace(oldFooter, window: window)
        try await Task.sleep(for: .milliseconds(75))
        XCTAssertEqual(workspace.tabs.count, 1)
        let plus = anchor.convert(NSPoint(x: 122, y: 78 + 18), to: nil)
        try clickWorkspace(plus, window: window)
        try await wait { workspace.tabs.count == 2 && window.navigation.page == .terminal }
        let second = try XCTUnwrap(workspace.selectedTabID)
        XCTAssertNotEqual(second, first.id)
        try await attachWorkspacePreview(window, "sidebar-two")
        try clickWorkspace(anchor.convert(NSPoint(x: 122, y: 34), to: nil), window: window)
        try await wait { workspace.selectedTabID == first.id }
        // The old plus position now belongs to the second real tab.
        try clickWorkspace(plus, window: window)
        try await wait { workspace.selectedTabID == second }
        XCTAssertEqual(workspace.tabs.count, 2)
        try clickWorkspace(anchor.convert(NSPoint(x: 122, y: 2 * 78 + 18), to: nil), window: window)
        try await wait { workspace.tabs.count == 3 }
        XCTAssertEqual(workspace.tabs.first?.id, first.id)
        XCTAssertEqual(first.state, .active)
    }

    func testSidebarAddButtonScrollsWithTheTabsAndOpensOneShell() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        fixture.defaults.set("sidebar", forKey: MacWorkspaceTabLayout.key)
        let workspace = fixture.workspace
        let shells = try (1...8).map { try fixture.addShell(in: "Project \($0)") }
        let window = fixture.show()
        window.setContentSize(NSSize(width: 540, height: 380))
        try await wait { workspace.stripAnchor?.bounds.width == 180 }
        let strip = try XCTUnwrap(workspace.stripAnchor)
        let plus = NSPoint(x: 26, y: 18)
        let titleBar = NSPoint(x: 176, y: window.frame.height - 16)
        XCTAssertTrue(window.contentView?.hitTest(titleBar) is MacTitleBarDragRegion.DragView)
        XCTAssertTrue(workspace.sidebarContains(window.convertPoint(toScreen: plus)))
        XCTAssertLessThan(strip.visibleRect.height, strip.bounds.height)
        workspace.selectTab(shells[7].id)
        try await wait { strip.visibleRect.maxY >= strip.bounds.maxY - 1 && strip.visibleRect.minY > 0 }
        try await attachWorkspacePreview(window, "sidebar-scrolled")
        try clickWorkspace(plus, window: window)
        try await wait { workspace.tabs.count == 9 && workspace.selectedTabID == workspace.tabs.last?.id }
        XCTAssertFalse(workspace.showingNewTabDestinations)
        XCTAssertEqual(workspace.tabs.prefix(8).map(\.id), shells.map(\.id))
        try await wait { strip.visibleRect.maxY >= strip.bounds.maxY - 1 }
        window.navigation.showPreferences(.general)
        try await wait { self.layoutPicker(in: window) != nil }
        try clickWorkspace(NSPoint(x: 92, y: plus.y), window: window)
        try await wait { workspace.tabs.count == 10 && window.navigation.page == .terminal }
        XCTAssertEqual(workspace.selectedTabID, workspace.tabs.last?.id)
    }

    func testSidebarHidesOnLastCloseAndRestoresOnNextTab() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        fixture.defaults.set("sidebar", forKey: MacWorkspaceTabLayout.key)
        fixture.defaults.set(280, forKey: MacWorkspaceTabLayout.widthKey)
        let workspace = fixture.workspace
        let first = try fixture.addShell(in: "First")
        let window = fixture.show()
        try await wait { workspace.stripAnchor?.bounds.width == 280 }
        let original = try XCTUnwrap(workspace.stripAnchor)
        workspace.closeTab(first.id)
        try await wait { window.navigation.page == .home && workspace.stripAnchor == nil }
        XCTAssertNil(original.window)
        try clickWorkspace(NSPoint(x: 176, y: window.frame.height - 16), window: window)
        try await wait { workspace.stripAnchor?.bounds.width == 280 }
        let second = try XCTUnwrap(workspace.localTerminals.first)
        XCTAssertNotEqual(first.id, second.id)
        XCTAssertEqual(workspace.tabs.count, 1)
        XCTAssertFalse(original === workspace.stripAnchor)
        XCTAssertTrue(window.performKeyEquivalent(with: try key("1", code: 18, modifiers: .command, window: window)))
        try await wait { window.navigation.page == .terminal && workspace.selectedTabID == second.id }
        XCTAssertEqual(fixture.defaults.string(forKey: MacWorkspaceTabLayout.key), "sidebar")
    }

    func testSidebarDragWithinAndAcrossWindowsKeepsTheLiveShell() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        fixture.defaults.set("sidebar", forKey: MacWorkspaceTabLayout.key)
        let shells = try populate(fixture)
        let workspace = fixture.workspace
        let ids = shells.map(\.id)
        let window = fixture.show()
        let sibling = workspace.makeSibling()
        let other = try fixture.addShell(in: "Studio", workspace: sibling)
        let second = fixture.show(sibling)
        let screen = try XCTUnwrap(window.screen).visibleFrame
        window.setFrame(NSRect(x: screen.minX, y: screen.maxY - 444, width: 540, height: 440), display: true)
        second.setFrame(NSRect(x: screen.maxX - 540, y: screen.minY + 4, width: 540, height: 440), display: true)
        window.makeKeyAndOrderFront(nil)
        try await wait {
            workspace.stripAnchor?.bounds.width == 180 && sibling.stripAnchor?.bounds.width == 180
                && shells[1].programStatus == .permission
        }
        let anchor = try XCTUnwrap(workspace.stripAnchor)
        let otherAnchor = try XCTUnwrap(sibling.stripAnchor)
        let start = anchor.convert(NSPoint(x: 77, y: 28), to: nil)
        let end = anchor.convert(NSPoint(x: 77, y: 216), to: nil)
        let frame = window.frame
        try drag(from: start, to: end, window: window)
        try await wait { workspace.tabs.map(\.id) == [ids[1], ids[2], ids[0], ids[3]] }
        // The preview slides the remaining rows into their new positions.
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(window.frame, frame)
        XCTAssertEqual(workspace.selectedTabID, ids[0])
        let screenPoint = second.convertPoint(toScreen: otherAnchor.convert(NSPoint(x: 70, y: 16), to: nil))
        guard case let .insert(destination, index) = window.tabDrop(at: screenPoint) else {
            return XCTFail("Dropping on the other sidebar must target its workspace")
        }
        XCTAssertTrue(destination === second)
        XCTAssertEqual(index, 0)
        workspace.finishExternalDrag = { [weak window] id, screenLocation in
            XCTAssertEqual(id, ids[1])
            XCTAssertEqual(screenLocation.x, screenPoint.x, accuracy: 1)
            XCTAssertEqual(screenLocation.y, screenPoint.y, accuracy: 1)
            guard let window, case let .insert(target, offset) = window.tabDrop(at: screenLocation) else {
                XCTFail("Lost sidebar drop destination")
                return false
            }
            XCTAssertEqual(offset, 0)
            return window.workspace.transferTab(id, to: target.workspace, at: offset)
        }
        try drag(from: start, to: window.convertPoint(fromScreen: screenPoint), window: window)
        try await wait { sibling.tabs.map(\.id) == [ids[1], other.id] }
        XCTAssertNil(sibling.incomingTabInsertion)
        XCTAssertTrue(sibling.localTerminals.first === shells[1])
        XCTAssertEqual(shells[1].state, .active)
        XCTAssertEqual(shells[1].programStatus, .permission)
        XCTAssertEqual(workspace.tabs.map(\.id), [ids[2], ids[0], ids[3]])
    }

    func testResizingSidebarPreservesPreferredWidthAndRevealsTheSelectedRow() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        fixture.defaults.set("sidebar", forKey: MacWorkspaceTabLayout.key)
        let shells = try (1...8).map { try fixture.addShell(in: "Shell\($0)") }
        let workspace = fixture.workspace
        let window = fixture.show()
        window.setContentSize(NSSize(width: 980, height: 380))
        let height = MacSidebarTab.rowHeight(count: 8, available: 264)
        try await wait { workspace.stripAnchor?.bounds.height == height * 8 + MacNewTabButton.sidebarHeight }
        let anchor = try XCTUnwrap(workspace.stripAnchor)
        let width = MacWorkspaceTabLayout.defaultWidth
        XCTAssertEqual(anchor.bounds.width, width)
        let handle = anchor.convert(NSPoint(x: width - 2, y: 64), to: nil)
        let release = NSPoint(x: handle.x + 48, y: handle.y)
        window.sendEvent(try mouse(.leftMouseDown, at: handle, window: window))
        window.sendEvent(try mouse(.leftMouseDragged, at: release, window: window))
        window.sendEvent(try mouse(.leftMouseUp, at: release, window: window))
        try await wait { anchor.bounds.width == width + 48 }
        XCTAssertEqual(fixture.defaults.double(forKey: MacWorkspaceTabLayout.widthKey), width + 48)
        workspace.selectTab(shells[7].id)
        try await wait { anchor.visibleRect.maxY >= anchor.bounds.maxY - 1 && anchor.visibleRect.minY > 0 }
        window.setContentSize(NSSize(width: 540, height: 380))
        try await wait { anchor.bounds.width == 180 }
        let narrow = anchor.convert(NSPoint(x: 178, y: anchor.visibleRect.midY), to: nil)
        window.sendEvent(try mouse(.leftMouseDown, at: narrow, window: window))
        window.sendEvent(try mouse(.leftMouseUp, at: narrow, window: window))
        XCTAssertEqual(fixture.defaults.double(forKey: MacWorkspaceTabLayout.widthKey), width + 48)
        window.setContentSize(NSSize(width: 980, height: 380))
        try await wait { anchor.bounds.width == width + 48 }
        let tabEnd = anchor.bounds.maxY - MacNewTabButton.sidebarHeight
        let start = anchor.convert(NSPoint(x: 90, y: tabEnd - 28), to: nil)
        let end = anchor.convert(NSPoint(x: 90, y: tabEnd - height * 1.8), to: nil)
        try drag(from: start, to: end, window: window)
        try await wait { workspace.tabs.suffix(2).map(\.id) == [shells[7].id, shells[6].id] }
        workspace.selectTab(shells[0].id)
        try await wait { anchor.visibleRect.minY <= 1 }
        XCTAssertEqual(workspace.selectedTabID, shells[0].id)
        let reset = anchor.convert(NSPoint(x: anchor.bounds.maxX - 2, y: anchor.visibleRect.midY), to: nil)
        let target = try XCTUnwrap(window.contentView?.hitTest(reset))
        // Inactive test windows normalize the first event to a single click.
        // Deliver the double click to the view at the divider, without stealing focus.
        target.mouseDown(with: try mouse(.leftMouseDown, at: reset, window: window, clicks: 2))
        target.mouseUp(with: try mouse(.leftMouseUp, at: reset, window: window, clicks: 2))
        try await wait { anchor.bounds.width == width }
        XCTAssertEqual(fixture.defaults.double(forKey: MacWorkspaceTabLayout.widthKey), width)
    }

    private func key(_ text: String, code: UInt16, modifiers: NSEvent.ModifierFlags = [], window: NSWindow) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
    }

    private func drag(from start: NSPoint, to end: NSPoint, window: NSWindow) throws {
        for step in 1...8 {
            let progress = CGFloat(step) / 8
            let point = NSPoint(x: start.x + progress * (end.x - start.x), y: start.y + progress * (end.y - start.y))
            NSApp.postEvent(try mouse(.leftMouseDragged, at: point, window: window), atStart: false)
        }
        NSApp.postEvent(try mouse(.leftMouseUp, at: end, window: window), atStart: false)
        window.sendEvent(try mouse(.leftMouseDown, at: start, window: window))
    }

    // Use isolated login shells, a fresh settings domain and local terminal
    // reports. No real AI command, connected device or push service is needed.
    @MainActor private final class Fixture {
        let name = "JIKA.TabSidebar." + UUID().uuidString
        let defaults: UserDefaults
        let model: SessionModel
        let connections: MacConnections
        let root: URL
        var workspace: TerminalWorkspace { connections.terminalWorkspace }
        var windows: [UnifiedWorkspaceWindow] = []

        init() throws {
            defaults = try XCTUnwrap(UserDefaults(suiteName: name))
            defaults.set("dark", forKey: JIKAStyle.appearancePreferenceKey)
            model = SessionModel(role: .mac, identityProvider: { throw PairingError.missingPeer }, cloudPreferences: defaults)
            connections = MacConnections(setup: model)
            root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(name)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }

        func directory(_ subdirectory: String) throws -> URL {
            let folder = root.appendingPathComponent(subdirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return folder
        }

        func addShell(in folder: String, workspace: TerminalWorkspace? = nil) throws -> LocalTerminalSession {
            let owner = workspace ?? self.workspace
            let id = try XCTUnwrap(owner.createLocalTerminalForPeer(in: directory(folder), environment: [
                "SHELL": "/bin/bash", "PATH": "/usr/bin:/bin", "HOME": root.path, "ENV": "/dev/null",
                "LANG": "en_US.UTF-8", "BASH_SILENCE_DEPRECATION_WARNING": "1"
            ]))
            return try XCTUnwrap(owner.localTerminals.first { $0.id == id })
        }

        func show(_ workspace: TerminalWorkspace? = nil) -> UnifiedWorkspaceWindow {
            let owner = workspace ?? self.workspace
            let nav = MacWorkspaceNavigation()
            nav.page = .terminal
            let window = UnifiedWorkspaceWindow(workspace: owner, navigation: nav,
                                                autosaveName: name + ".\(windows.count)", appearancePreferences: defaults) {
                MacUnifiedView(model: model, connections: connections, guestReception: MacGuestReception(preferences: defaults),
                               navigation: nav, workspace: owner, terminalProfiles: TerminalProfileStore(defaults: defaults),
                               openTerminal: { _, _ in })
            }
            windows.append(window)
            window.makeKeyAndOrderFront(nil)
            return window
        }

        func close() {
            workspace.closeAll()
            for (index, window) in windows.enumerated() {
                window.close()
                NSWindow.removeFrame(usingName: name + ".\(index).v2")
            }
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: root)
        }
    }

    private func populate(_ fixture: Fixture) throws -> [LocalTerminalSession] {
        try [
            ("jika", "サイドバーの改善", "app=codex:state=working"),
            ("client", "通知設定のテスト", "app=claude-code:state=blocked:kind=permission"),
            ("docs", "README の更新", "app=codex:state=done"),
            ("sandbox", "", "")
        ].map { directory, title, status in
            let shell = try fixture.addShell(in: directory)
            if !title.isEmpty {
                shell.display.append(Data("\u{1b}]2;\(title)\u{7}\u{1b}]7501;\(status)\u{7}".utf8))
            }
            shell.display.append(Data("\r\nSIDEBAR_READY\r\n".utf8))
            return shell
        }
    }

    private func views<T: NSView>(_ type: T.Type, in window: NSWindow) -> [T] {
        guard let content = window.contentView else { return [] }
        var pending = [content]
        var views: [T] = []
        while let view = pending.popLast() {
            if let match = view as? T { views.append(match) }
            pending.append(contentsOf: view.subviews)
        }
        return views
    }

    private func layoutPicker(in window: NSWindow) -> NSSegmentedControl? {
        views(NSSegmentedControl.self, in: window).first {
            $0.segmentCount == 2 && $0.label(forSegment: 0) == L("workspace.tabs.top") &&
                $0.label(forSegment: 1) == L("workspace.tabs.sidebar")
        }
    }

    private func focused(_ view: NSView) -> Bool {
        guard let responder = view.window?.firstResponder as? NSView else { return false }
        return responder === view || responder.isDescendant(of: view)
    }

    private func wait(file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(7)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Unexpected sidebar state", file: file, line: line)
                throw CocoaError(.coderValueNotFound)
            }
            try await Task.sleep(for: .milliseconds(25))
        }
    }

}

extension XCTestCase {
    @MainActor fileprivate func mouse(_ type: NSEvent.EventType, at point: NSPoint, window: NSWindow, clicks: Int = 1) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 1, clickCount: clicks, pressure: 1))
    }

    @MainActor func clickWorkspace(_ point: NSPoint, window: NSWindow) throws {
        NSApp.postEvent(try mouse(.leftMouseUp, at: point, window: window), atStart: true)
        window.sendEvent(try mouse(.leftMouseDown, at: point, window: window))
    }

    @MainActor func attachWorkspacePreview(_ window: NSWindow, _ name: String) async throws {
        try await Task.sleep(for: .milliseconds(200))
        let view = try XCTUnwrap(window.contentView?.superview)
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let image = XCTAttachment(data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])),
                                  uniformTypeIdentifier: "public.png")
        image.name = name
        image.lifetime = .keepAlways
        add(image)
    }
}
