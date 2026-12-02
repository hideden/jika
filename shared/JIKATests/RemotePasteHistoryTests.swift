#if os(iOS)
import Foundation
import SwiftUI
import UIKit
import XCTest
@testable import JIKA

@MainActor
final class RemotePasteHistoryTests: XCTestCase {
    func testSystemPasteControlAcceptsPlainTextAndRecordsOnlySuccessfulDelivery() async throws {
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
        func pasteControl(in view: UIView) -> UIPasteControl? {
            if let control = view as? UIPasteControl { return control }
            return view.subviews.lazy.compactMap { pasteControl(in: $0) }.first
        }
        let control = try XCTUnwrap(pasteControl(in: host.view))
        let key = try XCTUnwrap(control.superview)
        // The remote system control can resolve colors using the device's
        // appearance even when the keyboard uses its own color scheme.
        let lightDevice = UITraitCollection(userInterfaceStyle: .light)
        let darkKeyboard = UITraitCollection(userInterfaceStyle: .dark)
        for (configured, expected) in [(control.configuration.baseBackgroundColor, JIKAStyle.keyboardControlFill),
                                       (control.configuration.baseForegroundColor, JIKAStyle.keyboardControlInk)] {
            XCTAssertEqual(try XCTUnwrap(configured).resolvedColor(with: lightDevice).cgColor,
                           UIColor(expected).resolvedColor(with: darkKeyboard).cgColor)
        }
        XCTAssertEqual(key.bounds.width, 28, accuracy: 0.1)
        XCTAssertGreaterThanOrEqual(control.bounds.width, 44, "UIKit needs room to draw its paste glyph")
        let hitArea = control.convert(control.bounds, to: key)
        XCTAssertEqual(hitArea.minX, key.bounds.minX, accuracy: 0.1)
        XCTAssertEqual(hitArea.minY, key.bounds.minY, accuracy: 0.1)
        XCTAssertEqual(hitArea.width, key.bounds.width, accuracy: 0.1)
        XCTAssertEqual(hitArea.height, key.bounds.height, accuracy: 0.1)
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
        XCTAssertNotNil(hit)
        XCTAssertFalse(hit === historyIcon)
        let target = try XCTUnwrap(control.target)
        let image = NSItemProvider(object: UIImage())
        XCTAssertEqual(target.canPaste?([image]), false)
        target.paste?(itemProviders: [image])
        let text = "東京\r\n次へ"
        let textProvider = NSItemProvider(object: text as NSString)
        XCTAssertEqual(target.canPaste?([textProvider]), true)
        target.paste?(itemProviders: [image, textProvider])
        await fulfillment(of: [accepted], timeout: 3)
        XCTAssertEqual(delivered, [text])
        XCTAssertEqual(store.entries.map(\.text), [text])
        XCTAssertEqual(RemotePasteHistory(fileURL: file).entries.map(\.text), [text])
        let deadline = ContinuousClock.now + .seconds(2)
        while control.accessibilityCustomActions?.isEmpty != false && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let historyAction = try XCTUnwrap(control.accessibilityCustomActions?.first)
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
        try await waitForHeight(72...160)
        for line in 1...12 {
            store.record("日本語の長いテキストを貼り付けるときの表示を確認 \(line)")
        }
        try await waitForHeight(240...340)
        XCTAssertEqual(delivered, [text], "Opening history must not paste again")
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
