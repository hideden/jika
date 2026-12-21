import XCTest
@testable import JIKA

final class TerminalFrameTests: XCTestCase {
    private enum LegacyTerminalFrame: Codable, Equatable {
        case openTab(id: UUID, tabID: UUID, columns: Int, rows: Int)
    }

    func testTabTimeIsOptionalUnixSecondsAndDoesNotSendViewerState() throws {
        struct PreviousTab: Codable, Equatable {
            let id: UUID
            let number: Int
            let title: String
            let status: TerminalProgramStatus?
        }
        let previous = PreviousTab(id: UUID(), number: 1, title: "codex", status: .working)
        let tab = TerminalTabInfo(id: previous.id, number: 1, title: "codex", status: .working,
                                  statusStartedAt: 1_787_654_321.125)
        let encoder = JSONEncoder(), decoder = JSONDecoder()
        XCTAssertEqual(try decoder.decode(PreviousTab.self, from: encoder.encode(tab)), previous)
        let legacy = try decoder.decode(TerminalTabInfo.self, from: encoder.encode(previous))
        XCTAssertNil(legacy.statusStartedAt)
        XCTAssertEqual(legacy.status, .working)
        let frame = TerminalFrame.tabs([tab])
        let wire = String(decoding: try encoder.encode(frame), as: UTF8.self)
        XCTAssertTrue(wire.contains(#""statusStartedAt":1787654321.125"#))
        XCTAssertFalse(wire.contains("viewed"))
        XCTAssertEqual(TerminalFrame.decode(wire), frame)
        for invalid in [-1, 253_402_300_800, Double.greatestFiniteMagnitude] {
            let bad = TerminalTabInfo(id: tab.id, number: 1, title: tab.title, status: .working, statusStartedAt: invalid)
            XCTAssertNil(TerminalFrame.decode(String(decoding: try encoder.encode(TerminalFrame.tabs([bad])), as: UTF8.self)))
        }
        XCTAssertFalse(TerminalFrame.tabs([.init(id: tab.id, number: 1, title: tab.title, statusStartedAt: 123)]).isValid)
    }

    func testStatusClockRoundsDownAndRefreshesAtDisplayBoundaries() {
        let clock = TerminalStatusClock(startedAt: 1_777_777_777.25)
        func date(_ elapsed: Double) -> Date { Date(timeIntervalSince1970: clock.startedAt + elapsed) }
        let ja = Locale(identifier: "ja_JP"), en = Locale(identifier: "en_US")
        XCTAssertEqual(clock.label(at: date(-5), locale: ja), "0秒")
        XCTAssertEqual(clock.label(at: date(59.99), locale: en), "59s")
        XCTAssertEqual(clock.label(at: date(60), locale: ja), "1分")
        XCTAssertEqual(clock.label(at: date(119.9), locale: en), "1m")
        XCTAssertEqual(clock.label(at: date(5_999.9), locale: ja), "99分")
        XCTAssertFalse(clock.isDimmed(at: date(5_999.9)))
        XCTAssertTrue(clock.isDimmed(at: date(6_000)))
        XCTAssertEqual(clock.label(at: date(6_000), locale: ja), "1時間40分")
        XCTAssertEqual(clock.label(at: date(6_000), compact: true, locale: ja), "100分")
        XCTAssertEqual(clock.label(at: date(90_000), locale: ja), "1日1時間")
        XCTAssertEqual(Array(clock.entries(from: date(58.2), mode: .normal).prefix(4)),
                       [date(58.2), date(59), date(60), date(120)])
        XCTAssertEqual(Array(clock.entries(from: date(5_992), mode: .normal).prefix(2)), [date(5_992), date(6_000)])
        XCTAssertEqual(Array(clock.entries(from: date(86_399), mode: .normal).prefix(3)),
                       [date(86_399), date(86_400), date(90_000)])
        let checkmark = TerminalStatusClock(startedAt: clock.startedAt, showsElapsed: false)
        XCTAssertEqual(Array(checkmark.entries(from: date(20), mode: .normal).prefix(4)),
                       [date(20), date(6_000), .distantFuture])
        let early = TerminalStatusClock(startedAt: 0.3, showsElapsed: false)
        let boundary = Date(timeIntervalSince1970: 6_000.3)
        XCTAssertTrue(early.isDimmed(at: boundary))
        XCTAssertEqual(Array(early.entries(from: boundary, mode: .normal).prefix(3)), [boundary, .distantFuture])
        XCTAssertEqual(TerminalProgramStatus.allCases.filter(\.showsElapsedTime),
                       [.working, .waiting, .permission, .question, .auth])
    }

    @MainActor
    func testViewingACompletionIsPerTurnLocalAndIndependentOfTheCatalog() throws {
        let first = ViewedTerminalCompletions(), second = ViewedTerminalCompletions()
        let id = UUID()
        let tab = TerminalTabInfo(id: id, number: 1, title: "codex", status: .done, statusStartedAt: 10)
        first.markViewed(try XCTUnwrap(tab.completion))
        let renamed = TerminalTabInfo(id: id, number: 1, title: "zsh", status: .done, statusStartedAt: 10)
        first.reconcile(with: [renamed])
        XCTAssertTrue(first.contains(renamed))
        XCTAssertFalse(second.contains(tab))
        let next = TerminalTabInfo(id: id, number: 1, title: "codex", status: .done, statusStartedAt: 10.5)
        first.reconcile(with: [next])
        XCTAssertFalse(first.contains(next))
        XCTAssertFalse(first.contains(tab))
        let legacy = TerminalTabInfo(id: id, number: 1, title: "codex", status: .done)
        first.markViewed(try XCTUnwrap(legacy.completion))
        first.reconcile(with: [.init(id: id, number: 1, title: "codex", status: .working)])
        XCTAssertFalse(first.contains(legacy))
        first.markViewed(try XCTUnwrap(legacy.completion))
        first.reconcile(with: [])
        XCTAssertFalse(first.contains(legacy))
    }

    func testEndReasonIsLocalizedByTheViewerAndShellDiagnosticsStayVerbatim() throws {
        for (reason, expected) in [
            ("terminal.remote.closed", L("terminal.remote.closed")),
            ("zsh exited with status 7", "zsh exited with status 7"),
        ] {
            let frame = TerminalFrame.ended(id: UUID(), reason: reason)
            let data = try JSONEncoder().encode(frame)
            guard case let .ended(_, received)? = TerminalFrame.decode(String(decoding: data, as: UTF8.self)) else {
                return XCTFail("Expected a terminal end frame")
            }
            XCTAssertEqual(received, reason)
            XCTAssertEqual(TerminalFrame.localizedEndReason(received), expected)
        }
    }

    func testLimitsAreEnforcedOnTheReceivingSide() throws {
        let id = UUID()
        let good = TerminalFrame.output(id: id, bytes: Data(repeating: 0xff, count: TerminalFrame.maxChunk))
        func decode(_ frame: TerminalFrame) throws -> TerminalFrame? {
            TerminalFrame.decode(String(decoding: try JSONEncoder().encode(frame), as: UTF8.self))
        }
        XCTAssertEqual(try decode(good), good)
        XCTAssertNil(try decode(.input(id: id, bytes: Data())))
        XCTAssertNil(try decode(.output(id: id, bytes: Data(repeating: 0, count: TerminalFrame.maxChunk + 1))))
        XCTAssertNil(try decode(.grid(id: id, columns: 80, rows: 301)))
        XCTAssertNil(TerminalFrame.decode("plain text from the message channel"))
        let tab = TerminalTabInfo(id: UUID(), number: 8, title: "Café\nTab")
        XCTAssertEqual(tab.title, "CaféTab")
        XCTAssertEqual(try decode(.tabs([tab], more: true)), .tabs([tab], more: true))
        XCTAssertEqual(try decode(.openTab(id: id, tabID: tab.id, columns: 80, rows: 24)),
                       .openTab(id: id, tabID: tab.id, columns: 80, rows: 24))
        XCTAssertNil(try decode(.tabs([tab, tab])))
        XCTAssertNil(try decode(.tabs([tab, .init(id: UUID(), number: 8, title: "zsh")])))
        XCTAssertNil(try decode(.tabs([.init(id: UUID(), number: 0, title: "zsh")])))
        XCTAssertNil(try decode(.tabs([], more: true)))
        XCTAssertNil(try decode(.openTab(id: id, tabID: tab.id, columns: 0, rows: 24)))
        let style = TerminalFrame.appearance(id: id, profile: .standard)
        XCTAssertEqual(try decode(style), style)
        var invalid = TerminalAppearance.standard
        invalid.scrollback = Int.max
        XCTAssertNil(try decode(.appearance(id: id, profile: invalid)))
    }

    func testTabCreationFramesValidateBothIdentifiersAndCanReportFailure() throws {
        let requestID = UUID()
        let tabID = UUID()
        let frames: [TerminalFrame] = [
            .createTab(requestID: requestID),
            .tabCreated(requestID: requestID, tabID: tabID),
            .tabCreated(requestID: requestID, tabID: nil),
            .closeTab(tabID: tabID),
            .tabCloseRejected(tabID: tabID),
        ]
        for frame in frames {
            let text = String(decoding: try JSONEncoder().encode(frame), as: UTF8.self)
            XCTAssertEqual(TerminalFrame.decode(text), frame)
            XCTAssertNil(TerminalFrame.decode(String(repeating: " ", count: 24 * 1024) + text))
        }
        XCTAssertNil(TerminalFrame.decode(#"{"createTab":{"requestID":"invalid"}}"#))
        XCTAssertNil(TerminalFrame.decode(#"{"createTab":{}}"#))
        XCTAssertNil(TerminalFrame.decode(#"{"closeTab":{"tabID":"invalid"}}"#))
        XCTAssertNil(TerminalFrame.decode(#"{"tabCreated":{"requestID":"\#(requestID)","tabID":1}}"#))
    }

    func testTabCatalogRequiresBooleanCreationPermission() throws {
        XCTAssertNil(TerminalFrame.decode(#"{"tabs":{"_0":[],"more":false}}"#))
        let catalog = TerminalFrame.tabs([], allowsCreation: true)
        let text = String(decoding: try JSONEncoder().encode(catalog), as: UTF8.self)
        XCTAssertEqual(TerminalFrame.decode(text), catalog)
        XCTAssertEqual(TerminalFrame.decode(#"{"tabs":{"_0":[],"more":false,"allowsCreation":false}}"#),
                       .tabs([], allowsCreation: false))
        XCTAssertNil(TerminalFrame.decode(#"{"tabs":{"_0":[],"more":false,"allowsCreation":1}}"#))
    }

    func testRichTabDetailsAreOptInAndIndependentOfTheProcessCatalog() throws {
        enum OldRequest: Codable, Equatable {
            case requestPermission(supportsLiveAlerts: Bool? = nil, notificationActions: Bool? = nil)
        }
        let encoder = JSONEncoder(), decoder = JSONDecoder()
        let previous = OldRequest.requestPermission(supportsLiveAlerts: true)
        XCTAssertEqual(try decoder.decode(TerminalFrame.self, from: encoder.encode(previous)),
                       .requestPermission(supportsLiveAlerts: true))
        for wants in [true, false] {
            let request = TerminalFrame.requestPermission(wantsTabDetails: wants)
            let wire = try encoder.encode(request)
            XCTAssertEqual(try decoder.decode(OldRequest.self, from: wire), .requestPermission())
            XCTAssertEqual(TerminalFrame.decode(String(decoding: wire, as: UTF8.self)), request)
        }
        let id = UUID()
        let details = TerminalTabDetails(title: "  Fix 100% ☕️  ", directory: "~/projects/Café")
        XCTAssertEqual(details.title, "Fix 100% ☕️")
        XCTAssertEqual(details.folderName, "Café")
        let frame = TerminalFrame.tabDetails(tabID: id, details: details)
        XCTAssertEqual(TerminalFrame.decode(String(decoding: try encoder.encode(frame), as: UTF8.self)), frame)
        let catalog = TerminalFrame.tabs([TerminalTabInfo(id: id, number: 1, title: "codex", status: .permission)])
        let wire = String(decoding: try encoder.encode(catalog), as: UTF8.self)
        XCTAssertFalse(wire.contains("directory"))
        XCTAssertFalse(wire.contains("Fix"))
        XCTAssertEqual(TerminalFrame.decode(wire), catalog)
    }

    func testRemoteDisplayHintsRejectControlCharactersAndExcessiveLengths() throws {
        let id = UUID()
        for (key, value) in [("title", "unsafe\u{202E}name"), ("title", "line\nbreak"),
                             ("directory", "/var/tmp/\u{001b}"), ("directory", "/bad\u{2028}name"),
                             ("title", String(repeating: "a", count: 513)),
                             ("directory", String(repeating: "/", count: 1025))] {
            let object: [String: Any] = ["tabDetails": ["tabID": id.uuidString, "details": [key: value]]]
            let data = try JSONSerialization.data(withJSONObject: object)
            XCTAssertNil(TerminalFrame.decode(String(decoding: data, as: UTF8.self)))
        }
        let cleaned = TerminalTabDetails(title: "invalid\u{7}", directory: "~/work")
        XCTAssertNil(cleaned.title)
        XCTAssertEqual(cleaned.folderName, "work")
        XCTAssertNil(TerminalTabDetails(title: nil, directory: "~").folderName)
        XCTAssertNil(TerminalTabDetails(title: nil, directory: "/").folderName)
    }

    func testOptInKeepsOpenTabCompatibleWithLegacyPeers() throws {
        let id = UUID()
        let tabID = UUID()
        let legacy = LegacyTerminalFrame.openTab(id: id, tabID: tabID, columns: 80, rows: 24)
        let legacyData = try JSONEncoder().encode(legacy)
        let compatible = TerminalFrame.openTab(id: id, tabID: tabID, columns: 80, rows: 24)
        XCTAssertEqual(TerminalFrame.decode(String(decoding: legacyData, as: UTF8.self)), compatible)
        let compatibleData = try JSONEncoder().encode(compatible)
        let compatibleJSON = String(decoding: compatibleData, as: UTF8.self)
        XCTAssertFalse(compatibleJSON.contains("supportsSharedSize"))
        XCTAssertFalse(compatibleJSON.contains("supportsOutputFlow"))

        let optIn = TerminalFrame.openTab(id: id, tabID: tabID, columns: 80, rows: 24,
                                         supportsSharedSize: true, supportsOutputFlow: true)
        let optInData = try JSONEncoder().encode(optIn)
        XCTAssertEqual(try JSONDecoder().decode(LegacyTerminalFrame.self, from: optInData), legacy)
        XCTAssertEqual(TerminalFrame.decode(String(decoding: optInData, as: UTF8.self)), optIn)
    }

    func testSharedSizeControlFramesAreScopedAndValidateViewport() throws {
        let id = UUID()
        let frames: [TerminalFrame] = [
            .sizeControl(id: id, canResize: true, shared: false),
            .sizeControl(id: id, canResize: false, shared: true),
            .takeSizeControl(id: id, columns: 110, rows: 48),
        ]
        for frame in frames {
            let text = String(decoding: try JSONEncoder().encode(frame), as: UTF8.self)
            XCTAssertEqual(TerminalFrame.decode(text), frame)
        }

        let invalidViewport = TerminalFrame.takeSizeControl(id: id, columns: 501, rows: 30)
        XCTAssertNil(TerminalFrame.decode(String(decoding: try JSONEncoder().encode(invalidViewport), as: UTF8.self)))
        XCTAssertNil(TerminalFrame.decode(#"{"sizeControl":{"id":"invalid","canResize":true,"shared":true}}"#))
        XCTAssertNil(TerminalFrame.decode(#"{"sizeControl":{"id":"\#(id)","canResize":true}}"#))
    }

    func testPushSetupIsOptInAndOlderPermissionsDoNotAnnounceIt() throws {
        enum Older: Codable, Equatable { case permission(Bool, allowsInput: Bool?, supportsDisplayResume: Bool?) }
        let encoder = JSONEncoder(), decoder = JSONDecoder()
        let old = Older.permission(false, allowsInput: false, supportsDisplayResume: nil)
        let challenge = UUID()
        let next = TerminalFrame.permission(false, allowsInput: false, pushChallenge: challenge)
        XCTAssertEqual(try decoder.decode(Older.self, from: encoder.encode(next)), old)
        XCTAssertEqual(try decoder.decode(TerminalFrame.self, from: encoder.encode(old)), .permission(false, allowsInput: false))
        XCTAssertEqual(try decoder.decode(TerminalFrame.self, from: encoder.encode(next)), next)
        for size in [0, 512, 4096, 4097] {
            let frame = TerminalFrame.pushSetup(challenge: challenge, request: UUID(), sealedGrant: String(repeating: "a", count: size))
            let decoded = TerminalFrame.decode(String(decoding: try encoder.encode(frame), as: UTF8.self))
            XCTAssertEqual(decoded, (1...4096).contains(size) ? frame : nil)
        }
    }

    func testOutputFlowFramesAreScopedAndValidateConsumedBytes() throws {
        let id = UUID()
        func decode(_ frame: TerminalFrame) throws -> TerminalFrame? {
            TerminalFrame.decode(String(decoding: try JSONEncoder().encode(frame), as: UTF8.self))
        }
        XCTAssertEqual(try decode(.outputFlow(id: id)), .outputFlow(id: id))
        enum OlderFlow: Codable, Equatable { case outputFlow(id: UUID) }
        let flow = TerminalFrame.outputFlow(id: id, preservesDisplay: true)
        enum OlderPermission: Codable, Equatable { case permission(Bool, allowsInput: Bool?) }
        let permission = TerminalFrame.permission(true, allowsInput: false, supportsDisplayResume: true)
        XCTAssertEqual(try JSONDecoder().decode(OlderPermission.self, from: JSONEncoder().encode(permission)),
                       .permission(true, allowsInput: false))
        XCTAssertEqual(try decode(permission), permission)
        XCTAssertEqual(try JSONDecoder().decode(OlderFlow.self, from: JSONEncoder().encode(flow)), .outputFlow(id: id))
        XCTAssertEqual(try decode(flow), flow)
        let resume = TerminalFrame.resumeOutput(id: id, newID: UUID())
        XCTAssertEqual(try decode(.suspendOutput(id: id)), .suspendOutput(id: id))
        XCTAssertEqual(try decode(resume), resume)
        XCTAssertNil(try decode(.resumeOutput(id: id, newID: id)))
        for count in [1, TerminalFrame.outputWindow] {
            let frame = TerminalFrame.outputConsumed(id: id, bytes: count)
            XCTAssertEqual(try decode(frame), frame)
        }
        for count in [-1, 0, TerminalFrame.outputWindow + 1] {
            XCTAssertNil(try decode(.outputConsumed(id: id, bytes: count)))
        }
        XCTAssertNil(TerminalFrame.decode(#"{"outputFlow":{"id":"invalid"}}"#))
        XCTAssertNil(TerminalFrame.decode(#"{"outputConsumed":{"id":"\#(id)"}}"#))
    }
}
