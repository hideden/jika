import Foundation
import XCTest
@testable import JIKA

final class DebugLogTests: XCTestCase {
    func testNewestThousandLinesSurviveRolloverInOrderAndFreshStoreStartsEmpty() {
        let log = DebugLogStore()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        for i in 0..<1_025 {
            log.record("session.event index=\(i)", at: start.addingTimeInterval(Double(i)))
        }
        let entries = log.entries
        XCTAssertEqual(entries.count, 1_000)
        XCTAssertEqual(entries.map(\.id), entries.map(\.id).sorted())
        XCTAssertEqual(Set(entries.map(\.id)).count, entries.count)
        for (i, entry) in entries.enumerated() {
            XCTAssertTrue(entry.line.hasSuffix("session.event index=\(i + 25)"), entry.line)
        }
        let report = log.exportText()
        let exportedEvents = report.split(separator: "\n").map(String.init).filter { $0.contains("session.event ") }
        XCTAssertEqual(exportedEvents, entries.map(\.line))
        XCTAssertTrue(DebugLogStore().entries.isEmpty)
    }

    func testExportIncludesHostVersionBuildOSAndOnlySingleLineEvents() throws {
        let log = DebugLogStore()
        log.record("pairing.complete", at: Date(timeIntervalSince1970: 1_800_000_000))
        log.record("transport.failed\nspoofed event")
        log.record("transport.failed\rspoofed event")
        log.record("transport.failed\u{2028}spoofed event")
        let report = log.exportText()
        let version = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
        let build = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String)
        #if os(macOS)
        let platform = "macOS"
        #else
        let platform = "iOS"
        #endif
        XCTAssertTrue(report.hasPrefix("JIKA debug log\n"))
        XCTAssertTrue(report.contains("\(version) (build \(build))"))
        XCTAssertTrue(report.contains("OS: \(platform) \(ProcessInfo.processInfo.operatingSystemVersionString)"))
        XCTAssertEqual(log.entries.count, 1)
        XCTAssertTrue(report.contains("2027-01-15T08:00:00.000Z pairing.complete"))
        XCTAssertFalse(report.contains("spoofed event"))
    }

    func testExportDocumentCapturesTheCurrentUTF8ReportForSaving() throws {
        let log = DebugLogStore()
        log.record("test.event name=café")
        let report = log.exportText()
        let document = DebugLogDocument(text: report)
        log.record("test.event after-export")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let destination = directory.appendingPathComponent(document.filename)
        try document.data.write(to: destination, options: .atomic)
        let contents = try String(contentsOf: destination, encoding: .utf8)
        XCTAssertEqual(destination.pathExtension, "txt")
        XCTAssertEqual(contents, report)
        XCTAssertTrue(contents.contains("test.event name=café"))
        XCTAssertFalse(contents.contains("after-export"))
    }

    func testConnectionDetailsExportAsOneEntryWithIndentedLines() throws {
        let log = DebugLogStore()
        log.recordConnection("ice.offer.remote connection=test",
                             detail: "a=ice-pwd:example\r\na=candidate:1 1 udp 1 192.0.2.4 49153 typ host\r\n\u{1b}spoofed")
        XCTAssertEqual(log.entries.count, 1)
        let report = log.exportText()
        XCTAssertTrue(report.contains("ice.offer.remote connection=test\n  a=ice-pwd:example\n"))
        XCTAssertTrue(report.contains("\n  a=candidate:1 1 udp 1 192.0.2.4 49153 typ host\n  \\u{1b}spoofed\n"))
    }

    func testBackgroundAndForegroundProducersCanWriteWhileTakingSnapshots() {
        let log = DebugLogStore()
        DispatchQueue.concurrentPerform(iterations: 200) { i in
            log.record("transport.event sequence=\(i)")
            _ = log.entries
        }
        let entries = log.entries
        XCTAssertEqual(entries.count, 200)
        XCTAssertEqual(Set(entries.map(\.id)).count, entries.count)
        XCTAssertEqual(Set(entries.compactMap { Int($0.line.split(separator: "=").last ?? "") }), Set(0..<200))
    }

    @MainActor
    func testPushExportIncludesDeliveryAndDestinationIDsWithoutDeviceToken() throws {
        let log = DebugLogStore()
        let push = PushProgressStore(log: log)
        let token = String(repeating: "b7", count: 32)
        let destination = try XCTUnwrap(APNSGateway.diagnosticDestinationID(token: token, environment: "sandbox"))
        let delivery = UUID().uuidString
        let attempt = push.begin(.outgoing)
        push.recordDestination(token, for: attempt)
        push.recordDestination(destination, for: attempt)
        push.recordDeliveryID(delivery, for: attempt)
        push.recordDeliveryID(delivery + "\nspoofed", for: attempt)
        push.record(.failed(.sendOffer), for: attempt)
        let report = log.exportText()
        XCTAssertTrue(report.localizedCaseInsensitiveContains(destination))
        XCTAssertTrue(report.localizedCaseInsensitiveContains(delivery))
        XCTAssertTrue(report.localizedCaseInsensitiveContains(attempt.uuidString))
        XCTAssertFalse(report.localizedCaseInsensitiveContains(token))
        XCTAssertFalse(report.contains("spoofed"))
    }
}
