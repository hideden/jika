#if os(iOS)
import SwiftUI
import XCTest
@testable import JIKA

@MainActor
final class PhoneTerminalTabStripTests: XCTestCase {
    private func tabs(_ states: [TerminalProgramStatus?]) -> [TerminalTabInfo] {
        states.enumerated().map { .init(id: UUID(), number: $0.offset + 1, title: "codex", status: $0.element) }
    }

    func testPriorityIsIndependentOfTheSelectedTabAndPreservesMacOrderWithinEachState() {
        let tabs = tabs([.done, .error, .question, .working, .permission, .idle, .permission, .waiting, .auth, nil])
        XCTAssertEqual(PhoneTerminalTabWindow.ordered(tabs).map(\.number), [5, 7, 3, 9, 8, 2, 1, 4, 6, 10])
        let start = PhoneTerminalTabWindow(tabs: tabs, first: nil, capacity: 3, returnTo: nil)
        XCTAssertEqual(start.visible, Set(tabs.prefix(3).map(\.id)))
        XCTAssertEqual(start.offscreenCount, 4)
        XCTAssertEqual(start.shortcut?.tab.number, 5)
        XCTAssertEqual(start.shortcut?.direction, .right)
        XCTAssertEqual(start.leadingTab(revealing: tabs[4].id, in: tabs), tabs[3].id)
        let end = PhoneTerminalTabWindow(tabs: tabs, first: tabs.last?.id, capacity: 3, returnTo: tabs[0].id)
        XCTAssertEqual(end.visible, Set(tabs.suffix(3).map(\.id)))
        XCTAssertEqual(end.offscreenCount, 4)
        XCTAssertEqual(end.shortcut?.direction, .left)
        XCTAssertEqual(end.shortcut?.tab.number, 5)
    }

    func testNavigationKeepsTheOriginalTaskAcrossRequestsWithoutAcknowledgingThem() throws {
        let tabs = tabs([.working, nil, .done, .error, .permission, .question])
        let navigation = PhoneTerminalTabNavigation()
        var selected = tabs[0].id
        func open(_ tab: TerminalTabInfo) {
            navigation.open(tab, from: selected) { selected = $0 }
            navigation.selectionChanged(selected)
        }
        navigation.showList()
        open(tabs[4])
        XCTAssertFalse(navigation.showsList)
        XCTAssertEqual(selected, tabs[4].id)
        open(tabs[5])
        let end = PhoneTerminalTabWindow(tabs: tabs, first: tabs[3].id, capacity: 3, returnTo: navigation.returnTo)
        XCTAssertEqual(end.offscreenCount, 0)
        XCTAssertNil(end.shortcut?.direction)
        XCTAssertEqual(end.shortcut?.tab.id, tabs[0].id)
        open(try XCTUnwrap(end.shortcut?.tab))
        XCTAssertEqual(selected, tabs[0].id)
        XCTAssertNil(navigation.returnTo)
        let start = PhoneTerminalTabWindow(tabs: tabs, first: nil, capacity: 3, returnTo: nil)
        XCTAssertEqual(start.offscreenCount, 3)
        XCTAssertEqual(start.shortcut?.tab.status, .permission)

        open(tabs[4])
        navigation.selectionChanged(tabs[1].id) // Swiping the terminal takes a new route.
        XCTAssertNil(navigation.returnTo)
        open(tabs[5])
        let remaining = Array(tabs.dropFirst(5))
        let window = PhoneTerminalTabWindow(tabs: remaining, first: nil, capacity: 1, returnTo: navigation.returnTo)
        navigation.catalogChanged(from: tabs, to: remaining, window: window, selected: selected)
        XCTAssertNil(navigation.returnTo)
    }

