import XCTest
@testable import JIKA

final class TerminalFrameTests: XCTestCase {
    private enum LegacyTerminalFrame: Codable, Equatable {
        case openTab(id: UUID, tabID: UUID, columns: Int, rows: Int)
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

    func testOutputFlowFramesAreScopedAndValidateConsumedBytes() throws {
        let id = UUID()
        func decode(_ frame: TerminalFrame) throws -> TerminalFrame? {
            TerminalFrame.decode(String(decoding: try JSONEncoder().encode(frame), as: UTF8.self))
        }
        XCTAssertEqual(try decode(.outputFlow(id: id)), .outputFlow(id: id))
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
