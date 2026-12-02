#if os(iOS)
import SwiftUI
import UIKit
import XCTest
@testable import JIKA

@MainActor
final class VoiceDraftLayoutTests: XCTestCase {
    func testDraftKeepsTextOnFailureAndKeepsEditingAfterSuccessfulRetry() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true; previous?.makeKey() }
        var attempts = [String]()
        let draft = VoiceDraftEditor(identifierPrefix: "retry.draft", openWithSystemKeyboard: true,
                                     onCancel: { XCTFail("Sending should leave the draft open") },
                                     onInsert: { text in
                                         attempts.append(text)
                                         return attempts.count == 2
                                     })
        let host = UIHostingController(rootView: draft.environment(\.voiceDraftAutoStartsRecording, false))
        window.rootViewController = host
        window.makeKeyAndVisible()
        func element(_ identifier: String, in view: UIView) -> UIView? {
            if view.accessibilityIdentifier == identifier { return view }
            return view.subviews.lazy.compactMap { element(identifier, in: $0) }.first
        }
        func wait(_ condition: () -> Bool, line: UInt = #line) async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while !condition() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertTrue(condition(), line: line)
        }
        func keyboardIsVisible() -> Bool {
            host.view.layoutIfNeeded()
            return host.view.keyboardLayoutGuide.layoutFrame.height > window.safeAreaInsets.bottom + 80
        }

        try await wait { keyboardIsVisible() && element("retry.draft.editor", in: host.view)?.isFirstResponder == true }
        let editor = try XCTUnwrap(element("retry.draft.editor", in: host.view) as? VoiceDraftTextView)
        let send = try XCTUnwrap(element("retry.draft.insert", in: host.view) as? UIButton)
        editor.insertText("First entry")
        try await wait { send.isEnabled }
        send.sendActions(for: .touchUpInside)
        try await wait { attempts.count == 1 && !editor.isSubmitting && send.isEnabled }
        XCTAssertEqual(editor.text, "First entry")
        XCTAssertTrue(editor.isFirstResponder)

        send.sendActions(for: .touchUpInside)
        try await wait { attempts.count == 2 && !editor.isSubmitting && editor.text.isEmpty && !send.isEnabled }
        XCTAssertEqual(attempts, ["First entry", "First entry"])
        XCTAssertTrue(editor.window === window)
        XCTAssertTrue(editor.isFirstResponder)
        XCTAssertEqual(editor.mode, .system)
        try await wait { keyboardIsVisible() }
        editor.insertText("Next draft")
        try await wait { editor.text == "Next draft" && send.isEnabled }
        XCTAssertEqual(attempts.count, 2)
    }

    func testPanelFitsPortraitAndShortLandscapeEditingAreas() async throws {
        let suite = "VoiceDraftLayout." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true; previous?.makeKey() }
        let container = UIViewController()
        window.rootViewController = container
        window.makeKeyAndVisible()

        let draft = VoiceDraftEditor(identifierPrefix: "layout.draft", onCancel: {}, onInsert: { _ in true })
            .environment(\.voiceDraftAutoStartsRecording, false)
            .defaultAppStorage(defaults)
        let host = UIHostingController(rootView: AnyView(EmptyView()))
        host.safeAreaRegions = []
        container.addChild(host)
        container.view.addSubview(host.view)
        host.didMove(toParent: container)

        func findField(in view: UIView) -> VoiceDraftTextView? {
            if let field = view as? VoiceDraftTextView { return field }
            return view.subviews.lazy.compactMap(findField(in:)).first
        }

        // Measure the same draft while changing between the Duo's two displays.
        let outerWidth: CGFloat = 466
        let draftWidth = outerWidth * 0.60
        var closedSize: CGSize?
        for (size, scheme) in [(CGSize(width: outerWidth, height: 678), ColorScheme.dark),
                               (CGSize(width: 669, height: 951), .light),
                               (CGSize(width: 951, height: 669), .dark),
                               (CGSize(width: 678, height: outerWidth), .light),
                               (CGSize(width: 375, height: 580), .light),
                               (CGSize(width: 640, height: 126), .dark),
                               (CGSize(width: 268, height: 200), .dark)] {
            let backdrop = scheme == .dark ? Color.black : Color.white
            host.rootView = AnyView(backdrop.overlay { draft }.environment(\.colorScheme, scheme))
            host.view.frame = CGRect(origin: .zero, size: size)
            let deadline = ContinuousClock.now + .seconds(3)
            func panelFrame() -> CGRect? {
                host.view.layoutIfNeeded()
                var parent = findField(in: host.view)?.superview
                while parent != nil && !(parent is UIScrollView) { parent = parent?.superview }
                guard let panel = parent else { return nil }
                return panel.convert(panel.bounds, to: host.view)
            }
            while abs((panelFrame()?.midX ?? -1) - size.width / 2) > 1 && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            let frame = try XCTUnwrap(panelFrame())
            let editor = try XCTUnwrap(findField(in: host.view))
            let fieldFrame = editor.convert(editor.bounds, to: host.view)
            let font = try XCTUnwrap(editor.font)
            XCTAssertEqual(frame.width, min(draftWidth, size.width - 16), accuracy: 1)
            if size.width >= 280 + 16 {
                if let closedSize {
                    XCTAssertEqual(frame.height, closedSize.height, accuracy: 1)
                    XCTAssertEqual(frame.width, closedSize.width, accuracy: 1)
                } else {
                    closedSize = frame.size
                }
                let inset = editor.textContainerInset
                let available = editor.bounds.width - inset.left - inset.right - 2 * editor.textContainer.lineFragmentPadding
                let kanaWidth = (JapaneseSample.text("kana.single") as NSString).size(withAttributes: [.font: font]).width
                let kanaPerLine = Int(floor(available / kanaWidth))
                XCTAssertTrue((12...15).contains(kanaPerLine * 2), "Two lines should fit about 12–15 Japanese characters")
            }
            XCTAssertGreaterThanOrEqual(editor.bounds.height, 2 * font.lineHeight)
            XCTAssertGreaterThanOrEqual(frame.minY, 7)
            XCTAssertLessThanOrEqual(frame.maxY, size.height - 44 - 7)
            XCTAssertGreaterThanOrEqual(frame.minX, 7)
            XCTAssertLessThanOrEqual(frame.maxX, size.width - 7)
            XCTAssertLessThanOrEqual(frame.height, 54, "There is no separate drag-handle row")
            XCTAssertGreaterThanOrEqual(fieldFrame.minX - frame.minX, 44, "Close fits to the left of the editor")
            XCTAssertGreaterThanOrEqual(frame.maxX - fieldFrame.maxX, 88, "Mic and Send fit to the right")
            if size.height > 200 && size.width <= window.bounds.width {
                let target = host.view.hitTest(CGPoint(x: fieldFrame.midX, y: fieldFrame.midY), with: nil)
                XCTAssertTrue(target === editor || target?.isDescendant(of: editor) == true,
                              "The text field should receive touches at its displayed location")

                // Layout alone passes when a clear card sits over an opaque WebKit surface.
                // Sample the card's face and the bare backdrop, away from controls and text.
                let format = UIGraphicsImageRendererFormat()
                format.scale = 1
                let image = UIGraphicsImageRenderer(size: size, format: format).image { _ in
                    host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
                }
                let rendered = try XCTUnwrap(image.cgImage)
                // Sample the narrow face above the editor, away from the rounded corners.
                let sampleX = frame.minX + frame.width * 0.25
                let face = try brightness(rendered, at: CGPoint(x: sampleX, y: frame.minY + 2))
                let background = try brightness(rendered, at: CGPoint(x: sampleX, y: frame.minY * 0.5))
                let attachment = XCTAttachment(image: image)
                attachment.name = "Floating draft — " + (scheme == .light ? "light" : "dark")
                attachment.lifetime = .deleteOnSuccess
                add(attachment)
                XCTAssertEqual(background, scheme == .dark ? 0 : 1, accuracy: 0.02, "Expected a bare reference backdrop")
                XCTAssertGreaterThan(abs(face - background), 0.055,
                                     "The \(scheme) card face (\(face)) must be distinct from the backdrop (\(background))")
            }
        }
    }

    func testInputPanelsRestoreTheirOwnPositionsAndRecoverAboveKeyboardWhenTheDisplayShrinks() async throws {
        let suite = "InputPanelPositions." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let container = UIViewController()
        window.rootViewController = container
        window.makeKeyAndVisible()
        defer { window.isHidden = true; previous?.makeKey() }

        // Drive the editing area above the IME explicitly, independent of the test device.
        let host = UIHostingController(rootView: AnyView(EmptyView()))
        host.safeAreaRegions = []
        container.addChild(host)
        container.view.addSubview(host.view)
        host.didMove(toParent: container)
        let inner = CGSize(width: 669, height: 951)
        let outer = CGSize(width: 466, height: 678)
        func resize(_ size: CGSize) {
            host.view.frame = CGRect(origin: .zero, size: size)
            host.view.layoutIfNeeded()
        }
        func element(_ id: String, in view: UIView) -> UIView? {
            if view.accessibilityIdentifier == id { return view }
            return view.subviews.lazy.compactMap { element(id, in: $0) }.first
        }

        let voicePosition = CGPoint(x: 300, y: 180)
        let helperPosition = CGPoint(x: 325, y: 125)
        defaults.set(try JSONEncoder().encode(helperPosition), forKey: DraftPanelPlacement.Kind.helper.storageKey)
        for kind in [DraftPanelPlacement.Kind.voice, .helper] {
            let id = kind == .voice ? "position.voice.editor" : "password.input.field"
            let expected = kind == .voice ? voicePosition : helperPosition
            func open() {
                let panel: AnyView = kind == .voice
                    ? AnyView(VoiceDraftEditor(identifierPrefix: "position.voice", onCancel: {}, onInsert: { _ in true }))
                    : AnyView(PasswordInputEditor(onCancel: {}, onSend: { _ in true }))
                host.rootView = AnyView(panel.environment(\.voiceDraftAutoStartsRecording, false).defaultAppStorage(defaults))
            }
            func panelFrame() -> CGRect? {
                host.view.layoutIfNeeded()
                var ancestor = element(id, in: host.view)?.superview
                while let current = ancestor {
                    if current is UIScrollView { return current.convert(current.bounds, to: host.view) }
                    ancestor = current.superview
                }
                return nil
            }
            func waitForFrame(line: UInt = #line, _ matches: (CGRect) -> Bool) async throws -> CGRect {
                let deadline = ContinuousClock.now + .seconds(3)
                while ContinuousClock.now < deadline {
                    if let frame = panelFrame(), frame.width > 0, matches(frame) { return frame }
                    try await Task.sleep(for: .milliseconds(20))
                }
                XCTFail("Unexpected \(kind) panel frame \(String(describing: panelFrame()))", line: line)
                throw CocoaError(.userCancelled)
            }
            func atSavedPosition(_ frame: CGRect) -> Bool {
                abs(frame.minX - expected.x) < 1 && abs(frame.minY - expected.y) < 1
            }

            resize(inner)
            open()
            if kind == .voice {
                let initial = try await waitForFrame { $0.width > 270 }
                let editor = try XCTUnwrap(element(id, in: host.view) as? VoiceDraftTextView)
                let first = CGSize(width: 12, height: -20)
                editor.movePanel(first)
                editor.movePanel(CGSize(width: expected.x - initial.minX - first.width,
                                        height: expected.y - initial.minY - first.height))
            }
            _ = try await waitForFrame(atSavedPosition)
            host.rootView = AnyView(EmptyView())
            host.view.layoutIfNeeded()
            XCTAssertNil(element(id, in: host.view))
            open()
            _ = try await waitForFrame(atSavedPosition)
            resize(CGSize(width: inner.height, height: inner.width))
            _ = try await waitForFrame(atSavedPosition)
            // The voice editor also owns a 48-point row immediately above the keyboard.
            for size in [CGSize(width: 678, height: 150), outer] {
                resize(size)
                let keyboardTop = size.height - (kind == .voice ? 48 : 0)
                _ = try await waitForFrame { abs($0.minX - 8) < 1 && abs($0.maxY - (keyboardTop - 8)) < 1 }
            }
            resize(inner)
            _ = try await waitForFrame(atSavedPosition)
        }
    }

    private func brightness(_ image: CGImage, at point: CGPoint) throws -> CGFloat {
        let patch = try XCTUnwrap(image.cropping(to: CGRect(x: point.x.rounded(), y: point.y.rounded(),
                                                             width: 2, height: 2)))
        var white: UInt8 = 0
        let context = try XCTUnwrap(CGContext(data: &white, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 1,
                                              space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
        context.draw(patch, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return CGFloat(white) / 255
    }
}
#endif