    func testBannerOnlyAnnouncesNewOffscreenRequestsAndListDoesNotMoveFocus() {
        var tabs = tabs([.working, .working, .working, .working, .working])
        let navigation = PhoneTerminalTabNavigation()
        let selected = tabs[0].id
        func set(_ index: Int, _ status: TerminalProgramStatus) {
            let before = tabs
            tabs[index] = .init(id: tabs[index].id, number: index + 1, title: "codex", status: status)
            let window = PhoneTerminalTabWindow(tabs: tabs, first: nil, capacity: 3, returnTo: nil)
            navigation.catalogChanged(from: before, to: tabs, window: window, selected: selected)
        }
        set(1, .permission)
        set(3, .done)
        XCTAssertNil(navigation.notice)
        set(4, .permission)
        XCTAssertEqual(navigation.notice?.id, tabs[4].id)
        navigation.notice = nil
        set(4, .permission)
        XCTAssertNil(navigation.notice)
        set(4, .question)
        XCTAssertEqual(navigation.notice?.status, .question)
        set(4, .working)
        XCTAssertNil(navigation.notice)
        navigation.showList()
        set(4, .error)
        XCTAssertNil(navigation.notice)
        XCTAssertTrue(navigation.showsList)
        navigation.catalogChanged(from: tabs, to: [], window: PhoneTerminalTabWindow(
            tabs: [], first: nil, capacity: 1, returnTo: nil), selected: nil)
        XCTAssertFalse(navigation.showsList)
    }

    func testWidthBudgetAndTitleFallbacks() {
        for (width, count) in [(320, 2), (375, 3), (390, 3), (430, 3), (820, 7)] {
            XCTAssertEqual(PhoneTerminalTabWindow.capacity(width: CGFloat(width - 44), minimum: 90,
                                                          shortcut: 60, count: 20), count)
        }
        let shell = TerminalTabInfo(id: UUID(), number: 1, title: "zsh")
        XCTAssertEqual(PhoneTerminalTabItem(tab: shell, details: nil).name, "zsh")
        let path = TerminalTabDetails(title: nil, directory: "~/projects/Test")
        XCTAssertEqual(PhoneTerminalTabItem(tab: shell, details: path).name, "Test")
        let info = TerminalTabDetails(title: "Review", directory: "~/projects/Test")
        XCTAssertEqual(PhoneTerminalTabItem(tab: shell, details: info).name, "Review")
        XCTAssertEqual(PhoneTerminalTabItem(tab: shell, details: info, alias: "QA").name, "QA")
        XCTAssertEqual(shell.title, "zsh")
    }

    func testGuestIgnoresUnsolicitedRichTabFrames() {
        let model = SessionModel(guestConnection: GuestConnectionModel())
        defer { model.endGuestTerminal() }
        model.receiveGuestTerminalEvent(.terminalReady)
        model.receiveGuestTerminalEvent(.terminal(.permission(true, allowsInput: true)))
        let tab = TerminalTabInfo(id: UUID(), number: 1, title: "zsh")
        model.receiveGuestTerminalEvent(.terminal(.tabs([tab])))
        model.setTerminalTabDetailsVisible(true, owner: UUID())
        model.receiveGuestTerminalEvent(.terminal(.tabDetails(tabID: tab.id, details: .init(title: "Title", directory: "~"))))
        XCTAssertTrue(model.remoteTerminalTabDetails.isEmpty)
    }

    func testLocalNamesAndManuallyHiddenSelectionStayBoundToTheOriginalTabID() {
        let model = SessionModel(guestConnection: GuestConnectionModel())
        defer { model.endGuestTerminal() }
        let navigation = PhoneTerminalTabNavigation()
        let tabs = tabs([.working, .working, .permission])
        let current = tabs[2]
        navigation.rename(current.id, to: "  Build 🧑‍💻  ")
        XCTAssertEqual(navigation.item(current, in: model).name, "Build 🧑‍💻")
        XCTAssertEqual(navigation.item(current, in: model).program, "codex")
        navigation.firstID = tabs[0].id
        navigation.showList()
        navigation.open(current, from: current.id) { _ in XCTFail("Already attached") }
        XCTAssertFalse(navigation.showsList)
        XCTAssertEqual(navigation.firstID, current.id)
        navigation.rename(current.id, to: "")
        XCTAssertEqual(navigation.item(current, in: model).name, "codex")
        navigation.rename(current.id, to: "Review")
        let replacement = TerminalTabInfo(id: UUID(), number: current.number, title: "zsh")
        navigation.catalogChanged(from: tabs, to: [replacement], window: .init(
            tabs: [replacement], first: nil, capacity: 1, returnTo: nil), selected: replacement.id)
        XCTAssertNil(navigation.item(current, in: model).alias)
        XCTAssertEqual(navigation.item(replacement, in: model).name, "zsh")
    }

