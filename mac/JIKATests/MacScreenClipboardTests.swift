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
            .object([.init(type: NSPasteboard.PasteboardType.URL.rawValue, data: Data("file:///tmp/item".utf8))]),
            // Type identifiers are case-insensitive, so another spelling names the same URL type.
            .object([.init(type: "PUBLIC.URL", data: Data("file:///tmp/item".utf8))]),
            .object([.init(type: "Public.Url", data: Data("file:///tmp/item".utf8))])
        ]
        for item in invalid {
            let wire = try encoder.encode([item])
            do { let result = try await ScreenClipboardContents.prepare(wire); result.discard(); XCTFail("Expected invalid clipboard item") }
            catch { XCTAssertEqual(error as? ScreenClipboardFailure, .unsupported) }
        }
    }

    func testReceivedItemsRoundTripThroughTheFormatSentByReleasedBuilds() async throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let text = ScreenClipboardItem.Representation(type: NSPasteboard.PasteboardType.string.rawValue, data: Data("text".utf8))
        let link = ScreenClipboardItem.Representation(type: NSPasteboard.PasteboardType.URL.rawValue,
                                                      data: Data("https://example.com/".utf8))
        let contents = Data("file".utf8)
        let wire = try encoder.encode([ScreenClipboardItem.object([text, link]), .file(name: "a.txt", data: contents)])
        // Other versions exchange exactly these keys.
        let layout: [[String: [String: Any]]] = [
            ["object": ["_0": [["type": text.type, "data": text.data], ["type": link.type, "data": link.data]] as [[String: Any]]]],
            ["file": ["name": "a.txt", "data": contents]]
        ]
        XCTAssertEqual(try PropertyListSerialization.propertyList(from: wire, format: nil) as? NSArray, layout as NSArray)

        let literal = try PropertyListSerialization.data(fromPropertyList: layout, format: .binary, options: 0)
        for payload in [wire, literal] {
            let prepared = try await ScreenClipboardContents.prepare(payload)
            defer { prepared.discard() }
            guard prepared.items.count == 2, case .object(let representations) = prepared.items[0],
                  case .file(let file) = prepared.items[1] else { return XCTFail("Expected an object and a file") }
            XCTAssertEqual(representations.map(\.type), [text.type, link.type])
            XCTAssertEqual(representations.map(\.data), [text.data, link.data])
            XCTAssertEqual(file.lastPathComponent, "a.txt")
            XCTAssertEqual(try Data(contentsOf: file), contents)
            XCTAssertNotNil(try file.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties)
        }
        let unchecked = try await ScreenClipboardContents.prepare(wire, gatekeeper: false)
        defer { unchecked.discard() }
        guard case .file(let file) = unchecked.items.last else { return XCTFail("Expected a file") }
        XCTAssertNil(try file.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties,
                     "A device whose Gatekeeper check is off pastes files without the mark")
    }

    func testListLengthsAndTotalBytesAreBoundedWhileDecoding() async throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let megabyte = Data(count: 1 << 20)
        let rejected: [(Data, ScreenClipboardFailure)] = [
            (try encoder.encode([ScreenClipboardItem]()), .unsupported),
            (try encoder.encode([ScreenClipboardItem.object([])]), .unsupported),
            (try encoder.encode(Array(repeating: ScreenClipboardItem.file(name: "a.txt", data: Data()), count: 65)), .unsupported),
            (try encoder.encode([ScreenClipboardItem.object((0..<65).map { .init(type: "com.example.type\($0)", data: Data()) })]),
             .unsupported),
            // These elements cannot be decoded, so only a length check made first reports an unsupported item.
            (sharedObjectPlist(items: 65, representations: 1, data: nil), .unsupported),
            (sharedObjectPlist(items: 64, representations: 1 << 20, data: nil), .unsupported),
            // 4,096 references to one megabyte stop at the byte limit instead of being copied out first.
            (sharedObjectPlist(items: 64, representations: 64, data: megabyte), .tooLarge),
            (sharedObjectPlist(items: 1, representations: 33, data: megabyte), .tooLarge),
            // Exactly the limit passes the byte count and fails later on its repeated type.
            (sharedObjectPlist(items: 1, representations: 32, data: megabyte), .unsupported)
        ]
        for (index, (wire, reason)) in rejected.enumerated() {
            do { let result = try await ScreenClipboardContents.prepare(wire); result.discard(); XCTFail("Expected rejected payload \(index)") }
            catch { XCTAssertEqual(error as? ScreenClipboardFailure, reason, "Payload \(index)") }
        }
        let shared = try await ScreenClipboardContents.prepare(sharedObjectPlist(items: 2, representations: 1, data: Data("x".utf8)))
        XCTAssertEqual(shared.items.count, 2)
    }

    func testWideDictionariesEndTheDecodeAtOnce() async throws {
        // One dictionary can be referenced from every list slot, and opening it costs time in proportion to its width.
        func wire(_ item: [String: Any]) throws -> Data {
            try PropertyListSerialization.data(fromPropertyList: [item], format: .binary, options: 0)
        }
        func widened(_ fields: [String: Any], by count: Int) -> [String: Any] {
            fields.merging((0..<count).map { ("unknown\($0)", $0) }) { first, _ in first }
        }
        let text: [String: Any] = ["type": "public.utf8-plain-text", "data": Data("x".utf8)]
        let file: [String: Any] = ["name": "a.txt", "data": Data("x".utf8)]
        let rejected: [[String: Any]] = [
            ["object": ["_0": [widened(text, by: 20_000)]]],
            ["object": ["_0": [widened(text, by: 7)]]],
            ["object": widened(["_0": [text]], by: 8)],
            widened(["object": ["_0": [text]]], by: 8),
            ["file": widened(file, by: 7)],
            ["object": ["_0": [text]], "file": file]
        ]
        for (index, item) in rejected.enumerated() {
            do { let result = try await ScreenClipboardContents.prepare(wire(item)); result.discard(); XCTFail("Expected rejected payload \(index)") }
            catch { XCTAssertEqual(error as? ScreenClipboardFailure, .unsupported, "Payload \(index)") }
        }
        // Repeated and long names cost the same time without adding distinct fields.
        let long = String(repeating: "k", count: 65)
        let costly: [Data] = [
            sharedObjectPlist(items: 1, representations: 1, data: Data("x".utf8), repeatedPairs: 7),
            try wire(["object": ["_0": [text.merging([long: 0]) { first, _ in first }]]]),
            try wire(["object": ["_0": [["type": String(repeating: "t", count: 256), "data": Data("x".utf8)]]]]),
            try wire(["file": ["name": String(repeating: "n", count: 256), "data": Data("x".utf8)]])
        ]
        for (index, payload) in costly.enumerated() {
            do { let result = try await ScreenClipboardContents.prepare(payload); result.discard(); XCTFail("Expected costly payload \(index)") }
            catch { XCTAssertEqual(error as? ScreenClipboardFailure, .unsupported, "Costly payload \(index)") }
        }
        let repeated = try await ScreenClipboardContents.prepare(
            sharedObjectPlist(items: 1, representations: 1, data: Data("x".utf8), repeatedPairs: 6))
        repeated.discard()
        XCTAssertEqual(repeated.items.count, 1)
        // A later version may add a field or two; those are read past.
        let accepted: [[String: Any]] = [
            ["object": ["_0": [widened(text, by: 6)]]],
            widened(["file": widened(file, by: 1)], by: 1)
        ]
        for item in accepted {
            let result = try await ScreenClipboardContents.prepare(wire(item))
            defer { result.discard() }
            XCTAssertEqual(result.items.count, 1)
        }
    }

    func testStagedFilesAreRemovedOnlyAfterThePasteboardStopsReferencingThem() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let received = expectation(description: "The received file reaches the pasteboard")
        let clipboard = MacScreenClipboard(board: board, host: false, send: { _ in }, report: { failure in
            XCTAssertNil(failure)
            received.fulfill()
        })
        clipboard.start()
        let contents = Data(repeating: 7, count: 30_000)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let wire = try encoder.encode([ScreenClipboardItem.file(name: "a.txt", data: contents)])
        clipboard.receive("!begin/1/\(wire.count)")
        for offset in stride(from: 0, to: wire.count, by: MacScreenClipboard.chunkBytes) {
            clipboard.receive(wire[offset..<min(offset + MacScreenClipboard.chunkBytes, wire.count)].base64EncodedString())
        }
        await fulfillment(of: [received], timeout: 5)
        let file = try XCTUnwrap(board.pasteboardItems?.first?.string(forType: .fileURL).flatMap(URL.init(string:)))
        let staged = file.deletingLastPathComponent().deletingLastPathComponent()
        XCTAssertEqual(try Data(contentsOf: file), contents)
        // The pasted file goes to other apps. In the item replacement folder macOS would let only JIKA open it.
        XCTAssertFalse(file.path.contains("/TemporaryItems/"), file.path)
        let root = ScreenClipboardContents.stagingRoot.resolvingSymlinksInPath().path + "/"
        XCTAssertTrue(staged.resolvingSymlinksInPath().path.hasPrefix(root), staged.path)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: staged.path)[.posixPermissions] as? Int, 0o700)

        // A Finder paste can follow the end of the session.
        clipboard.stop()
        XCTAssertEqual(try Data(contentsOf: file), contents)
        board.clearContents()
        board.setString("copied later", forType: .string)
        MacScreenClipboard.discardUnreferencedStagedFiles()
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.path))
    }

    /// A binary property list in which every item slot references one dictionary and every representation
    /// slot references another. `PropertyListEncoder` never shares objects, so this is written by hand.
    private func sharedObjectPlist(items: Int, representations: Int, data: Data?, repeatedPairs: Int = 0) -> Data {
        func integer(_ value: Int, width: Int) -> [UInt8] {
            (0..<width).reversed().map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }
        }
        func head(_ kind: UInt8, _ count: Int) -> [UInt8] {
            count < 15 ? [kind | UInt8(count)] : [kind | 0x0F, 0x12] + integer(count, width: 4)
        }
        func string(_ text: String) -> [UInt8] { head(0x50, text.utf8.count) + Array(text.utf8) }
        func list(_ count: Int, of object: UInt8) -> [UInt8] { head(0xA0, count) + [UInt8](repeating: object, count: count) }
        let objects: [[UInt8]] = [
            list(items, of: 1),
            [0xD1, 2, 3], string("object"),
            [0xD1, 4, 5], string("_0"),
            list(representations, of: 6),
            // Pairs that name a key again collapse when the dictionary is opened.
            head(0xD0, 2 + repeatedPairs) + [7, 8] + [UInt8](repeating: 8, count: repeatedPairs) + [9, 10] +
                [UInt8](repeating: 10, count: repeatedPairs),
            string("type"), string("data"), string("public.utf8-plain-text"),
            // A string in place of the data makes the representation undecodable.
            data.map { head(0x40, $0.count) + $0 } ?? string("x")
        ]
        var plist = Data("bplist00".utf8)
        var offsets: [Int] = []
        for object in objects {
            offsets.append(plist.count)
            plist.append(contentsOf: object)
        }
        let table = plist.count
        for offset in offsets { plist.append(contentsOf: integer(offset, width: 4)) }
        // Trailer: four-byte offsets, one-byte object references, object count, root object, offset table position.
        plist.append(contentsOf: [0, 0, 0, 0, 0, 0, 4, 1] + integer(objects.count, width: 8) + integer(0, width: 8) +
            integer(table, width: 8))
        return plist
    }
}
