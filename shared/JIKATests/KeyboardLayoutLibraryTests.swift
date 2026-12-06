#if os(iOS)
import UniformTypeIdentifiers
import XCTest
@testable import JIKA

@MainActor
final class KeyboardLayoutLibraryTests: XCTestCase {
    private let close: [String: Any] = ["id": "close", "label": "閉じる", "rect": [0, 1, 1, 1], "tap": ["app": "hideKeyboard"]]

    private var gameKeys: [[String: Any]] {
        [["id": "move", "label": "W", "rect": [0, 0, 1.1, 1], "press": ["key": "KeyW"]],
         ["id": "mine", "label": "L", "rect": [1.1, 0, 0.2, 1], "press": ["mouse": "primary"]],
         ["id": "use", "label": "R", "rect": [1.3, 0, 1.3, 1], "press": ["mouse": "secondary"]]]
    }

    private func gameSlot(keys: [[String: Any]], height: Any = 22) -> [String: Any] {
        ["device": "iphone", "orientation": "horizontal", "full": ["startPage": "game"],
         "pages": ["game": ["size": [2.6, 2], "heightPercent": height, "keys": keys + [close]]]]
    }

    private var gameSlot: [String: Any] { gameSlot(keys: gameKeys) }

    private func setData(_ layouts: [[String: Any]], name: String = "Set", version: Any = 1) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["version": version, "name": name, "layouts": layouts], options: .sortedKeys)
    }

    func testStandardSetsImportThroughDocumentURL() async throws {
        let suite = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
        let store = KeyboardLayoutLibrary(directory: directory, preferences: prefs)
        for name in ["jika-standard-terminal", "jika-standard-desktop"] {
            let url = try XCTUnwrap(Bundle(for: type(of: self)).url(forResource: name + ".jikakey", withExtension: "json"))
            let file = try await store.importFile(at: url)
            XCTAssertEqual(file.name, name)
            XCTAssertEqual((file.definition["layouts"] as? [[String: Any]])?.count, 8)
            XCTAssertEqual(file.definition as NSDictionary, try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? NSDictionary)
        }
        XCTAssertEqual(store.files.count, 2)
    }

    func testVersionOnePagesAreRequiredAndSlotsAreUnique() throws {
        for field: Any in [0, 2, true, "1", NSNull()] {
            XCTAssertThrowsError(try KeyboardLayoutFile(data: setData([gameSlot], version: field)))
        }
        XCTAssertThrowsError(try KeyboardLayoutFile(data: setData([gameSlot, gameSlot])))
        let legacy: [String: Any] = ["device": "iphone", "orientation": "horizontal", "compact": ["heightPercent": 22]]
        XCTAssertThrowsError(try KeyboardLayoutFile(data: setData([legacy])))
        for patch: [String: Any] in [["pages": [:]], ["full": ["startPage": "missing"]], ["heightPercent": 20], ["full": NSNull()]] {
            XCTAssertThrowsError(try KeyboardLayoutFile(data: setData([gameSlot.merging(patch) { _, new in new }])))
        }
        for height: Any in [75.01, 100, 0, -1, "20", true, NSNull()] {
            XCTAssertThrowsError(try KeyboardLayoutFile(data: setData([gameSlot(keys: gameKeys, height: height)]))) { error in
                guard case KeyboardLayoutError.heightPercent(let board) = error else { return XCTFail("\(error)") }
                XCTAssertTrue(board.contains("game"))
            }
        }
        XCTAssertNoThrow(try KeyboardLayoutFile(data: setData([gameSlot(keys: gameKeys, height: 75)])))
        XCTAssertNoThrow(try KeyboardLayoutFile(data: setData([gameSlot(keys: gameKeys, height: 0.5)])))
    }

    func testReachableCloseRouteOnEachInputTargetAndCurrentActionFormat() throws {
        let key: [String: Any] = ["id": "open", "label": "開く", "rect": [0, 0, 1, 1]]
        let start: [String: Any] = ["size": [1, 1], "heightPercent": 12, "keys": [
            key.merging(["flick": ["right": ["label": "→", "page": "tool"]]]) { _, new in new }]]
        let end: [String: Any] = ["size": [1, 2], "heightPercent": 36, "keys": [close,
            key.merging(["tap": ["text": "/", "shortcut": ["key": "Slash"], "repeat": false, "after": ["app": "goBack"]],
                         "shift": ["when": "shiftOnly", "text": "?"], "longPress": ["app": "goToStartPage"]]) { _, new in new }]]
        func check(_ startPage: [String: Any], _ endPage: [String: Any]) throws {
            let slot: [String: Any] = ["device": "duo-outer", "orientation": "horizontal", "compact": ["startPage": "menu"],
                                       "pages": ["menu": startPage, "tool": endPage]]
            _ = try KeyboardLayoutFile(data: setData([slot]))
        }
        try check(start, end)
        let inaccessible = start.merging(["keys": [key.merging(["tap": ["key": "Lang1", "after": ["page": "tool"]]]) { _, new in new }]]) { _, new in new }
        XCTAssertThrowsError(try check(inaccessible, end))
        let trapped = end.merging(["keys": [key.merging(["tap": ["app": "goBack"]]) { _, new in new }]]) { _, new in new }
        XCTAssertThrowsError(try check(start, trapped))
    }

    func testStandaloneSVGUsesAnXMLParserAndSameIconProfileAsThePreview() throws {
        func file(_ svg: String) throws -> KeyboardLayoutFile {
            let key = gameKeys[0].merging(["icon": ["svg": svg], "colors": ["foreground": ["light": "#012", "dark": "#CDEF01"]]]) { _, new in new }
            return try KeyboardLayoutFile(data: setData([gameSlot(keys: [key])]))
        }
        XCTAssertNoThrow(try file("<svg><path d='M0 0h4'/></svg>"))
        XCTAssertNoThrow(try file("<svg xmlns='http://www.w3.org/2000/svg'><defs><path id='p'/></defs><use href='#p'/></svg>"))
        XCTAssertNoThrow(try file("<svg xmlns:xlink='http://www.w3.org/1999/xlink'><use xlink:href='#p'/></svg>"))
        for svg in ["<svg>", "<svg/><svg/>", "<html/>", "<svg xmlns='urn:other'/>", "<svg><style/></svg>", "<svg><foreignObject/></svg>",
                    "<svg><use href='other.svg#p'/></svg>", "<!DOCTYPE svg><svg/>", "<?xml-stylesheet href='other.css'?><svg/>"] {
            XCTAssertThrowsError(try file(svg), svg)
        }
    }

    func testAdjacentDecimalEdgesUseTheFileValues() throws {
        XCTAssertNoThrow(try KeyboardLayoutFile(data: setData([gameSlot])))
        var keys = gameKeys
        keys[2]["rect"] = [1.299999999, 0, 1.3, 1]
        XCTAssertThrowsError(try KeyboardLayoutFile(data: setData([gameSlot(keys: keys)])))
    }

    func testFilesCanOfferJIKAAsAnAlternateWithoutMakingItTheOwnerOfJSON() throws {
        let type = try XCTUnwrap(UTType(mimeType: "application/vnd.jika.keyboard+json"))
        XCTAssertEqual(type, .jikaKeyboardLayout)
        XCTAssertTrue(type.conforms(to: .json))
        let types = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "CFBundleDocumentTypes") as? [[String: Any]])
        let handlers = types.filter { ($0["LSItemContentTypes"] as? [String])?.contains(UTType.json.identifier) == true }
        XCTAssertEqual(handlers.count, 1)
        XCTAssertEqual(handlers.first?["LSHandlerRank"] as? String, "Alternate")
        XCTAssertTrue(types.contains { ($0["LSItemContentTypes"] as? [String])?.contains(type.identifier) == true })
        XCTAssertTrue(KeyboardLayoutLibrary.accepts(URL(fileURLWithPath: "/tmp/my.layout.JIKAKEY.JSON")))
        for name in ["keys.json", "keys.jikakey", ".jikakey.json", "keys.jikakey.json.bak"] {
            XCTAssertFalse(KeyboardLayoutLibrary.accepts(URL(fileURLWithPath: "/tmp/" + name)))
        }
        XCTAssertFalse(KeyboardLayoutLibrary.accepts(try XCTUnwrap(URL(string: "https://example.com/keys.jikakey.json"))))
    }

    func testFileChoicesSurviveRelaunchAndDeletingClearsOnlyAffectedDefaults() async throws {
        let suite = UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        defer { prefs.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: temporary) }
        let directory = temporary.appendingPathComponent("library")
        let url = temporary.appendingPathComponent("layout.JIKAKEY.JSON")
        let source = try setData([gameSlot])
        try source.write(to: url)
        let store = KeyboardLayoutLibrary(directory: directory, preferences: prefs)
        let plainJSON = temporary.appendingPathComponent("layout.json")
        try source.write(to: plainJSON)
        do {
            _ = try await store.importFile(at: plainJSON)
            XCTFail("Generic JSON imported")
        } catch KeyboardLayoutError.invalid(let suffix) {
            XCTAssertEqual(suffix, ".jikakey.json")
        }
        XCTAssertTrue(store.files.isEmpty)
        XCTAssertNil(store.defaultChoice(for: .terminal))
        let file = try await store.importFile(at: url)
        let duplicate = try await store.importFile(at: url)
        XCTAssertEqual(file.id, duplicate.id)
        let game = try XCTUnwrap(store.choice(fileID: file.id))
        XCTAssertEqual(store.choices, [game])
        XCTAssertTrue(store.contains(game))
        XCTAssertEqual(store.title(for: game), file.name)
        store.setDefault(game, for: .terminal)
        let other = KeyboardLayoutChoice(fileID: try store.add(setData([gameSlot], name: "Other")).id)
        store.setDefault(other, for: .screen)
        let session = KeyboardLayoutSession(.screen)
        session.selection = .imported(game)
        let revision = try setData([gameSlot(keys: gameKeys, height: 31)])
        let changedURL = temporary.appendingPathComponent("renamed.jikakey.json")
        try revision.write(to: changedURL)
        let revised = try await store.importFile(at: changedURL)
        XCTAssertEqual(revised.id, file.id)
        XCTAssertNotEqual(revised.revision, file.revision)
        XCTAssertEqual(session.effectiveChoice(in: store), game)
        XCTAssertEqual(store.defaultChoice(for: .terminal), game)
        XCTAssertEqual(store.defaultChoice(for: .screen), other)
        XCTAssertEqual(Set(store.choices), Set([game, other]))
        let unregistered = KeyboardLayoutChoice(fileID: UUID())
        XCTAssertFalse(store.contains(unregistered))
        XCTAssertNil(store.choice(fileID: unregistered.fileID))
        store.setDefault(unregistered, for: .terminal)
        XCTAssertEqual(store.defaultChoice(for: .terminal), game)
        try FileManager.default.removeItem(at: url)
        let restored = KeyboardLayoutLibrary(directory: directory, preferences: prefs)
        XCTAssertEqual(restored.defaultChoice(for: .terminal), game)
        XCTAssertEqual(restored.defaultChoice(for: .screen), other)
        let definition = try XCTUnwrap(restored.payload(for: game))
        XCTAssertEqual(definition as NSDictionary, try JSONSerialization.jsonObject(with: revision) as? NSDictionary)
        try restored.remove(file.id)
        XCTAssertNil(restored.payload(for: game))
        XCTAssertNil(restored.defaultChoice(for: .terminal))
        XCTAssertEqual(restored.defaultChoice(for: .screen), other)
        let reopened = KeyboardLayoutLibrary(directory: directory, preferences: prefs)
        XCTAssertEqual(reopened.choices, [other])
        XCTAssertNil(reopened.defaultChoice(for: .terminal))
        XCTAssertEqual(reopened.defaultChoice(for: .screen), other)
        reopened.setDefault(nil, for: .screen)
        XCTAssertNil(KeyboardLayoutLibrary(directory: directory, preferences: prefs).defaultChoice(for: .screen))
    }

    func testInvalidDataLeavesAnExistingLibraryAndDefaultIntact() throws {
        let suite = UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { prefs.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
        let store = KeyboardLayoutLibrary(directory: directory, preferences: prefs)
        let file = try store.add(setData([gameSlot]))
        let game = try XCTUnwrap(store.choice(fileID: file.id))
        store.setDefault(game, for: .screen)
        let source: [String: Any] = ["id": "one", "label": "X", "rect": [0, 0, 1, 1], "tap": ["key": "KeyX"]]
        var invalidKeys = [[String: Any]]()
        for patch: [String: Any] in [
            ["rect": [0, 0, 3, 1]], ["rect": [-1, 0, 1, 1]], ["rect": [0, 0, 1, 0]], ["rect": [true, 0, 1, 1]],
            ["rect": [0, 0, 1]], ["press": ["key": "KeyX"]], ["tap": ["key": "NotAPhysicalKey"]],
            ["tap": ["key": "KeyA", "modifiers": ["option", "option"]]], ["tap": ["text": "a", "app": "hideKeyboard"]],
            ["tap": ["script": "custom()"]], ["flick": ["north": ["text": "a"]]], ["unknown": 1]
        ] {
            invalidKeys.append(source.merging(patch) { _, new in new })
        }
        invalidKeys.append(["id": "one", "label": "L", "rect": [0, 0, 1, 1], "press": ["mouse": "third"]])
        invalidKeys.append(["id": "one", "label": "L", "rect": [0, 0, 1, 1], "press": ["key": "KeyA"], "flick": [:]])
        for key in invalidKeys {
            XCTAssertThrowsError(try store.add(setData([gameSlot(keys: [key])])), "\(key)")
        }
        var second = source
        second["id"] = "two"
        XCTAssertThrowsError(try store.add(setData([gameSlot(keys: [source, second])])))
        XCTAssertThrowsError(try store.add(setData([gameSlot(keys: [source, source.merging(["rect": [1, 0, 1, 1]]) { _, new in new }])])))
        XCTAssertThrowsError(try store.add(Data(repeating: 0, count: KeyboardLayoutFile.maximumBytes + 1)))
        XCTAssertEqual(store.files.map(\.id), [file.id])
        XCTAssertEqual(store.defaultChoice(for: .screen), game)
        XCTAssertEqual(store.file(for: game)?.revision, file.revision)
    }

    func testSharedFolderImportUsesTheBoundedDownloadAndReleasesItsTemporaryCopy() async throws {
        let suite = UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { prefs.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
        let store = KeyboardLayoutLibrary(directory: directory, preferences: prefs)
        let bytes = try setData([gameSlot])
        let file = FileTransferEntry(name: "Custom.jikakey.json", isDirectory: false, size: Int64(bytes.count))
        let limit = Int64(KeyboardLayoutFile.maximumBytes)
        var downloaded: URL?
        let layout = try await file.importKeyboardLayout(into: store) { url, maximumSize in
            XCTAssertEqual(url.lastPathComponent, file.name)
            XCTAssertEqual(maximumSize, limit)
            downloaded = url
            try bytes.write(to: url)
        }
        XCTAssertEqual(store.files.map(\.id), [layout.id])
        XCTAssertEqual(store.choices, [KeyboardLayoutChoice(fileID: layout.id)])
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(downloaded).path))
        for ineligible in [
            FileTransferEntry(name: "File.json", isDirectory: false, size: 30),
            FileTransferEntry(name: "Folder.jikakey.json", isDirectory: true, size: 0),
            FileTransferEntry(name: "../escape.jikakey.json", isDirectory: false, size: 5),
            FileTransferEntry(name: "Huge.jikakey.json", isDirectory: false, size: limit + 1)
        ] {
            do {
                _ = try await ineligible.importKeyboardLayout(into: store) { _, _ in XCTFail("Unexpected transfer") }
                XCTFail("Ineligible entry imported")
            } catch { }
        }
        do {
            _ = try await file.importKeyboardLayout(into: store) { url, _ in try Data("invalid".utf8).write(to: url) }
            XCTFail("Invalid layout imported")
        } catch is KeyboardLayoutError { }
        do {
            _ = try await file.importKeyboardLayout(into: store) { _, _ in throw CancellationError() }
            XCTFail("Cancelled download imported")
        } catch is CancellationError { }
        XCTAssertEqual(store.files.map(\.id), [layout.id])
    }
}
#endif
