import CryptoKit
import Foundation
import XCTest
@testable import JIKA

final class MacSharedFolderTests: XCTestCase {
    private let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var root: URL { base.appendingPathComponent("shared") }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: base) }

    private func worker(_ access: FileTransferAccess) throws -> MacSharedFolderWorker {
        try MacSharedFolderWorker(grant: MacSharedFolderGrant(url: root, access: access))
    }

    private func assertRejected(_ request: FileTransferRequest, by worker: MacSharedFolderWorker,
                                file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await worker.handle(request)
            XCTFail("Expected operation to fail", file: file, line: line)
        } catch {}
    }

    func testComponentValidationUsesFileSystemBytes() {
        let combiningMark = "\u{0301}"
        let separator = "/" + combiningMark
        XCTAssertEqual(separator.count, 1)
        XCTAssertTrue(separator.utf8.contains(UInt8(ascii: "/")))
        for name in [separator, "a/b", "", ".", "..", "a\0b"] {
            XCTAssertFalse(FileTransferSession.validComponent(name))
            XCTAssertFalse(MacSharedFolderWorker.validName(name))
        }
        for name in ["e" + combiningMark + ".txt", "写真.png"] {
            XCTAssertTrue(FileTransferSession.validComponent(name))
            XCTAssertTrue(MacSharedFolderWorker.validName(name))
        }
        XCTAssertFalse(MacSharedFolderWorker.validName(MacSharedFolderWorker.temporaryPrefix + combiningMark))
    }

    func testTerminalImagePathUsesLiteralSeparatorsAndApostrophes() {
        let combiningMark = "\u{0301}"
        let filename = "JIKA-" + UUID().uuidString + ".png"
        XCTAssertTrue(FileTransferSession.validTerminalImagePath("/" + combiningMark + "images/" + filename))
        XCTAssertFalse(FileTransferSession.validTerminalImagePath("/images//" + combiningMark + "/" + filename))
        let folder = "/images/a'" + combiningMark
        XCTAssertEqual(TerminalImagePath.shellArgument(folder + "/" + filename),
                       "'/images/a'\\''" + combiningMark + "/" + filename + "'")
    }

    func testListingAndReadingStayInsideSelectedDirectory() async throws {
        let secret = base.appendingPathComponent("outside")
        let file = root.appendingPathComponent("inside")
        try Data([9]).write(to: secret)
        try Data([1, 2]).write(to: file)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("alias"), withDestinationURL: secret)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("outsideDir"), withDestinationURL: base)
        let worker = try worker(.readOnly)
        guard case let .listing(entries, nil) = try await worker.handle(.list(path: [], offset: 0)) else { return XCTFail() }
        XCTAssertEqual(entries.map(\.name), ["inside"])
        // The browser shows when each item last changed, to the second.
        let written = try XCTUnwrap(try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
        let listed = try XCTUnwrap(entries.first?.modified)
        XCTAssertEqual(listed.timeIntervalSince1970, written.timeIntervalSince1970.rounded(.down), accuracy: 0.001)
        for path in [["..", "outside"], ["outsideDir", "outside"], ["alias"], ["../outside"], ["/etc/passwd"]] {
            await assertRejected(.openRead(path: path), by: worker)
        }
        await assertRejected(.openWrite(path: ["new"], size: 0), by: worker)
        guard case .opened(size: 2) = try await worker.handle(.openRead(path: ["inside"])),
              case let .chunk(data) = try await worker.handle(.read) else { return XCTFail() }
        XCTAssertEqual(data, Data([1, 2]))
        _ = try await worker.handle(.finish)
    }

    func testExplicitTmpSelectionPinsItsTarget() async throws {
        let alias = try MacSharedFolderGrant(url: URL(fileURLWithPath: "/tmp"), access: .readOnly)
        let target = try MacSharedFolderGrant(url: URL(fileURLWithPath: "/private/tmp"), access: .readOnly)
        XCTAssertEqual(alias.device, target.device)
        XCTAssertEqual(alias.inode, target.inode)
        XCTAssertEqual(alias.selectedPath, target.selectedPath)
        XCTAssertEqual(alias.name, "tmp")
        let filename = "JIKA-Share-Test-\(UUID())"
        let marker = URL(fileURLWithPath: "/private/tmp").appendingPathComponent(filename)
        try Data([7]).write(to: marker)
        defer { try? FileManager.default.removeItem(at: marker) }
        let worker = MacSharedFolderWorker(grant: alias)
        guard case .opened(size: 1) = try await worker.handle(.openRead(path: [filename])),
              case let .chunk(data) = try await worker.handle(.read) else { return XCTFail() }
        XCTAssertEqual(data, Data([7]))
        _ = try await worker.handle(.finish)
    }

    func testUploadIsAtomicAndNeverOverwritesARacingDestination() async throws {
        let worker = try worker(.readWrite)
        let target = root.appendingPathComponent("destination")
        _ = try await worker.handle(.openWrite(path: ["destination"], size: 2))
        _ = try await worker.handle(.write(Data([1, 2])))
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        try Data([9]).write(to: target)
        await assertRejected(.finish, by: worker)
        XCTAssertEqual(try Data(contentsOf: target), Data([9]))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["destination"])
        _ = try await worker.handle(.openWrite(path: ["new"], size: 2))
        _ = try await worker.handle(.write(Data([1, 2])))
        _ = try await worker.handle(.finish)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("new")), Data([1, 2]))
    }

    func testUploadOnVolumeWithoutExclusiveRenameNeverOverwrites() async throws {
        let worker = try worker(.readWrite)
        worker.renameExclusive = { _, _, _, _ in ENOTSUP }
        let target = root.appendingPathComponent("destination")
        _ = try await worker.handle(.openWrite(path: ["destination"], size: 2))
        _ = try await worker.handle(.write(Data([1, 2])))
        try Data([9]).write(to: target)
        do {
            _ = try await worker.handle(.finish)
            XCTFail("Expected the existing file to be kept")
        } catch {
            XCTAssertEqual(error.localizedDescription, L("files.name.exists"))
        }
        XCTAssertEqual(try Data(contentsOf: target), Data([9]))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["destination"])
        _ = try await worker.handle(.openWrite(path: ["new"], size: 2))
        _ = try await worker.handle(.write(Data([1, 2])))
        _ = try await worker.handle(.finish)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("new")), Data([1, 2]))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted(), ["destination", "new"])
    }

    func testUploadedFilesAreQuarantined() async throws {
        let worker = try worker(.readWrite)
        func quarantine(_ name: String) throws -> [String: Any]? {
            try root.appendingPathComponent(name).resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties
        }
        _ = try await worker.handle(.openWrite(path: ["tool.command"], size: 2))
        _ = try await worker.handle(.write(Data([1, 2])))
        _ = try await worker.handle(.finish)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("tool.command")), Data([1, 2]))
        XCTAssertNotNil(try quarantine("tool.command"))
        // The fallback for a volume without RENAME_EXCL publishes the same marked file.
        worker.renameExclusive = { _, _, _, _ in ENOTSUP }
        _ = try await worker.handle(.openWrite(path: ["empty.pkg"], size: 0))
        _ = try await worker.handle(.finish)
        XCTAssertNotNil(try quarantine("empty.pkg"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted(), ["empty.pkg", "tool.command"])
    }

    func testADeviceWithoutTheGatekeeperCheckUploadsUnmarkedFiles() async throws {
        let worker = try worker(.readWrite)
        func marked(_ name: String) throws -> Bool {
            try root.appendingPathComponent(name).resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil
        }
        _ = try await worker.handle(.openWrite(path: ["build.app.zip"], size: 2), gatekeeper: false)
        _ = try await worker.handle(.write(Data([1, 2])), gatekeeper: false)
        _ = try await worker.handle(.finish, gatekeeper: false)
        XCTAssertFalse(try marked("build.app.zip"))
        // The setting is read when each upload finishes.
        _ = try await worker.handle(.openWrite(path: ["next.command"], size: 1), gatekeeper: false)
        _ = try await worker.handle(.write(Data([1])), gatekeeper: false)
        _ = try await worker.handle(.finish, gatekeeper: true)
        XCTAssertTrue(try marked("next.command"))
    }

    @MainActor
    func testGatekeeperCheckIsOnUntilADeviceTurnsItOffAndAlwaysOnForAGuest() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "gatekeeper-\(UUID().uuidString)"))
        let first = UUID(), second = UUID()
        XCTAssertTrue(GatekeeperCheck.enabled(for: first, in: defaults))
        defaults.set(false, forKey: GatekeeperCheck.key(for: first))
        XCTAssertFalse(GatekeeperCheck.enabled(for: first, in: defaults))
        XCTAssertTrue(GatekeeperCheck.enabled(for: second, in: defaults), "Registering again starts with the check on")
        XCTAssertTrue(SessionModel(guestConnection: GuestConnectionModel()).checksPeerFilesWithGatekeeper)
        let keys = Curve25519.Signing.PrivateKey().rawRepresentation + Curve25519.KeyAgreement.PrivateKey().rawRepresentation
        let identity = try PairingIdentity(keyMaterial: keys, defaults: defaults, now: Date.init)
        XCTAssertTrue(SessionModel(role: .mac, identityProvider: { identity }, cloudPreferences: defaults).checksPeerFilesWithGatekeeper,
                      "Without a registered device on the other end, files are always checked")
    }

    func testExclusiveRenameFallbacksKeepExistingFilesAndCleanUp() throws {
        let unsupported: ExclusiveRename.Call = { _, _, _, _ in ENOTSUP }
        let source = base.appendingPathComponent("temporary"), target = root.appendingPathComponent("destination")
        func move(rename: ExclusiveRename.Call = unsupported, link: ExclusiveRename.Call = unsupported) -> Int32 {
            ExclusiveRename.move(AT_FDCWD, source.path, AT_FDCWD, target.path, rename: rename, link: link)
        }
        // Without hard links, an empty placeholder reserves the name.
        XCTAssertEqual(move(), ENOENT)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path), "A failed move must release the reserved name")
        try Data([1, 2]).write(to: source)
        try Data([9]).write(to: target)
        XCTAssertEqual(move(), EEXIST)
        XCTAssertEqual(move(link: ExclusiveRename.hardLink), EEXIST)
        XCTAssertEqual(try Data(contentsOf: target), Data([9]))
        XCTAssertEqual(try Data(contentsOf: source), Data([1, 2]))
        try FileManager.default.removeItem(at: target)
        XCTAssertEqual(move(rename: { _, _, _, _ in EIO }, link: { _, _, _, _ in XCTFail("Only ENOTSUP may fall back"); return 0 }), EIO)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        XCTAssertEqual(move(), 0)
        XCTAssertEqual(try Data(contentsOf: target), Data([1, 2]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
    }

    func testRemoteFailureTextCannotCarryControlOrFormatCharacters() {
        let hostile = FileTransferSession.remoteReason("\u{1b}]52;c;QQ==\u{07}\u{1b}[2J\nx\u{9b}2J\u{202e}\u{2028}")
        XCTAssertEqual(hostile, "\u{fffd}]52;c;QQ==\u{fffd}\u{fffd}[2J\u{fffd}x\u{fffd}2J\u{fffd}\u{fffd}")
        XCTAssertFalse(hostile.unicodeScalars.contains { $0.value < 0x20 || (0x7f...0x9f).contains($0.value) })
        let message = "ファイルを読み書きできません。アクセス権と空き容量を確認してください。"
        XCTAssertEqual(FileTransferSession.remoteReason(message), message)
        XCTAssertEqual(FileTransferSession.remoteReason(String(repeating: "あ", count: 600)).count, 512)
    }

    func testCanceledAndRevokedUploadsDoNotPublishPartialFiles() async throws {
        let worker = try worker(.readWrite)
        _ = try await worker.handle(.openWrite(path: ["new"], size: 3))
        _ = try await worker.handle(.write(Data([1])))
        _ = try await worker.handle(.cancel)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
        _ = try await worker.handle(.openWrite(path: ["new"], size: 0))
        worker.invalidate()
        await assertRejected(.finish, by: worker)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    func testTerminalImagePathIsReturnedOnlyForCompletedImage() async throws {
        let worker = try MacSharedFolderWorker(terminalImageDirectory: root)
        let bytes = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGNg+M8AAAICAQB7CYF4AAAAAElFTkSuQmCC"))
        let extraPayload = bytes + Data("trailing data".utf8) + bytes.suffix(12)
        _ = try await worker.handle(.openTerminalImage(size: Int64(extraPayload.count)))
        _ = try await worker.handle(.write(extraPayload))
        await assertRejected(.finish, by: worker)
        _ = try await worker.handle(.openTerminalImage(size: Int64(bytes.count)))
        _ = try await worker.handle(.write(bytes))
        guard case .savedTerminalImage(let path) = try await worker.handle(.finish) else { return XCTFail() }
        XCTAssertTrue(FileTransferSession.validTerminalImagePath(path))
        let imageURL = URL(fileURLWithPath: path)
        XCTAssertEqual(imageURL.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath().path,
                       root.standardizedFileURL.resolvingSymlinksInPath().path)
        XCTAssertEqual(try Data(contentsOf: imageURL), bytes)
        XCTAssertNil(try imageURL.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties,
                     "A pasted terminal image must stay readable by tools without a Gatekeeper mark")
        await assertRejected(.list(path: [], offset: 0), by: worker)
        await assertRejected(.openRead(path: [imageURL.lastPathComponent]), by: worker)
        await assertRejected(.openWrite(path: ["normal.png"], size: 0), by: worker)
        let files = try self.worker(.readWrite)
        await assertRejected(.openTerminalImage(size: Int64(bytes.count)), by: files)
        _ = try await files.handle(.openWrite(path: ["normal.png"], size: 0))
        guard case .ok = try await files.handle(.finish) else { return XCTFail("Regular uploads must not disclose filesystem paths") }
    }

    func testImageFailuresCleanUpAndLegacyGrantWorks() async throws {
        let readOnly = try worker(.readOnly)
        await assertRejected(.openTerminalImage(size: 8), by: readOnly)
        let worker = try MacSharedFolderWorker(terminalImageDirectory: root)
        await assertRejected(.openTerminalImage(size: Int64(FileTransferSession.maximumTerminalImageBytes) + 1), by: worker)
        _ = try await worker.handle(.openTerminalImage(size: 10))
        _ = try await worker.handle(.write(Data([137])))
        await assertRejected(.finish, by: worker)
        let fake = FileTransferSession.pngSignature + Data("not an image".utf8)
        _ = try await worker.handle(.openTerminalImage(size: Int64(fake.count)))
        _ = try await worker.handle(.write(fake))
        await assertRejected(.finish, by: worker)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
        let token = UUID()
        let oldPermission = #"{"permission":{"grant":"\#(token.uuidString)","access":"readWrite","name":"Shared","terminalImages":true}}"#
        guard case let .permission(decoded, .readWrite, "Shared", nil, nil, nil, nil) =
                try JSONDecoder().decode(FileTransferFrame.self, from: Data(oldPermission.utf8))
        else { return XCTFail("Older Macs still support regular files") }
        XCTAssertEqual(decoded, token)
    }

    func testOlderViewerDecodesTheFirstSharedFolder() throws {
        enum LegacyFrame: Codable {
            case permission(grant: UUID, access: FileTransferAccess, name: String, terminalImageGrant: UUID?, terminalPathRoots: [String]?)
        }
        let token = UUID()
        let root = "/Users/me/Shared"
        let frame = FileTransferFrame.permission(grant: token, access: .readOnly, name: "Shared", terminalPathRoots: [root],
            additionalFolders: [SharedFileRoot(grant: UUID(), name: "tmp", terminalPaths: ["/private/tmp", "/tmp"])],
            terminalHome: "/Users/me")
        let data = try JSONEncoder().encode(frame)
        guard case let .permission(grant, .readOnly, "Shared", nil, paths) = try JSONDecoder().decode(LegacyFrame.self, from: data)
        else { return XCTFail("The first shared folder must work with an older viewer") }
        XCTAssertEqual(grant, token)
        XCTAssertEqual(paths, [root])
    }

    func testPaginationIncludesEachEntryOnce() async throws {
        for index in 0..<137 {
            try Data().write(to: root.appendingPathComponent("file-\(index)"))
        }
        let worker = try worker(.readOnly)
        var names: [String] = []
        var offset: Int? = 0
        while let current = offset {
            guard case let .listing(entries, next) = try await worker.handle(.list(path: [], offset: current)) else { return XCTFail() }
            names += entries.map(\.name)
            offset = next
        }
        XCTAssertEqual(names.count, 137)
        XCTAssertEqual(Set(names).count, 137)
    }
}