    func testSelectedTabFitsTheFullStatus() throws {
        let model = SessionModel(guestConnection: GuestConnectionModel())
        defer { model.endGuestTerminal() }
        model.receiveGuestTerminalEvent(.terminalReady)
        model.receiveGuestTerminalEvent(.terminal(.permission(true, allowsInput: true)))
        model.openTerminal(columns: 80, rows: 24)

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let container = UIViewController()
        window.rootViewController = container
        window.isHidden = false
        defer { window.isHidden = true }

        func findScroll(_ view: UIView) -> UIScrollView? {
            view as? UIScrollView ?? view.subviews.lazy.compactMap(findScroll).first
        }

        let id = UUID()
        func measure(_ tab: TerminalTabInfo, size: DynamicTypeSize, split: Bool) throws -> CGSize {
            model.receiveGuestTerminalEvent(.terminal(.tabs([tab], allowsCreation: true)))
            XCTAssertTrue(model.canCloseRemoteTerminalTab(id))
            let strip = PhoneTerminalTabStrip<EmptyView>(model: model, selectedTab: id,
                leftPaneTab: split ? id : nil, rightPaneTab: nil, select: { _ in }, add: {}, splitControl: nil)
                .dynamicTypeSize(size)
            let host = UIHostingController(rootView: strip)
            container.addChild(host)
            container.view.addSubview(host.view)
            host.view.frame = CGRect(x: 0, y: 100, width: 382, height: 200)
            host.didMove(toParent: container)
            host.view.layoutIfNeeded()
            let scroll = try XCTUnwrap(findScroll(host.view))
            return CGSize(width: scroll.contentSize.width, height: scroll.bounds.height)
        }

        for (size, status, split) in [(DynamicTypeSize.xSmall, TerminalProgramStatus.idle, false),
                                      (.large, .permission, false), (.xSmall, .auth, true),
                                      (.xxxLarge, .auth, true), (.accessibility3, .question, false)] {
            let number = split ? 12 : 1
            let tab = TerminalTabInfo(id: id, number: number, title: "codex", status: status)
            let actual = try measure(tab, size: size, split: split)
            // Compare the tab's scrollable extent with the uncompressed label at the same text size.
            let reference = HStack(spacing: 6) {
                if split { Image(systemName: "rectangle.lefthalf.inset.filled").font(.caption) }
                Text(verbatim: String(number)).font(.footnote.monospacedDigit())
                VStack(alignment: .leading, spacing: 0) {
                    Text(verbatim: tab.title).font(.subheadline.weight(.semibold))
                    TerminalStatusLine(status: status, startedAt: tab.statusStartedAt, viewed: false) { $0.label() }
                }
            }.fixedSize().dynamicTypeSize(size)
            let ideal = UIHostingController(rootView: reference).sizeThatFits(in: actual)
            let context = "\(status.label), \(size), split \(split)"
            // Allow for side padding and the close button, plus clearance above the selection underline.
            XCTAssertGreaterThanOrEqual(actual.width + 1, ideal.width + 24 + 44, context)
            XCTAssertGreaterThanOrEqual(actual.height, ideal.height + 5, context)
        }

        let plain = TerminalTabInfo(id: id, number: 1, title: "zsh")
        let long = TerminalTabInfo(id: id, number: 1, title: String(repeating: "m", count: 96), status: .auth)
        let compact = try measure(plain, size: .large, split: false)
        let detailed = try measure(long, size: .large, split: false)
        XCTAssertLessThan(compact.height, detailed.height)
        XCTAssertLessThanOrEqual(detailed.width, 382 - 44, "Leave room for the add button")
        let timed = TerminalTabInfo(id: id, number: 1, title: long.title, status: .auth,
                                    statusStartedAt: Date.now.timeIntervalSince1970 - 6_000)
        XCTAssertEqual(try measure(timed, size: .large, split: false), detailed)
    }
}
#endif
