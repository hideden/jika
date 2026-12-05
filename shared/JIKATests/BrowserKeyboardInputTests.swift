#if os(iOS)
import SwiftUI
import UIKit
import WebKit
import XCTest
@testable import JIKA

@MainActor
final class BrowserKeyboardInputTests: XCTestCase {
    func testSplitAddressEditorAndCancelStayInOneRow() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true; previous?.makeKey() }
        let pane = CGSize(width: 280, height: 310)
        var measurements: [String] = []
        for custom in [true, false] {
            for url in ["", "https://example.com/" + String(repeating: "segment/", count: 25)] {
                let keyboard = BrowserKeyboardInput()
                var bounds = CGRect.zero
                let row = BrowserAddressEditingRow(showsClear: !url.isEmpty, onClear: {}, onCancel: {}) {
                    BrowserKeyboardTextField(text: .constant(url), keyboard: keyboard, usesJIKAKeyboard: custom,
                                             title: "browser.url.placeholder", identifier: "browser.address",
                                             returnKey: .go, focusRequest: 0, requestKeyboard: {}, submit: {})
                }
                let split = HStack(spacing: 0) {
                    Color.clear.frame(width: pane.width)
                    Color.clear.overlay(alignment: .bottom) {
                        row.onGeometryChange(for: CGRect.self) { $0.frame(in: .named("page")) } action: { bounds = $0 }
                            .padding(.horizontal, 10).padding(.vertical, 6)
                    }
                    .frame(width: pane.width)
                    .coordinateSpace(name: "page")
                }
                .frame(height: pane.height)
                .ignoresSafeArea(.keyboard)
                let controller = UIHostingController(rootView: split)
                window.rootViewController = controller
                window.makeKeyAndVisible()
                window.layoutIfNeeded()
                try await waitUntil { keyboard.field?.isFirstResponder == true && bounds.height > 0 }
                let field = try XCTUnwrap(keyboard.field)
                let detail = "\(custom ? "JIKA" : "System"), URL characters \(url.count), row \(bounds), field \(field.bounds)"
                measurements.append(detail)
                XCTAssertEqual(bounds.maxY, pane.height - 6, accuracy: 1, detail)
                XCTAssertEqual(bounds.width, pane.width - 20, accuracy: 1, detail)
                XCTAssertGreaterThanOrEqual(bounds.height, 44, detail)
                XCTAssertLessThanOrEqual(bounds.height, max(50, field.intrinsicContentSize.height + 4), detail)
                XCTAssertGreaterThan(field.bounds.width, 44, detail)
                XCTAssertLessThanOrEqual(field.bounds.height, max(50, field.intrinsicContentSize.height + 4), detail)
                // The editor leaves room for Cancel, the leading inset, spacing, and the clear button on a populated line.
                let occupied = field.bounds.width + 16 + 6 + (url.isEmpty ? 0 : 44)
                XCTAssertGreaterThanOrEqual(bounds.width - occupied, 44, detail)
            }
        }
        let sizes = XCTAttachment(string: measurements.joined(separator: "\n"))
        sizes.name = "Split browser address row measurements (points)"
        sizes.lifetime = .keepAlways
        add(sizes)
    }

    func testSplitKeyboardEditsActivePageFieldAndIframeOnly() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        defer { window.isHidden = true; previous?.makeKey() }

        let keyboard = BrowserKeyboardInput()
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        keyboard.install(in: configuration.userContentController)
        let webView = BrowserKeyboardWebView(frame: window.bounds, configuration: configuration)
        keyboard.webView = webView
        keyboard.usesJIKAKeyboard = true
        webView.usesJIKAKeyboard = true
        window.rootViewController?.view.addSubview(webView)
        webView.loadHTMLString("""
            <form onsubmit="event.preventDefault(); document.title = 'submitted'">
                <textarea id="field">abc</textarea><input id="query">
            </form>
            <iframe id="child" srcdoc="<div contenteditable id='field'>frame</div>"></iframe>
            """, baseURL: nil)
        let deadline = ContinuousClock.now + .seconds(8)
        while try await webView.evaluateJavaScript("!!document.querySelector('iframe')?.contentDocument?.getElementById('field')") as? Bool != true {
            guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(20))
        }
        var requests = 0
        keyboard.requestKeyboard = { requests += 1 }
        _ = try await webView.evaluateJavaScript("field.focus(); field.setSelectionRange(1, 2)")
        try await waitUntil { requests > 0 }
        XCTAssertEqual(webView.inputView?.bounds.height, 0)
        XCTAssertNil(webView.inputAccessoryView)
        if let responder = webView.editorResponder {
            XCTAssertTrue(responder.inputView === webView.inputView)
        }
        try await pressKeyboardPanel(["x"], target: keyboard, in: window)
        let typedUsingPanel = try await webView.evaluateJavaScript("field.value") as? String
        XCTAssertEqual(typedUsingPanel, "axc")
        _ = try await webView.evaluateJavaScript("field.setSelectionRange(1, 2)")
        keyboard.send(.text("あ"))
        keyboard.send(.key(.z, modifiers: [.shift]))
        keyboard.send(.key(.backspace, modifiers: []))
        var result = try await webView.evaluateJavaScript("field.value") as? String
        XCTAssertEqual(result, "aあc")
        keyboard.send(.key(.leftArrow, modifiers: []))
        keyboard.send(.key(.a, modifiers: [.shift]))
        result = try await webView.evaluateJavaScript("field.value") as? String
        XCTAssertEqual(result, "aAあc")
        keyboard.send(.key(.tab, modifiers: []))
        try await waitUntil { requests > 1 }
        keyboard.send(.text("search"))
        keyboard.send(.key(.returnKey, modifiers: []))
        let submitted = try await webView.evaluateJavaScript("[query.value, document.title]") as? [String]
        XCTAssertEqual(submitted, ["search", "submitted"])
        let previousRequests = requests
        _ = try await webView.evaluateJavaScript("child.contentDocument.getElementById('field').focus()")
        try await waitUntil { requests > previousRequests }
        keyboard.send(.key(.a, modifiers: [.command]))
        keyboard.send(.text("子"))
        result = try await webView.evaluateJavaScript("child.contentDocument.getElementById('field').textContent") as? String
        XCTAssertEqual(result, "子")

        _ = try await webView.evaluateJavaScript("child.contentDocument.getElementById('field').blur()")
        keyboard.send(.text("ignore blurred field"))
        keyboard.usesJIKAKeyboard = false
        keyboard.send(.text("ignored"))
        result = try await webView.evaluateJavaScript("child.contentDocument.getElementById('field').textContent") as? String
        XCTAssertEqual(result, "子")
    }

    func testNativeAddressFieldEditsSelectionAndSubmits() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        defer { window.isHidden = true; previous?.makeKey() }
        let field = BrowserKeyboardTextField.Editor()
        window.rootViewController?.view.addSubview(field)
        field.configure(custom: true, request: 0)
        XCTAssertTrue(field.isFirstResponder)
        XCTAssertEqual(field.inputView?.bounds.height, 0)
        field.text = "example.com"
        let start = try XCTUnwrap(field.position(from: field.beginningOfDocument, offset: 8))
        field.selectedTextRange = field.textRange(from: start, to: field.endOfDocument)
        let target = BrowserKeyboardInput()
        target.usesJIKAKeyboard = true
        target.requestKeyboard = {}
        target.field = field
        try await pressKeyboardPanel(["j", "p"], target: target, in: window)
        XCTAssertTrue(field.isFirstResponder)
        try await waitUntil { field.text == "example.jp" }
        XCTAssertEqual(field.text, "example.jp")
        field.send(.key(.backspace, modifiers: []))
        field.send(.key(.p, modifiers: []))
        XCTAssertEqual(field.text, "example.jp")
        var submissions = 0
        field.submit = { submissions += 1 }
        field.send(.key(.returnKey, modifiers: []))
        XCTAssertEqual(submissions, 1)
        field.configure(custom: false, request: 0)
        target.usesJIKAKeyboard = false
        XCTAssertNil(field.inputView)
        XCTAssertTrue(field.isFirstResponder)
        target.send(.text("stale"))
        XCTAssertEqual(field.text, "example.jp")
        target.sendAccessoryInput(.text("x"))
        XCTAssertEqual(field.text, "example.jpx")
        target.performAccessoryKey("backspace")
        XCTAssertEqual(field.text, "example.jp")
        target.requestKeyboard = nil
        target.sendAccessoryInput(.text("unfocused"))
        XCTAssertEqual(field.text, "example.jp")
    }

    private func pressKeyboardPanel(_ letters: [String], target: BrowserKeyboardInput, in window: UIWindow) async throws {
        let panel = ScreenRepeatKeyboard(scope: .terminal, preservesEditorFocus: true, send: target.send)
        panel.frame = CGRect(x: 0, y: 80, width: window.bounds.width, height: 180)
        window.rootViewController?.view.addSubview(panel)
        panel.layoutIfNeeded()
        try await waitUntil { panel.isReady }
        let keys = try XCTUnwrap(panel.subviews.compactMap { $0 as? WKWebView }.first)
        XCTAssertFalse(keys.becomeFirstResponder())
        _ = try await keys.callAsyncJavaScript("""
            for (const key of letters) {
                const button = document.querySelector('button[data-key="' + key + '"]');
                for (const type of ['pointerdown','pointerup']) {
                    button.dispatchEvent(new PointerEvent(type, {bubbles:true, pointerId:1, button:0}));
                }
            }
            """, arguments: ["letters": letters], in: nil, contentWorld: .page)
    }

    private func waitUntil(_ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !ready() {
            guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
#endif
