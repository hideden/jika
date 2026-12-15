#if os(iOS)
import Foundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import XCTest
@testable import JIKA

@MainActor
final class RemotePasteHistoryTests: XCTestCase {
    private func pasteKey(in view: UIView) -> RemotePasteKeyView? {
        if let key = view as? RemotePasteKeyView { return key }
        return view.subviews.lazy.compactMap { self.pasteKey(in: $0) }.first
    }

    private func switchControl(in view: UIView) -> UISwitch? {
        if let control = view as? UISwitch { return control }
        return view.subviews.lazy.compactMap { self.switchControl(in: $0) }.first
    }

    func testTerminalPasteKeyConvertsClipboardImageToPNGWithoutPastingAlternateTextOrSavingHistory() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let history = RemotePasteHistory(fileURL: file)
        let expectedSize = CGSize(width: 11, height: 7)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: expectedSize, format: format).image { renderer in
            UIColor.systemBlue.setFill()
            renderer.fill(CGRect(origin: .zero, size: expectedSize))
        }
        let jpeg = try XCTUnwrap(image.jpegData(compressionQuality: 0.9))
        let provider = NSItemProvider(item: jpeg as NSData, typeIdentifier: UTType.jpeg.identifier)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let received = expectation(description: "Explicit paste delivered a PNG")
        var imageResult: Result<Data, Error>?
        let button = RemotePasteKey(width: 44, id: "test.image", history: history, onPasteImage: { result in
            imageResult = result
            received.fulfill()
        }) { text in
            XCTFail("Clipboard image delivered as terminal text: \(text)")
            return false
        }
        let host = UIHostingController(rootView: button)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; previous?.makeKey() }
        host.view.layoutIfNeeded()
        let target = try XCTUnwrap(pasteKey(in: host.view))
        XCTAssertEqual(target.canPaste([provider]), true)
        target.readClipboard = { [NSItemProvider(object: "alternate text" as NSString), provider] }
        target.control.sendActions(for: .touchUpInside)
        await fulfillment(of: [received], timeout: 4)
        let png = try XCTUnwrap(imageResult).get()
        XCTAssertEqual(Array(png.prefix(8)), [137, 80, 78, 71, 13, 10, 26, 10])
        XCTAssertEqual(UIImage(data: png)?.size, expectedSize)
        XCTAssertTrue(history.entries.isEmpty)
    }

    func testUnreadableImageReportsErrorInsteadOfSendingItsTextAlternative() async {
        let badImage = NSItemProvider(item: Data([3, 2, 1]) as NSData, typeIdentifier: UTType.png.identifier)
        let completed = expectation(description: "Invalid image reported to terminal")
        loadRemotePaste(from: [badImage, NSItemProvider(object: "alt" as NSString)], onPasteImage: { result in
            if case .success = result { XCTFail("Invalid content must never reach the uploader") }
            completed.fulfill()
        }) { _ in XCTFail("Did not request a text paste") }
        await fulfillment(of: [completed], timeout: 3)
    }

    func testUnavailablePasteReportsEmptyAndUnsupportedContentWithoutSending() async {
        let unavailable = expectation(description: "No supported content on the clipboard")
        unavailable.expectedFulfillmentCount = 3
        for providers in [[], [NSItemProvider(object: UIImage())], [NSItemProvider(object: "" as NSString)]] {
            loadRemotePaste(from: providers, onPasteImage: nil, onUnavailable: {
                unavailable.fulfill()
            }) { _ in XCTFail("An unavailable paste must not send text") }
        }
        await fulfillment(of: [unavailable], timeout: 3)
    }

    func testSystemClipboardImageRetainsMarkupPixels() async throws {
        let clipboard = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: clipboard.name) }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        clipboard.image = UIGraphicsImageRenderer(size: CGSize(width: 24, height: 24), format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 24, height: 24))
            UIColor.red.setStroke()
            let annotation = UIBezierPath(ovalIn: CGRect(x: 4, y: 4, width: 16, height: 16))
            annotation.lineWidth = 3
            annotation.stroke()
        }
        XCTAssertTrue(clipboard.hasImages)
        var pasted: Result<Data, Error>?
        let ready = expectation(description: "System-provided clipboard image converted")
        loadRemotePaste(from: clipboard.itemProviders, onPasteImage: {
            pasted = $0
            ready.fulfill()
        }) { _ in XCTFail("Expected a clipboard image") }
        await fulfillment(of: [ready], timeout: 4)
        let annotated = try XCTUnwrap(UIImage(data: try XCTUnwrap(pasted).get())?.cgImage)
        var rgba = [UInt8](repeating: 0, count: 24 * 24 * 4)
        try rgba.withUnsafeMutableBytes { bytes in
            let context = try XCTUnwrap(CGContext(data: bytes.baseAddress, width: 24, height: 24, bitsPerComponent: 8,
                                                   bytesPerRow: 24 * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                   bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(annotated, in: CGRect(x: 0, y: 0, width: 24, height: 24))
        }
        let mark = (12 * 24 + 4) * 4
        XCTAssertGreaterThan(rgba[mark], 240)
        XCTAssertLessThan(rgba[mark + 1], 16)
        XCTAssertLessThan(rgba[mark + 2], 16)
        let center = (12 * 24 + 12) * 4
        XCTAssertEqual(Array(rgba[center..<(center + 4)]), [255, 255, 255, 255])
    }

    func testPasteKeyReadsCurrentClipboardOnlyForEnabledTapsInWindow() async throws {
        let board = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: board.name) }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let key = RemotePasteKeyView(frame: CGRect(x: 0, y: 0, width: 28, height: 42))
        let first = expectation(description: "Initial clipboard value")
        let second = expectation(description: "Updated clipboard value")
        var reads = 0
        var delivered = [String]()
        key.readClipboard = { reads += 1; return board.itemProviders }
        key.pasteText = { text in
            delivered.append(text)
            if delivered.count == 1 { first.fulfill() } else { second.fulfill() }
        }
        window.addSubview(key)
        key.setEnabled(false)
        board.string = "disabled"
        key.control.sendActions(for: .touchUpInside)
        XCTAssertEqual(reads, 0)

        key.setEnabled(true)
        board.string = "first"
        key.control.sendActions(for: .touchUpInside)
        await fulfillment(of: [first], timeout: 3)
        board.string = "次のコピー"
        key.control.sendActions(for: .touchUpInside)
        await fulfillment(of: [second], timeout: 3)
        key.removeFromSuperview()
        key.control.sendActions(for: .touchUpInside)
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(delivered, ["first", "次のコピー"])
    }

    func testCompactPasteKeyShowsIconAndRecordsOnlySuccessfulDelivery() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("paste-history")
        let store = RemotePasteHistory(fileURL: file)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        var delivered = [String]()
        let accepted = expectation(description: "User-initiated paste reached the destination")
        let button = RemotePasteKey(width: 28, height: 42, id: "test.paste", history: store) { text in
            delivered.append(text)
            accepted.fulfill()
            return true
        }
        let host = UIHostingController(rootView: button.environment(\.colorScheme, .dark))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; previous?.makeKey() }
        host.view.layoutIfNeeded()
        let key = try XCTUnwrap(pasteKey(in: host.view))
        XCTAssertEqual(key.bounds.width, 28, accuracy: 0.1)
        XCTAssertEqual(key.bounds.height, 42, accuracy: 0.1)
        let snapshot = UIGraphicsImageRenderer(size: key.bounds.size).image { context in
            let frame = key.convert(key.bounds, to: host.view)
            context.cgContext.translateBy(x: -frame.minX, y: -frame.minY)
            host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
        }
        try assertKeyboardInk(in: snapshot, regions: ["compact paste icon": CGRect(x: 5, y: 11, width: 18, height: 20)])
        let historyIcon = try XCTUnwrap(key.subviews.compactMap { $0 as? UIImageView }.first)
        let icon = historyIcon.frame
        XCTAssertNotNil(historyIcon.image)
        XCTAssertFalse(historyIcon.isHidden)
        XCTAssertFalse(historyIcon.isAccessibilityElement)
        XCTAssertFalse(historyIcon.isUserInteractionEnabled)
        XCTAssertFalse(icon.isEmpty)
        XCTAssertTrue(key.bounds.contains(icon))
        XCTAssertLessThan(icon.maxX, key.bounds.midX)
        XCTAssertGreaterThan(icon.minY, key.bounds.midY)
        let hit = key.hitTest(CGPoint(x: icon.midX, y: icon.midY), with: nil)
        let control = key.control
        XCTAssertTrue(hit === control)
        XCTAssertEqual(control.accessibilityLabel, L("action.paste"))
        XCTAssertEqual(control.accessibilityHint, L("paste.history.hold"))
        XCTAssertTrue(control.transform.isIdentity)
        XCTAssertFalse(control.isHidden)
        let hold = try XCTUnwrap(control.gestureRecognizers?.compactMap { $0 as? UILongPressGestureRecognizer }.first)
        XCTAssertTrue(hold.cancelsTouchesInView)
        let tapArea = control.convert(control.bounds, to: key)
        XCTAssertEqual(tapArea.width, key.bounds.width, accuracy: 0.1)
        XCTAssertEqual(tapArea.height, key.bounds.height, accuracy: 0.1)
        var reads = 0
        var providers = [NSItemProvider]()
        key.readClipboard = { reads += 1; return providers }
        control.sendActions(for: .touchDown)
        control.sendActions(for: .touchCancel)
        XCTAssertEqual(reads, 0)
        control.sendActions(for: .touchUpInside)
        XCTAssertEqual(reads, 1)
        let image = NSItemProvider(object: UIImage())
        XCTAssertFalse(key.canPaste([image]))
        providers = [image]
        control.sendActions(for: .touchUpInside)
        let text = "東京\r\n次へ"
        let provider = NSItemProvider(object: text as NSString)
        XCTAssertTrue(key.canPaste([provider]))
        providers = [image, provider]
        control.sendActions(for: .touchUpInside)
        await fulfillment(of: [accepted], timeout: 3)
        XCTAssertEqual(reads, 3)
        XCTAssertEqual(delivered, [text])
        XCTAssertEqual(store.entries.map(\.text), [text])
        XCTAssertEqual(RemotePasteHistory(fileURL: file).entries.map(\.text), [text])
        let deadline = ContinuousClock.now + .seconds(2)
        while control.accessibilityCustomActions?.isEmpty != false && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let historyAction = try XCTUnwrap(control.accessibilityCustomActions?.first)
        XCTAssertEqual(historyAction.name, L("paste.history.title"))
        XCTAssertEqual(historyAction.actionHandler?(historyAction), true)
        while host.presentedViewController == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let popover = try XCTUnwrap(host.presentedViewController)
        // Check actual presentation sizes as the height of the list changes.
        func waitForHeight(_ range: ClosedRange<CGFloat>) async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            while !range.contains(popover.preferredContentSize.height) && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertTrue(range.contains(popover.preferredContentSize.height), "\(popover.preferredContentSize)")
        }
        // Header, storage note, clear button and one row.
        try await waitForHeight(72...190)
        for line in 1...12 {
            store.record("日本語の長いテキストを貼り付けるときの表示を確認 \(line)")
        }
        try await waitForHeight(240...340)
        XCTAssertFalse(control.isEnabled)
        control.sendActions(for: .touchUpInside)
        XCTAssertEqual(reads, 3, "Opening history must not read the clipboard")
        XCTAssertEqual(delivered, [text], "Opening history must not paste again")
    }

    func testHistoryRequestsMoreLandscapeWidthAtAccessibilityTextSizes() {
        let history = RemotePasteHistory(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let panel = ViewerMenuPanel(layout: .pasteHistory, closeID: "test.close", close: {}) {
            RemotePasteHistoryList(history: history) { _ in }
        }
        let landscape = CGSize(width: 874, height: 402)
        func preferredWidth(_ size: DynamicTypeSize) -> CGFloat {
            let host = UIHostingController(rootView: panel
                .fixedSize(horizontal: true, vertical: false)
                .dynamicTypeSize(size))
            return host.sizeThatFits(in: landscape).width
        }
        XCTAssertEqual(preferredWidth(.large), 320, accuracy: 1)
        XCTAssertGreaterThan(preferredWidth(.accessibility5), landscape.width / 2)
    }

    func testFreshPasteAndReplayPreserveOriginalTextAndOrderAcrossLaunches() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("paste-history")
        let store = RemotePasteHistory(fileURL: file)
        let first = "  echo 日本語\r\n\t二行目  "
        let second = String(repeating: "👩🏽‍💻", count: 26)
        var sent = [String]()
        func accept(_ text: String) -> Bool { sent.append(text); return true }

        XCTAssertFalse(store.send("", recording: true, using: accept))
        XCTAssertFalse(store.send("declined", recording: true) { _ in false })
        XCTAssertTrue(store.send(first, recording: true, using: accept))
        XCTAssertTrue(store.send(second, recording: true, using: accept))
        let entries = store.entries
        XCTAssertEqual(entries.map(\.text), [second, first])
        XCTAssertFalse(try XCTUnwrap(entries.last).preview.contains("\n"))
        XCTAssertEqual(try XCTUnwrap(entries.first).preview, String(second.prefix(24)) + "…")

        XCTAssertTrue(store.send(first, recording: false, using: accept))
        XCTAssertEqual(store.entries.map(\.id), entries.map(\.id))
        XCTAssertEqual(sent, [first, second, first])
        XCTAssertEqual(RemotePasteHistory(fileURL: file).entries.map(\.text), [second, first])

        XCTAssertTrue(store.send(first, recording: true, using: accept))
        XCTAssertEqual(store.entries.map(\.text), [first, second])
        XCTAssertEqual(RemotePasteHistory(fileURL: file).entries.map(\.text), [first, second])
    }

    func testClearRemovesQueuedHistoryAcrossLaunchesAndAllowsNewEntries() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let store = RemotePasteHistory(fileURL: file)
        let list = RemotePasteHistoryList(history: store) { _ in XCTFail("Clearing must not paste an entry") }
        store.record("First entry")
        let populated = try await renderedRows(list, height: 160, named: "Paste history with clear button")
        try assertOrder(["only on this device", "Clear History", "First entry"], in: populated)

        store.record("Second entry")
        try store.clear()
        XCTAssertTrue(store.entries.isEmpty)
        XCTAssertTrue(RemotePasteHistory(fileURL: file).entries.isEmpty)
        let empty = try await renderedRows(list, height: 160, named: "Cleared paste history")
        XCTAssertTrue(empty.contains { $0.localizedCaseInsensitiveContains("No paste history") }, empty.description)
        XCTAssertFalse(empty.contains { $0.localizedCaseInsensitiveContains("Clear History") }, empty.description)

        try store.clear()
        store.record("New entry")
        XCTAssertEqual(RemotePasteHistory(fileURL: file).entries.map(\.text), ["New entry"])
    }

    func testLocalHistoryKeepsTheLatestTwentyClipboardSends() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("paste-history")
        let store = RemotePasteHistory(fileURL: file)
        for index in 0...20 { store.record(String(index)) }
        let expected = (1...20).reversed().map(String.init)
        XCTAssertEqual(store.entries.map(\.text), expected)
        XCTAssertEqual(RemotePasteHistory(fileURL: file).entries.map(\.text), expected)
    }

    func testRemovingOneEntryKeepsTheOthersAcrossLaunches() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("paste-history")
        let store = RemotePasteHistory(fileURL: file)
        for text in ["first", "second", "third"] { store.record(text) }
        let second = try XCTUnwrap(store.entries.first { $0.text == "second" })

        try store.remove(second.id)
        XCTAssertEqual(store.entries.map(\.text), ["third", "first"])
        XCTAssertEqual(RemotePasteHistory(fileURL: file).entries.map(\.text), ["third", "first"])
        try store.remove(second.id)
        try store.remove(UUID())
        XCTAssertEqual(store.entries.map(\.text), ["third", "first"])

        for entry in store.entries { try store.remove(entry.id) }
        XCTAssertTrue(store.entries.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertTrue(RemotePasteHistory(fileURL: file).entries.isEmpty)
        store.record("new")
        XCTAssertEqual(RemotePasteHistory(fileURL: file).entries.map(\.text), ["new"])
    }

    func testTurningSavingOffDeletesHistoryAndStopsRecordingAcrossLaunches() throws {
        let suite = "JIKA.PasteHistorySaving." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let file = directory.appendingPathComponent("paste-history")
        let store = RemotePasteHistory(fileURL: file, preferences: defaults)
        XCTAssertTrue(store.isRecordingEnabled)
        XCTAssertTrue(store.send("kept until saving is turned off", recording: true) { _ in true })
        XCTAssertEqual(RemotePasteHistory(fileURL: file, preferences: defaults).entries.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))

        try store.setRecordingEnabled(false)
        XCTAssertFalse(store.isRecordingEnabled)
        XCTAssertTrue(store.entries.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        var sent = [String]()
        XCTAssertTrue(store.send("sent without a record", recording: true) { text in
            sent.append(text)
            return true
        })
        store.record("not kept either")
        XCTAssertEqual(sent, ["sent without a record"])
        XCTAssertTrue(store.entries.isEmpty)

        let relaunched = RemotePasteHistory(fileURL: file, preferences: defaults)
        XCTAssertFalse(relaunched.isRecordingEnabled)
        XCTAssertTrue(relaunched.entries.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))

        try relaunched.setRecordingEnabled(true)
        XCTAssertTrue(relaunched.send("kept again", recording: true) { _ in true })
        let restored = RemotePasteHistory(fileURL: file, preferences: defaults)
        XCTAssertTrue(restored.isRecordingEnabled)
        XCTAssertEqual(restored.entries.map(\.text), ["kept again"])
    }

    func testSavingStaysOnAndEntriesStayWhenTheFileCannotBeChanged() throws {
        let suite = "JIKA.PasteHistorySaving." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let file = directory.appendingPathComponent("paste-history")
        let store = RemotePasteHistory(fileURL: file, preferences: defaults)
        store.record("older")
        store.record("newer")
        let newest = try XCTUnwrap(store.entries.first)
        // Opening the file again waits for the queued write.
        XCTAssertEqual(RemotePasteHistory(fileURL: file, preferences: defaults).entries.count, 2)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path) }

        XCTAssertThrowsError(try store.setRecordingEnabled(false))
        XCTAssertThrowsError(try store.remove(newest.id))
        XCTAssertTrue(store.isRecordingEnabled)
        XCTAssertEqual(store.entries.map(\.text), ["newer", "older"])
        let relaunched = RemotePasteHistory(fileURL: file, preferences: defaults)
        XCTAssertTrue(relaunched.isRecordingEnabled)
        XCTAssertEqual(relaunched.entries.map(\.text), ["newer", "older"])
    }

    func testPastesOverSixtyFourKilobytesAreSentButNotKept() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("paste-history")
        let store = RemotePasteHistory(fileURL: file)
        let limit = RemotePasteHistory.maximumEntryBytes
        XCTAssertEqual(limit, 64 * 1024)
        let atLimit = String(repeating: "a", count: limit)
        // The limit counts UTF-8 bytes: each of these characters takes three.
        let wide = String(repeating: "あ", count: limit / 3 + 1)
        XCTAssertLessThan(wide.count, limit)
        var sent = [Int]()
        func accept(_ text: String) -> Bool { sent.append(text.utf8.count); return true }

        XCTAssertTrue(store.send(atLimit + "b", recording: true, using: accept))
        XCTAssertTrue(store.send(wide, recording: true, using: accept))
        XCTAssertTrue(store.entries.isEmpty)
        XCTAssertTrue(RemotePasteHistory(fileURL: file).entries.isEmpty)
        XCTAssertTrue(store.send(atLimit, recording: true, using: accept))
        XCTAssertEqual(sent, [limit + 1, wide.utf8.count, limit])
        XCTAssertEqual(store.entries.map(\.text.utf8.count), [limit])
        XCTAssertTrue(RemotePasteHistory(fileURL: file).entries.map(\.text) == [atLimit])
    }

    func testSettingsSwitchTurnsSavingOffAndDeletesTheHistory() async throws {
        let suite = "JIKA.PasteHistorySaving." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: file)
        }
        let store = RemotePasteHistory(fileURL: file, preferences: defaults)
        store.record("Saved entry")
        // Outside a form the section draws its header, row and footer in order.
        let section = VStack(alignment: .leading, spacing: 8) { PasteHistorySettingsSection(history: store) }
            .padding(16)
        let rows = try await renderedRows(section, height: 220, named: "Paste history setting") { view in
            let toggle = try XCTUnwrap(self.switchControl(in: view))
            XCTAssertTrue(toggle.isOn)
            toggle.setOn(false, animated: false)
            toggle.sendActions(for: .valueChanged)
            XCTAssertFalse(store.isRecordingEnabled)
            XCTAssertTrue(store.entries.isEmpty)
        }
        try assertOrder(["Save paste history", "When off"], in: rows)
        let relaunched = RemotePasteHistory(fileURL: file, preferences: defaults)
        XCTAssertFalse(relaunched.isRecordingEnabled)
        XCTAssertTrue(relaunched.entries.isEmpty)

        let list = RemotePasteHistoryList(history: store) { _ in XCTFail("Nothing to paste") }
        let off = try await renderedRows(list, height: 160, named: "Paste history while saving is off")
        XCTAssertTrue(off.contains { $0.localizedCaseInsensitiveContains("history is off") }, off.description)
        XCTAssertFalse(off.contains { $0.localizedCaseInsensitiveContains("No paste history") }, off.description)
    }

    func testUnicodeNormalizationPreservesDistinctBytesForReplay() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("paste-history")
        let store = RemotePasteHistory(fileURL: file)
        let composed = "\u{00E9}"
        let decomposed = "e\u{0301}"
        for text in [composed, decomposed] {
            XCTAssertTrue(store.send(text, recording: true) { _ in true })
        }
        let restored = RemotePasteHistory(fileURL: file)
        let expected = [Data(decomposed.utf8), Data(composed.utf8)]
        XCTAssertEqual(restored.entries.map { Data($0.text.utf8) }, expected)
        var replayed = [Data]()
        for entry in restored.entries {
            XCTAssertTrue(restored.send(entry.text, recording: false) { text in
                replayed.append(Data(text.utf8))
                return true
            })
        }
        XCTAssertEqual(replayed, expected)
        XCTAssertEqual(restored.entries.map { Data($0.text.utf8) }, expected)
    }
}
#endif
