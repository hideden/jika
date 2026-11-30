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
        for path in [["..", "outside"], ["outsideDir", "outside"], ["alias"], ["../outside"], ["/etc/passwd"]] {
            await assertRejected(.openRead(path: path), by: worker)
        }
        await assertRejected(.openWrite(path: ["new"], size: 0), by: worker)
        guard case .opened(size: 2) = try await worker.handle(.openRead(path: ["inside"])),
              case let .chunk(data) = try await worker.handle(.read) else { return XCTFail() }
        XCTAssertEqual(data, Data([1, 2]))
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
