import XCTest
@testable import JIKA

final class TerminalFrameTests: XCTestCase {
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
        let tab = TerminalTabInfo(id: UUID(), number: 8, title: "作業\nタブ")
        XCTAssertEqual(tab.title, "作業タブ")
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
}
