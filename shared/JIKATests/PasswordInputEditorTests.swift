#if os(iOS)
import SwiftUI
import UIKit
import XCTest
@testable import JIKA

@MainActor
final class PasswordInputEditorTests: XCTestCase {
    func testLoginPanelHeightMatchesVoicePanelAtStandardAndAccessibilityTextSizes() async throws {
        for size in [DynamicTypeSize.large, .accessibility2] {
            let editors = ZStack {
                VoiceDraftEditor(identifierPrefix: "reference.voice", onCancel: {}, onInsert: { _ in true })
                PasswordInputEditor(onCancel: {}, onSend: { _ in true })
            }
            .environment(\.voiceDraftAutoStartsRecording, false)
            .dynamicTypeSize(size)
            try await withHostedView(editors) { root in
                @MainActor func panel(containing button: UIButton) throws -> UIScrollView {
                    var parent = button.superview
                    while parent != nil && !(parent is UIScrollView) { parent = parent?.superview }
                    return try XCTUnwrap(parent as? UIScrollView)
                }
                let voiceButton = try await self.control(UIButton.self, "reference.voice.insert", in: root)
                let loginButton = try await self.control(UIButton.self, "password.input.send", in: root)
                let voice = try panel(containing: voiceButton)
                let login = try panel(containing: loginButton)
                try await self.waitUntil {
                    root.layoutIfNeeded()
                    return [voice, login].allSatisfy {
                        $0.bounds.height > 0 && abs($0.bounds.height - $0.contentSize.height) <= 1
                    }
                }
                let measurements = "\(size): voice \(voice.bounds.height) pt, login \(login.bounds.height) pt"
                XCTContext.runActivity(named: measurements) { _ in
                    XCTAssertEqual(login.bounds.height, voice.bounds.height, accuracy: 1)
                    if size == .large { XCTAssertEqual(voice.bounds.height, 52, accuracy: 1) }
                    else { XCTAssertGreaterThan(voice.bounds.height, 52) }
                }
            }
        }
    }

    func testOnlySendButtonDeliversReviewedTextFromVisibleAutoFillField() async throws {
        let history = RemotePasteHistory.shared.entries.map(\.id)
        var delivered = [Data]()
        try await withEditor(onSend: { value in
            delivered.append(Data(value.utf8))
            return true
        }) { root in
            let field = try await self.control(UITextField.self, "password.input.field", in: root)
            let send = try await self.control(UIButton.self, "password.input.send", in: root)
            try await self.waitUntil { field.isFirstResponder }
            XCTAssertEqual(field.textContentType, .password)
            XCTAssertFalse(field.isSecureTextEntry)
            XCTAssertFalse(field.isHidden)
            XCTAssertFalse(field.bounds.isEmpty)

            // UIKit can update the pasteboard counter when the keyboard opens.
            let beforeAutoFill = UIPasteboard.general.changeCount
            field.text = "candidate"
            field.sendActions(for: .editingChanged)
            XCTAssertEqual(UIPasteboard.general.changeCount, beforeAutoFill)
            try await self.waitUntil { send.isEnabled }

            let beforeReview = UIPasteboard.general.changeCount
            let reviewed = "  ユーザー名+example 🔐 e\u{0301}  "
            field.text = reviewed
            field.sendActions(for: .editingChanged)
            XCTAssertEqual(field.delegate?.textFieldShouldReturn?(field), false)
            XCTAssertTrue(delivered.isEmpty)
            XCTAssertEqual(field.text, reviewed)
            send.sendActions(for: .touchUpInside)
            XCTAssertEqual(delivered, [Data(reviewed.utf8)])
            XCTAssertEqual(UIPasteboard.general.changeCount, beforeReview)
        }
        XCTAssertEqual(RemotePasteHistory.shared.entries.map(\.id), history)
    }

