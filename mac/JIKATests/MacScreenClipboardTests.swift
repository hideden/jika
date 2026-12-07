import AppKit
import XCTest
@testable import JIKA

@MainActor
final class MacScreenClipboardTests: XCTestCase {
    func testConcealedOrPreviouslySyncedItemsAreSkippedAsAGroup() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        for marker in [NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"), ScreenClipboardContents.marker] {
            let first = NSPasteboardItem()
            first.setString("visible", forType: .string)
            let second = NSPasteboardItem()
            second.setString("private", forType: .string)
            second.setData(Data(), forType: marker)
            board.clearContents()
            XCTAssertTrue(board.writeObjects([first, second]))
            XCTAssertNil(try ScreenClipboardContents.capture(board))
        }
    }

    func testRegularFileLimitAndUnsupportedFileReferences() async throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: folder) }
        let file = folder.appendingPathComponent("large")
        XCTAssertTrue(fm.createFile(atPath: file.path, contents: nil))
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: UInt64(ScreenClipboardContents.maxBytes) + 1)
        try handle.close()
        let link = folder.appendingPathComponent("link")
        try fm.createSymbolicLink(at: link, withDestinationURL: file)
        for (url, reason) in [(file, ScreenClipboardFailure.tooLarge), (folder, .unsupported), (link, .unsupported)] {
            do { _ = try await ScreenClipboardContents.encode([.file(url)]); XCTFail("Expected a rejected clipboard file") }
            catch { XCTAssertEqual(error as? ScreenClipboardFailure, reason) }
        }
    }

    func testReceivedPathsAndFileReferenceRepresentationsCannotBecomeLocalPasteboardItems() async throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let invalid: [ScreenClipboardItem] = [
            .file(name: "../elsewhere", data: Data()),
            .object([.init(type: NSPasteboard.PasteboardType.fileURL.rawValue, data: Data("file:///tmp/item".utf8))]),
            .object([.init(type: NSPasteboard.PasteboardType.URL.rawValue, data: Data("file:///tmp/item".utf8))])
        ]
        for item in invalid {
            let wire = try encoder.encode([item])
            do { let result = try await ScreenClipboardContents.prepare(wire); result.discard(); XCTFail("Expected invalid clipboard item") }
            catch { XCTAssertEqual(error as? ScreenClipboardFailure, .unsupported) }
        }
    }
}