    func testFieldIsBlankWhileItsSceneIsInactiveAndKeepsTheText() async throws {
        try await withEditor(onSend: { _ in true }) { root in
            let field = try await self.control(UITextField.self, "password.input.field", in: root)
            let scene = try XCTUnwrap(field.window?.windowScene)
            let container = try XCTUnwrap(field.superview)
            let visible: CGFloat = scene.activationState == .foregroundActive ? 1 : 0
            XCTAssertEqual(field.alpha, visible)
            let typed = "typed 入力 🔐"
            field.text = typed
            field.sendActions(for: .editingChanged)

            let center = NotificationCenter.default
            center.post(name: UIScene.willDeactivateNotification, object: scene)
            XCTAssertEqual(field.alpha, 0)
            XCTAssertEqual(field.text, typed)
            XCTAssertFalse(field.isSecureTextEntry)
            center.post(name: UIScene.didActivateNotification, object: scene)
            XCTAssertEqual(field.alpha, 1)
            XCTAssertEqual(field.text, typed)

            // A missed activation must not leave text that can be sent but not seen.
            field.alpha = 0
            field.removeFromSuperview()
            container.addSubview(field)
            XCTAssertEqual(field.alpha, visible)
            XCTAssertEqual(field.text, typed)
        }
    }

    func testControlCharactersCannotBeSentAndFailedDeliveryCanBeEditedAndRetried() async throws {
        var attempts = [String]()
        try await withEditor(onSend: { value in
            attempts.append(value)
            return attempts.count == 2
        }) { root in
            let field = try await self.control(UITextField.self, "password.input.field", in: root)
            let send = try await self.control(UIButton.self, "password.input.send", in: root)
            for rejected in ["line\r\nnext", "first\tsecond", "escape\u{001B}", "paragraph\u{2029}next"] {
                XCTAssertFalse(PasswordInputEditor.accepts(rejected))
                field.text = "valid"
                field.sendActions(for: .editingChanged)
                try await self.waitUntil { send.isEnabled }
                field.text = rejected
                field.sendActions(for: .editingChanged)
                // UIKit can normalize line separators before delivering editingChanged.
                let canSendVisibleText = PasswordInputEditor.accepts(try XCTUnwrap(field.text))
                try await self.waitUntil { send.isEnabled == canSendVisibleText }
                XCTAssertTrue(attempts.isEmpty)
            }
            field.text = "ready"
            field.sendActions(for: .editingChanged)
            try await self.waitUntil { send.isEnabled }
            send.sendActions(for: .touchUpInside)
            XCTAssertEqual(field.text, "ready")
            XCTAssertTrue(send.isEnabled)
            field.text = "corrected"
            field.sendActions(for: .editingChanged)
            XCTAssertEqual(attempts, ["ready"])
            send.sendActions(for: .touchUpInside)
            try await self.waitUntil { !send.isEnabled }
            XCTAssertEqual(attempts, ["ready", "corrected"])
        }
    }

    private func withEditor(onSend: @escaping (String) -> Bool, check: (UIView) async throws -> Void) async throws {
        try await withHostedView(PasswordInputEditor(onCancel: {}, onSend: onSend), check: check)
    }

    private func withHostedView<Content: View>(_ content: Content, check: (UIView) async throws -> Void) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: content)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; previous?.makeKey() }
        host.view.layoutIfNeeded()
        try await check(host.view)
    }

    private func control<T: UIView>(_ type: T.Type, _ identifier: String, in root: UIView) async throws -> T {
        func find(in view: UIView) -> T? {
            if let match = view as? T, match.accessibilityIdentifier == identifier { return match }
            return view.subviews.lazy.compactMap { find(in: $0) }.first
        }
        try await waitUntil { find(in: root) != nil }
        return try XCTUnwrap(find(in: root), identifier)
    }

    private func waitUntil(file: StaticString = #filePath, line: UInt = #line, _ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !ready(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(ready(), file: file, line: line)
    }
}
#endif
