#if os(iOS)
import SwiftUI
import UIKit
import WebKit
import XCTest
@testable import JIKA

@MainActor
final class ScreenKeyboardInputTests: XCTestCase {
    func testUndockedKeyboardCanFloatInTheMiddleOrTouchTheBottomEdge() {
        let bounds = CGRect(x: 0, y: 0, width: 834, height: 1210)
        func isUndocked(_ rect: CGRect) -> Bool {
            DockedKeyboardAvoidance.isUndocked(keyboardFrame: rect, in: bounds, pixel: 0.5)
        }
        XCTAssertFalse(isUndocked(CGRect(x: 0, y: 870, width: 834, height: 340)))
        let floating = CGRect(x: 243, y: 734.5, width: 334, height: 335.5)
        XCTAssertTrue(isUndocked(floating))
        XCTAssertTrue(isUndocked(floating.offsetBy(dx: 0, dy: bounds.maxY - floating.maxY)))
        XCTAssertTrue(isUndocked(CGRect(x: 0, y: 400, width: 834, height: 340)))
        XCTAssertFalse(isUndocked(.zero))
        XCTAssertFalse(isUndocked(CGRect(x: 0, y: bounds.maxY, width: 834, height: 340)))
    }

    func testVoiceDraftKeepsKeyboardClosedUntilEditingFromCollapsedRow() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true; previous?.makeKey() }

        func findEditor(in view: UIView) -> UITextView? {
            if let editor = view as? UITextView { return editor }
            return view.subviews.lazy.compactMap(findEditor(in:)).first
        }

        for keyboardOpen in [false, true] {
            let draft = VoiceDraftEditor(identifierPrefix: "voice.draft", openWithSystemKeyboard: keyboardOpen,
                                         onCancel: {}, onInsert: { _ in
                                             XCTFail("Opening a draft sent input")
                                             return false
                                         })
            let host = UIHostingController(rootView: draft.environment(\.voiceDraftAutoStartsRecording, false))
            window.rootViewController = host
            window.makeKeyAndVisible()
            host.view.layoutIfNeeded()
            let deadline = ContinuousClock.now + .seconds(3)
            var editor = findEditor(in: host.view)
            while (editor == nil || (keyboardOpen && editor?.isFirstResponder != true)), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
                editor = findEditor(in: host.view)
            }
            let field = try XCTUnwrap(editor)
            if !keyboardOpen {
                // Give the initial SwiftUI focus transaction time to reach UIKit.
                try await Task.sleep(for: .milliseconds(150))
            }
            XCTAssertEqual(field.isFirstResponder, keyboardOpen)
            XCTAssertTrue(field.isEditable)
            XCTAssertTrue(field.text.isEmpty)
            if !keyboardOpen {
                XCTAssertTrue(field.becomeFirstResponder(), "The user can still bring up the keyboard to edit")
            }
            field.resignFirstResponder()
        }
    }

    func testFloatingDraftCustomKeysAndSystemCompositionStayLocalUntilConfirmed() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: AnyView(EmptyView()))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; previous?.makeKey() }
        func child<T: UIView>(_ type: T.Type, in view: UIView) -> T? {
            if let result = view as? T { return result }
            return view.subviews.lazy.compactMap { child(type, in: $0) }.first
        }
        func wait(_ condition: () -> Bool, line: UInt = #line) async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertTrue(condition(), line: line)
        }
        for scope in [TerminalKeyboardPreferences.Scope.terminal, .screen] {
            var sent = [String]()
            let draft = VoiceDraftEditor(identifierPrefix: "test.draft", keyboardScope: scope,
                                         onCancel: { host.rootView = AnyView(EmptyView()) },
                                         onInsert: {
                                             sent.append($0)
                                             return true
                                         })
            host.rootView = AnyView(Color.black.overlay { draft }.environment(\.voiceDraftAutoStartsRecording, false))
            host.view.layoutIfNeeded()
            try await wait { child(VoiceDraftTextView.self, in: host.view) != nil }
            let field = try XCTUnwrap(child(VoiceDraftTextView.self, in: host.view))
            field.modeChanged(.custom)
            try await wait { field.isFirstResponder && child(ScreenRepeatKeyboard.self, in: host.view)?.isReady == true }
            let keyboard = try XCTUnwrap(child(ScreenRepeatKeyboard.self, in: host.view))
            let web = try XCTUnwrap(child(WKWebView.self, in: keyboard))
            try await assertTerminalKeyboardIcons(in: web, row: "terminal-custom-keys", host: host.view,
                                                  label: "\(scope) voice draft")
            func tap(_ key: String) async throws {
                _ = try await web.callAsyncJavaScript("document.querySelector('[data-key=' + key + ']').click()",
                                                      arguments: ["key": key], in: nil, contentWorld: .page)
            }
            try await tap("b")
            try await tap("a")
            try await tap("Backspace")
            try await wait { field.text == "b" }
            try await tap("System")
            try await wait {
                host.view.layoutIfNeeded()
                return field.mode == .system && field.inputView == nil && field.isFirstResponder && keyboard.window == nil &&
                    host.view.keyboardLayoutGuide.layoutFrame.height > host.view.safeAreaInsets.bottom + 80
            }
            XCTAssertEqual(field.selectedRange, NSRange(location: 1, length: 0), "\(scope) keyboard switch keeps the caret")
            field.setMarkedText(JapaneseSample.text("kana.reading"), selectedRange: NSRange(location: 2, length: 0))
            let kana = try XCTUnwrap(field.markedTextRange, "\(scope) first Japanese input starts composition")
            XCTAssertEqual(field.text(in: kana), JapaneseSample.text("kana.reading"), "\(scope) first Japanese reading")
            XCTAssertEqual(field.text, "b" + JapaneseSample.text("kana.reading"), "\(scope) visible reading")
            field.insertText(JapaneseSample.text("kana.candidate"))
            XCTAssertNil(field.markedTextRange)
            XCTAssertEqual(field.text, "b" + JapaneseSample.text("kana.candidate"), "\(scope) IME-selected candidate replaces its reading")
            // A SwiftUI update queued before the IME committed can still carry "b".
            field.updateTranscription("b")
            XCTAssertEqual(field.text, "b" + JapaneseSample.text("kana.candidate"), "\(scope) layout refresh keeps the committed Japanese text")
            field.setMarkedText(JapaneseSample.text("kana.suffix"), selectedRange: NSRange(location: 2, length: 0))
            let target = VoiceDraftKeyboardTarget()
            target.editor = field
            target.commitComposition()
            XCTAssertNil(field.markedTextRange)
            XCTAssertEqual(field.text, "b" + JapaneseSample.text("kana.candidate") + JapaneseSample.text("kana.suffix"), "\(scope) draft confirmation accepts the visible reading")
            XCTAssertTrue(sent.isEmpty)
            draft.onCancel()
            try await wait { field.window == nil }
            XCTAssertTrue(sent.isEmpty)
        }
    }

    func testClosedScreenRowFitsAllDefaultKeysAndKeepsBothSwitchesWhenCustomized() throws {
        let suite = "ScreenClosedRowRendering." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = TerminalAccessoryPreferences(scope: .screenClosed, defaults: defaults)
        let row = ScreenClosedRow(input: ScreenAccessoryInput { _ in }, preferences: preferences,
                                  openCustom: {}, openSystem: {}, openDictation: {})

        for count in [13, 2] {
            if count == 2 {
                var layout = preferences.layout
                for id in layout.order { layout.setVisible(false, id: id) }
                preferences.save(layout)
            }
            let renderer = ImageRenderer(content: row.frame(width: 375).environment(\.colorScheme, .dark))
            renderer.scale = 3
            let image = try XCTUnwrap(renderer.uiImage)
            let attachment = XCTAttachment(image: image)
            attachment.name = "Screen sharing closed row — " + String(count) + " keys"
            attachment.lifetime = .keepAlways
            add(attachment)

            // Sample the opaque key bodies in one horizontal line. The gaps
            // between buttons remain transparent regardless of their labels.
            let cg = try XCTUnwrap(image.cgImage)
            var alpha = [UInt8](repeating: 0, count: cg.width)
            try alpha.withUnsafeMutableBytes { storage in
                let line = try XCTUnwrap(CGContext(data: storage.baseAddress, width: cg.width, height: 1,
                                                    bitsPerComponent: 8, bytesPerRow: cg.width, space: nil,
                                                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.alphaOnly.rawValue)))
                line.draw(cg, in: CGRect(x: 0, y: -cg.height / 2, width: cg.width, height: cg.height))
            }
            let starts = alpha.indices.filter { alpha[$0] > 127 && ($0 == 0 || alpha[$0 - 1] <= 127) }
            XCTAssertEqual(starts.count, count)
        }
    }

    func testNativeAccessoryIconsArePaintedOnScreenSharingAndBothDraftEditors() async throws {
        let suite = "JIKA.screen.accessory.icons." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(false, forKey: "screen.keyboard.prefersLetterRepeat")
        defer { defaults.removePersistentDomain(forName: suite) }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: AnyView(EmptyView()))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; previous?.makeKey() }

        func control(_ id: String, in view: UIView) -> UIView? {
            if view.accessibilityIdentifier == id { return view }
            return view.subviews.lazy.compactMap { control(id, in: $0) }.first
        }
        for scope in [nil, TerminalKeyboardPreferences.Scope.terminal, .screen] {
            for open in [false, true] {
                let mode = open ? "system" : "closed"
                for style in [UIUserInterfaceStyle.light, .dark] {
                    let name = "\(scope.map { $0.rawValue + " draft" } ?? "screen sharing") \(mode) \(style == .dark ? "dark" : "light")"
                    window.overrideUserInterfaceStyle = style
                    let content: AnyView
                    let micID: String
                    let pasteID: String
                    if let scope {
                        let draft = VoiceDraftEditor(identifierPrefix: "test.draft", openWithSystemKeyboard: open,
                                                     keyboardScope: scope, onCancel: {}, onInsert: { _ in false })
                        content = AnyView(draft.environment(\.voiceDraftAutoStartsRecording, false))
                        micID = "\(scope.rawValue).dictation.controls.dictation"
                        pasteID = "\(scope.rawValue).dictation.controls.paste"
                    } else {
                        let bar = GuestRemoteControlBar(controlEnabled: true, hasControlGrant: true,
                            input: ScreenAccessoryInput { _ in }, menuPresented: false, openDictation: { _ in false },
                            keyboardRequest: open ? UUID() : nil)
                        content = AnyView(VStack(spacing: 0) { Spacer(); bar })
                        micID = open ? "screen.controls.openDictation" : "screen.closed.dictation"
                        pasteID = open ? "screen.controls.paste" : "screen.closed.paste"
                    }
                    host.rootView = AnyView(content.id(name).defaultAppStorage(defaults).environment(\.scenePhase, .active))
                    let deadline = ContinuousClock.now + .seconds(5)
                    var settledSince: ContinuousClock.Instant?
                    while ContinuousClock.now < deadline {
                        host.view.layoutIfNeeded()
                        let keyboardUp = host.view.keyboardLayoutGuide.layoutFrame.height > window.safeAreaInsets.bottom + 80
                        // The keyboard guide reaches its final model position before the system
                        // animation finishes. Crop only once the painted icons reach those coordinates.
                        if keyboardUp == open, let mic = control(micID, in: host.view), mic.bounds.width > 10,
                           let painted = mic.layer.presentation(), let root = host.view.layer.presentation(),
                           abs(painted.convert(painted.bounds, to: root).midY - mic.convert(mic.bounds, to: host.view).midY) < 0.5,
                           (control(pasteID, in: host.view) as? UIPasteControl)?.target != nil {
                            if let settledSince, ContinuousClock.now - settledSince >= .milliseconds(75) { break }
                            if settledSince == nil { settledSince = .now }
                        } else { settledSince = nil }
                        try await Task.sleep(for: .milliseconds(25))
                    }
                    let mic = try XCTUnwrap(control(micID, in: host.view), name)
                    let control = try XCTUnwrap(control(pasteID, in: host.view) as? UIPasteControl, name)
                    let paste = try XCTUnwrap(control.superview, name)
                    XCTAssertFalse(paste.isHidden, name)
                    XCTAssertNotNil(control.target, name)
                    XCTAssertEqual(host.view.keyboardLayoutGuide.layoutFrame.height > window.safeAreaInsets.bottom + 80,
                                   open, name)
                    let micFrame = mic.convert(mic.bounds, to: host.view)
                    let pasteFrame = paste.convert(paste.bounds, to: host.view)
                    XCTAssertEqual(pasteFrame.width, micFrame.width, accuracy: 0.5, name)
                    XCTAssertEqual(pasteFrame.height, micFrame.height, accuracy: 0.5, name)
                    let pitch = pasteFrame.midX - micFrame.midX
                    XCTAssertGreaterThan(pitch, micFrame.width, name)
                    let first = micFrame.offsetBy(dx: -2 * pitch, dy: 0)
                    let strip = first.union(pasteFrame).integral
                    XCTAssertTrue(host.view.bounds.insetBy(dx: -1, dy: -1).contains(strip), name)
                    let snapshot = UIGraphicsImageRenderer(size: strip.size).image { context in
                        context.cgContext.translateBy(x: -strip.minX, y: -strip.minY)
                        host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
                    }
                    let attachment = XCTAttachment(image: snapshot)
                    attachment.name = name
                    attachment.lifetime = .keepAlways
                    add(attachment)
                    var regions = [String: CGRect]()
                    // Only sample the centre of each key. A border or a long-press hint cannot pass for the glyph.
                    for (index, key) in [open ? "hide" : "JIKA", open ? "JIKA" : "globe", "microphone", "paste"].enumerated() {
                        let center = CGPoint(x: first.midX + CGFloat(index) * pitch - strip.minX, y: micFrame.midY - strip.minY)
                        regions[name + " " + key] = CGRect(x: center.x - 9, y: center.y - 8, width: 18, height: 16)
                    }
                    if scope == nil {
                        let side = min(11, micFrame.width * 0.28)
                        regions[name + " input helper"] = CGRect(x: micFrame.minX - strip.minX + 3,
                            y: micFrame.maxY - strip.minY - 12, width: side, height: 10)
                    }
                    let historySide = min(11, pasteFrame.width * 0.28, pasteFrame.height * 0.24)
                    regions[name + " paste history"] = CGRect(x: pasteFrame.minX - strip.minX + 3,
                        y: pasteFrame.maxY - strip.minY - historySide - 3, width: historySide, height: historySide)
                    try assertKeyboardInk(in: snapshot, regions: regions)
                }
            }
        }
    }

    func testClosedScreenRowSendsPhysicalKeysAndExactNamedChords() throws {
        let layout = TerminalAccessoryLayout(scope: .screenClosed)
        var sent: [GuestInputFrame] = []
        let input = ScreenAccessoryInput { sent.append($0) }
        var openedDrafts = 0
        for id in layout.order {
            XCTAssertNotNil(ScreenClosedRowAction(id: id), "No screen input action for editable key " + id)
        }
        for id in layout.visibleIDs {
            try XCTUnwrap(ScreenClosedRowAction(id: id)).perform(with: input) { openedDrafts += 1 }
        }
        XCTAssertEqual(openedDrafts, 1)
        XCTAssertEqual(sent, [
            .key(.escape, modifiers: []), .key(.tab, modifiers: []), .key(.tab, modifiers: [.shift]),
            .key(.leftArrow, modifiers: []), .key(.downArrow, modifiers: []),
            .key(.upArrow, modifiers: []), .key(.rightArrow, modifiers: []),
            .key(.returnKey, modifiers: [.command]), .key(.returnKey, modifiers: [])
        ])
        sent.removeAll()
        input.tap(.option, count: 2)
        input.tap(.shift)
        let commandEnter = try XCTUnwrap(ScreenClosedRowAction(id: "commandEnter"))
        XCTAssertFalse(commandEnter.repeats)
        commandEnter.perform(with: input) { XCTFail("Command+Enter opened a draft") }
        XCTAssertEqual(sent, [.heldModifiers([.option]), .heldModifiers([]),
                              .key(.returnKey, modifiers: [.command]), .heldModifiers([.option])])
        XCTAssertEqual(input.state(of: .shift), .off)
        XCTAssertEqual(input.state(of: .option), .locked)
        input.releaseAll()
    }

    func testFloatingMenuTemporarilySuspendsTheScreenViewerKeyboard() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        var sent: [GuestInputFrame] = []
        let input = ScreenAccessoryInput { sent.append($0) }
        func bar(menuOpen: Bool) -> some View {
            GuestRemoteControlBar(controlEnabled: true, hasControlGrant: true, input: input,
                                  menuPresented: menuOpen, openDictation: { _ in false })
                .environment(\.scenePhase, .active)
        }
        let host = UIHostingController(rootView: bar(menuOpen: false))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; previous?.makeKey() }
        func findKeyboard(in view: UIView) -> ScreenKeyboardResponder? {
            if let keyboard = view as? ScreenKeyboardResponder { return keyboard }
            return view.subviews.lazy.compactMap(findKeyboard(in:)).first
        }
        for (menuOpen, key) in [(false, "a"), (true, "b"), (false, "c")] {
            host.rootView = bar(menuOpen: menuOpen)
            host.view.layoutIfNeeded()
            let deadline = ContinuousClock.now + .seconds(3)
            while findKeyboard(in: host.view)?.isFirstResponder != !menuOpen && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            let keyboard = try XCTUnwrap(findKeyboard(in: host.view))
            XCTAssertEqual(keyboard.isFirstResponder, !menuOpen)
            if !menuOpen {
                let hiddenInput = try XCTUnwrap(keyboard.inputView)
                XCTAssertEqual(hiddenInput.bounds.height, 0, "Entering screen sharing keeps the software keyboard closed")
            }
            keyboard.insertText(key)
        }
        XCTAssertEqual(sent, [.text("a"), .text("c")])
    }

    func testSleepingViewerKeyboardConsumesInputOnlyForWakeAndDropsPendingTextOnResume() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: AnyView(EmptyView()))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; previous?.makeKey() }

        func findResponder(in view: UIView) -> ScreenKeyboardResponder? {
            if let responder = view as? ScreenKeyboardResponder { return responder }
            return view.subviews.lazy.compactMap(findResponder(in:)).first
        }
        func mount(_ view: some View) async throws -> ScreenKeyboardResponder {
            host.rootView = AnyView(view)
            host.view.layoutIfNeeded()
            let deadline = ContinuousClock.now + .seconds(3)
            while findResponder(in: host.view)?.isFirstResponder != true && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            return try XCTUnwrap(findResponder(in: host.view))
        }
        var wakes = 0
        let asleep = try await mount(ScreenWakeKeyboard(enabled: true) { wakes += 1 })
        XCTAssertTrue(asleep.isFirstResponder)
        XCTAssertEqual(asleep.inputView?.bounds.height, 0)
        asleep.insertText("a")
        XCTAssertEqual(wakes, 1)
        asleep.setMarkedText(JapaneseSample.text("kana.single"), selectedRange: NSRange(location: 1, length: 0))
        XCTAssertEqual(wakes, 2, "The first Japanese keystroke wakes the screen before conversion is confirmed")
        XCTAssertNil(asleep.markedTextRange)
        // An entire paste is a single wake action; none of it should remain for
        // the ordinary screen keyboard after the desktop arrives.
        asleep.insertText("a\nb\nc\nd\ne\nf")
        XCTAssertEqual(wakes, 3)
        var sent: [GuestInputFrame] = []
        let awake = try await mount(ScreenKeyboardInput(softwareKeyboardVisible: false, isEnabled: true,
                                                       send: { sent.append($0) }))
        XCTAssertFalse(awake === asleep)
        awake.insertText("z")
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(sent, [.text("z")])
        XCTAssertFalse(asleep.isFirstResponder)
    }

    func testGlobeShowsSystemKeyboardAfterCancellingClosedRowDictation() async throws {
        var sent: [GuestInputFrame] = []
        let fixture = try InlineKeyboardFixture { sent.append($0) }
        defer { fixture.close() }
        try await fixture.waitFor { fixture.responder?.isFirstResponder == true }
        let draft = ScreenDictationDraft(screen: GuestConnectionModel(), originalGrant: UUID()) {
            fixture.setDraft(nil)
        }
        fixture.setDraft(draft)
        func draftField(in view: UIView) -> UITextView? {
            if let field = view as? UITextView, !(field is ScreenKeyboardResponder) { return field }
            return view.subviews.lazy.compactMap(draftField(in:)).first
        }
        try await fixture.waitFor { draftField(in: fixture.window) != nil && fixture.responder?.isFirstResponder == false }
        let localField = try XCTUnwrap(draftField(in: fixture.window))
        let outsidePanel = fixture.touchSurface.convert(CGPoint(x: 12, y: 12), to: fixture.window)
        XCTAssertTrue(fixture.window.hitTest(outsidePanel, with: nil) === fixture.touchSurface,
                      "Screen touches outside the floating draft must still reach the viewer")
        XCTAssertTrue(localField.becomeFirstResponder())
        localField.insertText("Draft")
        fixture.responder?.insertText("a")
        fixture.responder?.afterPendingKeyboardPaste { XCTFail("A remote custom key was accepted while drafting") }
        XCTAssertEqual(localField.text, "Draft")
        XCTAssertTrue(sent.isEmpty)
        draft.onClose()
        try await fixture.waitFor { draftField(in: fixture.window) == nil && fixture.responder?.isFirstResponder == true }
        fixture.openSystem()
        try await fixture.waitFor { fixture.hasVisibleSystemKeyboard && fixture.responder?.isFirstResponder == true }
        fixture.responder?.insertText(JapaneseSample.text("kana.single"))
        XCTAssertEqual(sent, [.text(JapaneseSample.text("kana.single"))])
    }

    func testOneShotCommandClickAndCombinedShiftClickSendAtomicPointerFrames() {
        var sent = [GuestInputFrame]()
        let input = ScreenAccessoryInput { sent.append($0) }
        input.tap(.command)
        XCTAssertTrue(input.showsCommands)
        input.send(.movePointer(x: 0.4, y: 0.6))
        XCTAssertEqual(input.state(of: .command), .once)
        input.send(.click(x: 0.4, y: 0.6))
        XCTAssertFalse(input.showsCommands)
        XCTAssertEqual(input.state(of: .command), .off)
        input.tap(.command)
        input.tap(.shift)
        input.send(.click(x: 0.5, y: 0.2))
        input.send(.click(x: 0.1, y: 0.1))
        XCTAssertEqual(sent, [
            .movePointer(x: 0.4, y: 0.6),
            .modifiedPointer(.click, x: 0.4, y: 0.6, modifiers: [.command]),
            .modifiedPointer(.click, x: 0.5, y: 0.2, modifiers: [.shift, .command]),
            .click(x: 0.1, y: 0.1)
        ])
    }

    func testLockedCommandSpansTabAndShiftClickUntilRelease() {
        var sent = [GuestInputFrame]()
        let input = ScreenAccessoryInput { sent.append($0) }
        input.tap(.command)
        input.tap(.command, count: 2)
        XCTAssertFalse(input.showsCommands)
        XCTAssertEqual(input.state(of: .command), .locked)
        input.send(.key(.tab, modifiers: []))
        input.send(.key(.tab, modifiers: []))
        input.tap(.shift)
        input.send(.click(x: 0.2, y: 0.8))
        input.tap(.command)
        XCTAssertEqual(sent, [.heldModifiers([.command]), .key(.tab, modifiers: []), .key(.tab, modifiers: []),
                              .modifiedPointer(.click, x: 0.2, y: 0.8, modifiers: [.shift]), .heldModifiers([])])
        XCTAssertEqual(input.state(of: .shift), .off)
        XCTAssertEqual(input.state(of: .command), .off)
    }

    func testScreenReleaseClearsEveryModeAndNeverReplaysIntoANewGrant() {
        var sent = [GuestInputFrame]()
        let input = ScreenAccessoryInput { sent.append($0) }
        input.tap(.option)
        input.tap(.option, count: 2)
        input.tap(.command)
        input.tap(.command, count: 2)
        input.tap(.control)
        input.releaseAll()
        input.releaseAll()
        XCTAssertEqual(sent, [.heldModifiers([.option]), .heldModifiers([.option, .command]), .heldModifiers([])])
        for modifier in GuestInputFrame.Modifier.allCases { XCTAssertEqual(input.state(of: modifier), .off) }
        XCTAssertFalse(input.showsCommands)
        input.tap(.shift)
        input.tap(.shift, count: 2)
        input.grantEnded()
        input.send(.key(.tab, modifiers: []))
        XCTAssertEqual(sent.suffix(2), [.heldModifiers([.shift]), .key(.tab, modifiers: [])])
    }

    func testAllNamedActionsUseTheirOwnChordsOrHostMappingsEvenWithKanaComposition() {
        var sent = [GuestInputFrame]()
        let input = ScreenAccessoryInput { sent.append($0) }
        let responder = ScreenKeyboardResponder(frame: .zero, textContainer: nil)
        responder.send = input.send
        responder.configure(enabled: true, softwareKeyboardVisible: true)
        responder.setMarkedText(JapaneseSample.text("kana.reading"), selectedRange: NSRange(location: 2, length: 0))
        let controlKeys: [GuestInputFrame.Key] = [.c, .d, .z, .l, .a, .e, .r, .w]
        let expected: [GuestInputFrame] = [
            .key(.c, modifiers: [.command]), .key(.v, modifiers: [.command]),
            .key(.x, modifiers: [.command]), .key(.z, modifiers: [.command]),
            .key(.z, modifiers: [.shift, .command]), .key(.a, modifiers: [.command]),
            .key(.tab, modifiers: [.command]), .key(.space, modifiers: [.command]),
            .systemAction(.missionControl), .systemAction(.previousDesktop), .systemAction(.nextDesktop),
            .key(.w, modifiers: [.command]),
            .key(.q, modifiers: [.command]), .key(.escape, modifiers: [.option, .command])
        ] + controlKeys.map { .key($0, modifiers: [.control]) }
        for action in ScreenCommand.all {
            input.tap(.command)
            input.performCommand(action.frame)
            XCTAssertEqual(input.state(of: .command), .off)
            XCTAssertFalse(input.showsCommands)
        }
        XCTAssertEqual(sent, expected)
        responder.unmarkText()
        XCTAssertEqual(sent.last, .text(JapaneseSample.text("kana.reading")))
        input.tap(.command)
        responder.insertText("v")
        XCTAssertEqual(sent.last, .key(.v, modifiers: [.command]))
        responder.insertText("v")
        XCTAssertEqual(sent.last, .text("v"))
    }

    func testSystemSwipeTemporarilyReleasesHeldModifiersAndConsumesOneShot() {
        var sent = [GuestInputFrame]()
        let input = ScreenAccessoryInput { sent.append($0) }
        input.tap(.shift, count: 2)
        input.tap(.command)
        input.send(.systemAction(.previousDesktop))
        XCTAssertEqual(sent, [.heldModifiers([.shift]), .heldModifiers([]), .systemAction(.previousDesktop),
                              .heldModifiers([.shift])])
        XCTAssertEqual(input.state(of: .shift), .locked)
        XCTAssertEqual(input.state(of: .command), .off)
        XCTAssertFalse(input.showsCommands)
    }

    func testHiddenSoftwareKeyboardKeepsResponderAndPermissionControlsInput() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let controller = UIViewController()
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; previous?.makeKey() }

        let responder = ScreenKeyboardResponder(frame: .zero, textContainer: nil)
        var sent = [GuestInputFrame]()
        var keyboardVisibility = [Bool]()
        var dismissals = 0
        responder.send = { sent.append($0) }
        responder.onKeyboardVisibilityChange = { keyboardVisibility.append($0) }
        responder.onSoftwareKeyboardDismissed = { dismissals += 1 }
        controller.view.addSubview(responder)
        responder.configure(enabled: true, softwareKeyboardVisible: false)
        XCTAssertTrue(responder.isFirstResponder)
        XCTAssertEqual(responder.inputView?.bounds.height, 0)
        XCTAssertFalse(keyboardVisibility.contains(true))
        responder.insertText("a")
        responder.configure(enabled: true, softwareKeyboardVisible: true)
        XCTAssertNil(responder.inputView)
        XCTAssertTrue(responder.isFirstResponder)
        let keyboardFrame = CGRect(x: 0, y: window.bounds.midY, width: window.bounds.width, height: window.bounds.height / 2)
        NotificationCenter.default.post(name: UIResponder.keyboardDidShowNotification, object: scene.screen,
                                        userInfo: [UIResponder.keyboardFrameEndUserInfoKey: keyboardFrame])
        XCTAssertEqual(keyboardVisibility.last, true)
        // iPadOS can issue hide notifications while changing to its floating keyboard.
        let floatingFrame = CGRect(x: window.bounds.midX - 100, y: window.bounds.midY,
                                   width: 200, height: 150)
        let floatingInfo = [UIResponder.keyboardFrameEndUserInfoKey: window.convert(floatingFrame, to: scene.screen.coordinateSpace)]
        NotificationCenter.default.post(name: UIResponder.keyboardWillHideNotification, object: scene.screen, userInfo: floatingInfo)
        NotificationCenter.default.post(name: UIResponder.keyboardDidHideNotification, object: scene.screen)
        XCTAssertEqual(dismissals, 0)
        NotificationCenter.default.post(name: UIResponder.keyboardWillHideNotification, object: scene.screen)
        NotificationCenter.default.post(name: UIResponder.keyboardDidHideNotification, object: scene.screen, userInfo: floatingInfo)
        XCTAssertEqual(dismissals, 0)
        NotificationCenter.default.post(name: UIResponder.keyboardWillHideNotification, object: scene.screen)
        NotificationCenter.default.post(name: UIResponder.keyboardDidChangeFrameNotification, object: scene.screen, userInfo: floatingInfo)
        NotificationCenter.default.post(name: UIResponder.keyboardDidHideNotification, object: scene.screen)
        XCTAssertEqual(dismissals, 0)
        XCTAssertEqual(keyboardVisibility.last, true)
        NotificationCenter.default.post(name: UIResponder.keyboardWillHideNotification, object: scene.screen)
        responder.configure(enabled: false, softwareKeyboardVisible: false)
        responder.configure(enabled: true, softwareKeyboardVisible: true, presentationRequest: UUID())
        NotificationCenter.default.post(name: UIResponder.keyboardDidHideNotification, object: scene.screen)
        XCTAssertEqual(dismissals, 0, "Finishing an older keyboard dismissal must not close a fresh request")
        NotificationCenter.default.post(name: UIResponder.keyboardDidShowNotification, object: scene.screen,
                                        userInfo: [UIResponder.keyboardFrameEndUserInfoKey: keyboardFrame])
        NotificationCenter.default.post(name: UIResponder.keyboardWillHideNotification, object: scene.screen)
        NotificationCenter.default.post(name: UIResponder.keyboardDidHideNotification, object: scene.screen)
        XCTAssertEqual(dismissals, 1, "Closing the standard software keyboard clears its display request")
        responder.configure(enabled: true, softwareKeyboardVisible: true, presentationRequest: UUID())
        NotificationCenter.default.post(name: UIResponder.keyboardDidShowNotification, object: scene.screen, userInfo: floatingInfo)
        let hiddenFrame = floatingFrame.offsetBy(dx: 0, dy: window.bounds.height)
        let hiddenInfo = [UIResponder.keyboardFrameEndUserInfoKey: window.convert(hiddenFrame, to: scene.screen.coordinateSpace)]
        NotificationCenter.default.post(name: UIResponder.keyboardWillHideNotification, object: scene.screen, userInfo: hiddenInfo)
        NotificationCenter.default.post(name: UIResponder.keyboardDidHideNotification, object: scene.screen, userInfo: hiddenInfo)
        XCTAssertEqual(dismissals, 2, "A floating keyboard that actually leaves the window closes its display request")
        responder.configure(enabled: true, softwareKeyboardVisible: false)
        NotificationCenter.default.post(name: UIResponder.keyboardDidHideNotification, object: scene.screen)
        XCTAssertEqual(dismissals, 2)
        XCTAssertEqual(keyboardVisibility.last, false)
        XCTAssertTrue(responder.isFirstResponder)
        responder.deleteBackward()
        responder.insertText("\n")
        XCTAssertEqual(sent, [.text("a"), .key(.backspace, modifiers: []), .key(.returnKey, modifiers: [])])
        responder.configure(enabled: false, softwareKeyboardVisible: true)
        XCTAssertFalse(responder.isFirstResponder)
        responder.insertText("b")
        responder.deleteBackward()
        XCTAssertEqual(sent.count, 3)
    }

    func testMarkedTextIsSentOnceOnCommitAndDiscardedOnRevocation() {
        let responder = ScreenKeyboardResponder(frame: .zero, textContainer: nil)
        var sent = [GuestInputFrame]()
        responder.send = { sent.append($0) }
        responder.configure(enabled: true, softwareKeyboardVisible: true)
        responder.setMarkedText(JapaneseSample.text("country.reading"), selectedRange: NSRange(location: 1, length: 0))
        responder.setMarkedText(JapaneseSample.text("country.name"), selectedRange: NSRange(location: 2, length: 0))
        XCTAssertEqual(sent, [])
        responder.unmarkText()
        XCTAssertEqual(sent, [.text(JapaneseSample.text("country.name"))])
        responder.setMarkedText(JapaneseSample.text("kana.uncommitted"), selectedRange: NSRange(location: 3, length: 0))
        responder.configure(enabled: false, softwareKeyboardVisible: false)
        responder.unmarkText()
        XCTAssertEqual(sent, [.text(JapaneseSample.text("country.name"))])
    }

    func testSwitchingBetweenRepeatAndSystemLayoutsCommitsMarkedTextOnce() {
        let responder = ScreenKeyboardResponder(frame: .zero, textContainer: nil)
        var sent: [GuestInputFrame] = []
        responder.send = { sent.append($0) }
        responder.configure(enabled: true, softwareKeyboardVisible: true, prefersLetterRepeat: true)
        XCTAssertEqual(responder.inputView?.bounds.height, 0)
        responder.configure(enabled: true, softwareKeyboardVisible: true, prefersLetterRepeat: false)
        XCTAssertNil(responder.inputView)
        responder.setMarkedText(JapaneseSample.text("kana.reading"), selectedRange: NSRange(location: 2, length: 0))
        XCTAssertTrue(sent.isEmpty)
        responder.configure(enabled: true, softwareKeyboardVisible: true, prefersLetterRepeat: true)
        XCTAssertEqual(responder.inputView?.bounds.height, 0)
        XCTAssertEqual(sent, [.text(JapaneseSample.text("kana.reading"))])
        responder.configure(enabled: true, softwareKeyboardVisible: false, prefersLetterRepeat: true)
        XCTAssertEqual(responder.inputView?.bounds.height, 0)
        responder.configure(enabled: false, softwareKeyboardVisible: true, prefersLetterRepeat: true)
        responder.insertText("a")
        XCTAssertEqual(sent, [.text(JapaneseSample.text("kana.reading"))])
    }

    func testStandardScreenKeyboardActuallyAppearsAfterClosedAndCustomRows() async throws {
        let fixture = try InlineKeyboardFixture { _ in }
        defer { fixture.close() }
        try await fixture.waitFor { fixture.responder?.isFirstResponder == true }
        fixture.openSystem()
        try await fixture.waitFor { fixture.systemKeyboardReportedVisible && fixture.hasVisibleSystemKeyboard }
        fixture.openCustom()
        _ = try await fixture.presentedKeyboard()
        try await fixture.waitFor { !fixture.hasVisibleSystemKeyboard }
        fixture.openSystem()
        try await fixture.waitFor { fixture.systemKeyboardReportedVisible && fixture.hasVisibleSystemKeyboard }
    }

    func testInlineKeyboardReopensWithOneGrantAndIgnoresSystemHide() async throws {
        var sent: [GuestInputFrame] = []
        let fixture = try InlineKeyboardFixture { sent.append($0) }
        defer { fixture.close() }
        fixture.openSystem()
        try await fixture.waitFor {
            fixture.responder?.isFirstResponder == true && fixture.responder?.inputView == nil
        }
        NotificationCenter.default.post(name: UIResponder.keyboardDidShowNotification,
                                        object: fixture.window.windowScene?.screen,
                                        userInfo: [UIResponder.keyboardFrameEndUserInfoKey: fixture.window.bounds])
        weak var firstKeyboard: ScreenRepeatKeyboard?
        for cycle in 1...3 {
            fixture.openCustom()
            let keyboard = try await fixture.presentedKeyboard()
            if cycle == 1 {
                firstKeyboard = keyboard
            } else {
                XCTAssertTrue(keyboard === firstKeyboard, "Reopening the viewer keyboard reuses the loaded keys")
            }
            let web = try XCTUnwrap(keyboard.subviews.compactMap { $0 as? WKWebView }.first)
            let responder = try XCTUnwrap(fixture.responder)
            XCTAssertTrue(keyboard.window === responder.window)
            XCTAssertTrue(responder.isFirstResponder)
            XCTAssertEqual(responder.inputView?.bounds.height, 0)
            NotificationCenter.default.post(name: UIResponder.keyboardDidHideNotification,
                                            object: fixture.window.windowScene?.screen)
            try await web.evaluateJavaScript("document.querySelector('[data-key=c]').click()")
            XCTAssertEqual(sent, Array(repeating: .key(.c, modifiers: []), count: cycle))
            try await web.evaluateJavaScript("document.querySelector('[data-key=Hide]').click()")
            try await fixture.waitFor { keyboard.window == nil }
            XCTAssertTrue(responder.isFirstResponder)
        }
    }

    func testHostedInlineKeyboardKeepsSpaceAndCommandHittableAndFollowsPendingPaste() async throws {
        var sent: [GuestInputFrame] = []
        let fixture = try InlineKeyboardFixture { sent.append($0) }
        defer { fixture.close() }
        fixture.openCustom()
        let keyboard = try await fixture.presentedKeyboard()
        let window = fixture.window
        let responder = try XCTUnwrap(fixture.responder)
        let web = try XCTUnwrap(keyboard.subviews.compactMap { $0 as? WKWebView }.first)
        XCTAssertTrue(keyboard.window === window, "Custom keys must be inside the same app window as the shared display")
        XCTAssertTrue(responder.isFirstResponder)

        func tap(_ name: String) async throws {
            _ = try await web.callAsyncJavaScript("document.querySelector('[data-key=' + name + ']').click();",
                                                  arguments: ["name": name], in: nil, contentWorld: .page)
        }
        let readyHeight = keyboard.intrinsicContentSize.height
        func waitForHeight(_ condition: (CGFloat) -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(4)
            while !condition(keyboard.bounds.height) && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertTrue(condition(keyboard.bounds.height), "Hosted height \(keyboard.bounds.height)")
        }
        try await waitForHeight { $0 >= readyHeight - 1 }

        let snapshot = try await web.callAsyncJavaScript("""
            const keys = [...document.querySelectorAll('#terminal-custom-keys button')];
            const frames = ['Command','Space'].map(name => {
                const box = keys.find(key => key.dataset.key === name).getBoundingClientRect();
                return [box.x, box.y, box.width, box.height];
            });
            const wrapper = document.getElementById('terminal-keyboard');
            return {frames, geometry: [innerWidth, innerHeight, visualViewport.width,
                    ...['--key-left','--key-right','--key-pitch'].map(n => wrapper.style.getPropertyValue(n))].join('/'),
                    canToggle: keys.some(key => key.dataset.key === 'NumberRow'),
                    full: document.getElementById('terminal-custom-keys').dataset.full === 'true'};
            """, arguments: [:], in: nil, contentWorld: .page)
        let report = try XCTUnwrap(snapshot as? [String: Any])
        let frames = try XCTUnwrap(report["frames"] as? [[Double]])
        XCTAssertEqual(frames.count, 2)
        let usable = window.safeAreaLayoutGuide.layoutFrame.insetBy(dx: -1, dy: -1)
        for frame in frames {
            XCTAssertEqual(frame.count, 4)
            let local = CGRect(x: frame[0], y: frame[1], width: frame[2], height: frame[3])
            XCTAssertGreaterThan(local.width, 12, "Rendered geometry \(report["geometry"] ?? "")")
            XCTAssertGreaterThan(local.height, 0)
            XCTAssertTrue(web.bounds.insetBy(dx: -1, dy: -1).contains(local), "Key \(local) clipped in \(web.bounds), keyboard \(keyboard.bounds), intrinsic \(keyboard.intrinsicContentSize)")
            let converted = web.convert(local, to: window)
            XCTAssertTrue(usable.contains(converted), "Key \(converted) outside safe area \(usable)")
            let point = CGPoint(x: converted.midX, y: converted.midY)
            XCTAssertTrue(window.hitTest(point, with: nil)?.isDescendant(of: keyboard) == true,
                          "The displayed key must receive touches at \(point)")
        }
        try await tap("Command")
        try await tap("c")
        XCTAssertEqual(sent, [.key(.c, modifiers: [.command])])
        if report["canToggle"] as? Bool == true {
            let oldHeight = keyboard.bounds.height
            let wasFull = try XCTUnwrap(report["full"] as? Bool)
            try await tap("NumberRow")
            try await waitForHeight { wasFull ? $0 < oldHeight - 10 : $0 > oldHeight + 10 }
        }
        XCTAssertTrue(responder.isFirstResponder)
        responder.insertText("x\ny\nz")
        try await tap("v")
        let expected: [GuestInputFrame] = [.key(.c, modifiers: [.command]), .text("x"),
                                           .key(.returnKey, modifiers: []), .text("y"),
                                           .key(.returnKey, modifiers: []), .text("z"), .key(.v, modifiers: [])]
        try await fixture.waitFor { sent == expected }
        fixture.setEnabled(false)
        try await fixture.waitFor { keyboard.window == nil && !responder.isFirstResponder }
        try await tap("v")
        XCTAssertEqual(sent, expected)
        fixture.setEnabled(true)
        let restored = try await fixture.presentedKeyboard()
        XCTAssertTrue(restored === keyboard)
        XCTAssertFalse(fixture.hasVisibleSystemKeyboard)
        try await tap("v")
        try await fixture.waitFor { sent == expected + [.key(.v, modifiers: [])] }
    }

    func testTopRowFlickDrawsOverTheSharedScreenWithoutMovingItOrCatchingItsTouches() async throws {
        let fixture = try InlineKeyboardFixture { _ in }
        defer { fixture.close() }
        let surface = fixture.touchSurface
        surface.backgroundColor = .magenta
        fixture.openCustom()
        let keyboard = try await fixture.presentedKeyboard()
        try await fixture.waitFor { abs(keyboard.bounds.height - keyboard.intrinsicContentSize.height) < 1 }
        let window = fixture.window
        let web = try XCTUnwrap(keyboard.subviews.compactMap { $0 as? WKWebView }.first)
        let video = surface.convert(surface.bounds, to: window)
        let deck = keyboard.convert(keyboard.bounds, to: window)
        let tile = try await web.callAsyncJavaScript("""
            const row = document.getElementById('terminal-custom-keys').firstElementChild;
            const key = row.querySelector('[data-up], [data-down]');
            const box = key.getBoundingClientRect();
            const point = {pointerId:17, pointerType:'touch', button:0, bubbles:true, cancelable:true,
                clientX:box.x + box.width / 2, clientY:box.y + box.height / 2};
            key.dispatchEvent(new PointerEvent('pointerdown', point));
            key.dispatchEvent(new PointerEvent('pointermove', {...point, clientY:point.clientY - 40}));
            const tile = key.querySelector('.key-flick-preview').getBoundingClientRect();
            await new Promise(done => requestAnimationFrame(() => requestAnimationFrame(done)));
            return [tile.x, tile.y, tile.width, tile.height];
            """, arguments: [:], in: nil, contentWorld: .page)
        let frame = try XCTUnwrap(tile as? [CGFloat])
        XCTAssertEqual(frame.count, 4)
        guard frame.count == 4 else { return }
        let box = CGRect(x: frame[0], y: frame[1], width: frame[2], height: frame[3])
        XCTAssertTrue(web.bounds.contains(box), "The entire preview fits in the WebKit viewport")
        let painted = web.convert(box, to: window)
        XCTAssertLessThan(painted.midY, deck.minY)
        let center = CGPoint(x: painted.midX, y: painted.midY)
        XCTAssertTrue(video.contains(center))
        XCTAssertTrue(window.hitTest(center, with: nil)?.isDescendant(of: surface) == true)
        XCTAssertEqual(surface.convert(surface.bounds, to: window), video)
        XCTAssertEqual(keyboard.convert(keyboard.bounds, to: window), deck)

        // Sample the app window to catch native/SwiftUI clipping outside the keyboard.
        // WebKit's own snapshot alone cannot detect an ancestor clipping the rendered page.
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 6, height: 6), format: format)
        func screenPixels() -> Data {
            renderer.pngData { context in
                context.cgContext.translateBy(x: -floor(center.x) + 3, y: -floor(center.y) + 3)
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
        }
        let visible = screenPixels()
        _ = try await web.callAsyncJavaScript("""
            const key = document.querySelector('#terminal-custom-keys [data-preview]');
            key.dispatchEvent(new PointerEvent('pointercancel', {pointerId:17, bubbles:true}));
            await new Promise(done => requestAnimationFrame(() => requestAnimationFrame(done)));
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertNotEqual(visible, screenPixels(), "The visible preview covers the shared screen while held")
    }

    func testKeyboardInsetsExcludeOnlyOcclusionsAcrossTheActualKeys() {
        let keyboard = CGRect(x: 0, y: 350, width: 466, height: 328)
        let outerSafe = CGRect(x: 0, y: 0, width: 383, height: 644)
        let camera = CGRect(x: 402, y: 8, width: 48, height: 66)
        func insets(_ keyboard: CGRect, _ safe: CGRect, _ edge: UIRectEdge, _ cutouts: [CGRect]) -> UIEdgeInsets {
            TerminalKeyboardInsets.resolve(keyboard: keyboard, safeFrame: safe, cameraEdge: edge, occlusions: cutouts)
        }
        XCTAssertEqual(insets(keyboard, outerSafe, .right, [camera]), UIEdgeInsets(top: 0, left: 0, bottom: 34, right: 0))
        let crossingRight = CGRect(x: 420, y: 340, width: 40, height: 30)
        XCTAssertEqual(insets(keyboard, outerSafe, .right, [camera, crossingRight]).right, 46)
        let leftSafe = CGRect(x: 83, y: 0, width: 383, height: 644)
        let crossingLeft = CGRect(x: 6, y: 340, width: 40, height: 30)
        XCTAssertEqual(insets(keyboard, leftSafe, .left, [crossingLeft]).left, 46)

        let landscape = CGRect(x: 0, y: 180, width: 874, height: 222)
        let phoneSafe = CGRect(x: 59, y: 0, width: 756, height: 381)
        XCTAssertEqual(insets(landscape, phoneSafe, [], []), UIEdgeInsets(top: 0, left: 59, bottom: 21, right: 59))
        let insetPanel = landscape.insetBy(dx: 59, dy: 0)
        XCTAssertEqual(insets(insetPanel, phoneSafe, [], []), UIEdgeInsets(top: 0, left: 0, bottom: 21, right: 0))
    }

    func testMountedScreenKeyboardMatchesTerminalWidthOnDuoOuterAndIPhonePortrait() async throws {
        let keyboard = try RepeatKeyboardWindow { _ in }
        defer { keyboard.close() }
        let size = keyboard.window.bounds.size
        let outer = abs(size.width - 466) <= 1 && abs(size.height - 678) <= 1
        guard outer || (size.width <= 449 && size.width < size.height) else {
            throw XCTSkip("This comparison uses the portrait Duo outer or standard iPhone layouts")
        }
        try await keyboard.waitUntilReady()
        var numberRowModes = Set<String>()
        for _ in 0..<2 {
            let report = try await keyboard.run("""
                const positions = keys => [...keys.querySelectorAll('button')].map(b => {
                    const {left,right,width,height} = b.getBoundingClientRect();
                    return {key:b.dataset.key,left,right,width,height};
                });
                const visible = positions(custom);
                const x = key => visible.find(b => b.key === key);
                const toggle = x('NumberRow');
                const q = x('q');
                const result = {family:custom.dataset.family, full:custom.dataset.full,
                                qWidth:q.width, qHeight:q.height, end:toggle.right,
                                command:x('Command') !== undefined};
                // Compare against a second terminal rendering at the same app-window width.
                const wrapper = document.createElement('div');
                const terminal = document.createElement('div');
                wrapper.append(terminal);
                const expected = TerminalKeyboardLayout.render(terminal, null, {
                    width, height, viewportWidth:width, safeInsets:{left:0,right:0,bottom:bottomInset},
                    full:custom.dataset.full === 'true'
                });
                result.terminalFamily = expected.family;
                result.terminalWidth = parseFloat(wrapper.style.getPropertyValue('--key-pitch')) -
                                       parseFloat(wrapper.style.getPropertyValue('--key-gap'));
                return result;
                """, arguments: ["width": size.width, "height": size.height,
                                  "bottomInset": keyboard.window.safeAreaInsets.bottom])
            let result = try XCTUnwrap(report as? [String: Any])
            numberRowModes.insert(try XCTUnwrap(result["full"] as? String))
            let expectedFamily = outer ? "c12" : "c10"
            XCTAssertEqual(result["family"] as? String, expectedFamily)
            XCTAssertEqual(result["family"] as? String, result["terminalFamily"] as? String)
            XCTAssertTrue(result["command"] as? Bool == true)
            let columns: CGFloat = outer ? 12 : 10
            let expectedWidth = (size.width - 8 - (columns - 1) * 5) / columns
            let actualWidth = try XCTUnwrap(result["qWidth"] as? CGFloat)
            XCTAssertEqual(actualWidth, expectedWidth, accuracy: 0.5)
            XCTAssertEqual(actualWidth, try XCTUnwrap(result["terminalWidth"] as? CGFloat), accuracy: 0.5)
            XCTAssertEqual(try XCTUnwrap(result["qHeight"] as? CGFloat), outer ? 40 : 42, accuracy: 0.5)
            XCTAssertEqual(try XCTUnwrap(result["end"] as? CGFloat), size.width - 4, accuracy: 1)
            try await keyboard.tap("NumberRow")
        }
        XCTAssertEqual(numberRowModes, ["true", "false"])
    }

    func testSharedLayoutsCarveExactlyOneCommandOutOfAWideSpace() async throws {
        let keyboard = try RepeatKeyboardWindow { _ in }
        defer { keyboard.close() }
        try await keyboard.waitUntilReady()
        let failures = try await keyboard.run(#"""
            const failures = [];
            const screens = window.jikaKeyboardSpec.screens;
            for (const device of ['iphone', 'duo-outer', 'duo-inner', 'ipad']) {
                for (const orientation of ['portrait', 'landscape']) {
                    const id = device + '-' + orientation;
                    if (!screens.some(screen => screen.id === id)) failures.push('missing reference ' + id);
                }
            }
            const closed = document.getElementById('terminal-closed-keys');
            function snapshot(screen, full, sharing) {
                const {width, height, pad} = screen;
                custom.parentElement.style.width = width + 'px';
                TerminalKeyboardLayout.render(custom, closed, {width, height, viewportWidth:width, full, isPad:screen.id.startsWith('ipad-'),
                    safeInsets:{left:pad.side, right:pad.side, bottom:pad.bottom}, screenSharing:sharing});
                for (const shifted of [true, false]) {
                    TerminalKeyboardLayout.paintShiftLabels(custom, shifted);
                    for (const button of custom.querySelectorAll('button[data-key]')) {
                        const name = button.dataset.key;
                        if (!/^[a-z0-9]$/.test(name)) continue;
                        const key = button.getBoundingClientRect();
                        const label = button.querySelector('.key-label').getBoundingClientRect();
                        const dx = (label.left + label.right - key.left - key.right) / 2;
                        const dy = (label.top + label.bottom - key.top - key.bottom) / 2;
                        if (Math.abs(dx) > 0.05 || Math.abs(dy - 1) > 0.05) {
                            failures.push([screen.id, full, sharing, shifted, name, 'label offset', dx, dy].join(' '));
                        }
                    }
                }
                return Array.from(custom.children, row => Array.from(row.children, button => {
                    const frame = button.getBoundingClientRect();
                    if (button.dataset.key === 'Space' && button.querySelector('.key-label').textContent !== '␣') {
                        failures.push(screen.id + (full ? ' full' : ' compact') +
                                      (sharing ? ' screen' : ' terminal') + ' space label');
                    }
                    return {name:button.dataset.key, x:frame.left, width:frame.width,
                            units:Number(button.style.getPropertyValue('--key-units') || 1)};
                }));
            }
            for (const screen of screens) {
                for (const full of [false, true]) {
                    const original = snapshot(screen, full, false);
                    const shared = snapshot(screen, full, true);
                    const id = screen.id + (full ? ' full' : ' compact');
                    if (custom.dataset.family !== screen.family || original.length !== shared.length) {
                        failures.push(id + ' family/row count'); continue;
                    }
                    // At most one Space is shortened, even on the split keyboard.
                    let inserted = false;
                    for (const [i, row] of original.entries()) {
                        const next = shared[i];
                        let j = 0;
                        for (const before of row) {
                            if (!inserted && before.name === 'Space' && before.units >= 2) {
                                const cmd = next[j++], space = next[j++];
                                const gap = screen.gap;
                                const unit = (before.width + gap) / before.units - gap;
                                if (cmd?.name !== 'Command' || space?.name !== 'Space' || cmd.units !== 1 ||
                                    space.units !== before.units - 1 || Math.abs(cmd.width - unit) > 1 ||
                                    Math.abs(cmd.x - before.x) > 1 || Math.abs(space.x - cmd.x - cmd.width - gap) > 1 ||
                                    Math.abs(space.x + space.width - before.x - before.width) > 1) {
                                    failures.push(id + ' Command and Space geometry');
                                }
                                inserted = true;
                            } else {
                                const after = next[j++];
                                if (after?.name !== before.name || Math.abs(after.x - before.x) > 1 ||
                                    Math.abs(after.width - before.width) > 1) failures.push(id + ' ' + before.name);
                            }
                        }
                        if (j !== next.length) failures.push(id + ' extra keys in row ' + i);
                    }
                    if (!inserted) failures.push(id + ' missing wide Space');
                }
            }
            return failures;
            """#)
        XCTAssertEqual(failures as? [String], [])
    }

    func testPhoneLandscapeScreenKeyboardMatchesDuoInnerPortrait() async throws {
        let keyboard = try RepeatKeyboardWindow { _ in }
        defer { keyboard.close() }
        try await keyboard.waitUntilReady()
        let failures = try await keyboard.run(#"""
            const issues = [];
            const describeRows = () => Array.from(custom.children, row => Array.from(row.children, button => [
                button.dataset.key, button.dataset.up || '', button.dataset.down || '',
                Number(button.style.getPropertyValue('--key-units') || 1)
            ]));
            let session = 100;
            function render(width, height, left, right, full) {
                custom.parentElement.style.width = width + 'px';
                screenKeyboard.configure({session:++session, width, height, viewportWidth:width, isPhone:true,
                    portraitFull:full, landscapeFull:full, enabled:true, screenSharing:true,
                    safeInsets:{left, right, bottom:21}});
                return describeRows();
            }
            for (const full of [false, true]) {
                const expected = render(669, 951, 10, 10, full);
                if (custom.dataset.family !== 'c15' || expected.length !== (full ? 4 : 3)) {
                    issues.push('Duo inner portrait family or row count');
                }
                for (const [width, height, left, right] of [[874,402,59,59], [956,440,62,50], [667,375,46,46]]) {
                    const actual = render(width, height, left, right, full);
                    const label = width + ' landscape ' + (full ? 'full' : 'compact');
                    if (custom.dataset.family !== 'c15' || JSON.stringify(expected) !== JSON.stringify(actual)) {
                        issues.push(label + ' key order, width units or flicks');
                    }
                    const pitch = (width - left - right + 4) / 15;
                    const q = key('q').getBoundingClientRect();
                    const command = key('Command').getBoundingClientRect();
                    const space = key('Space').getBoundingClientRect();
                    if (Math.abs(q.width - (pitch - 4)) > 1 || Math.abs(q.height - 32) > 1 ||
                        Math.abs(space.left - command.right - 4) > 1) issues.push(label + ' key geometry');
                    tap('NumberRow');
                    if (custom.dataset.full !== String(!full)) issues.push(label + ' number row toggle');
                }
            }
            return issues;
            """#)
        XCTAssertEqual(failures as? [String], [])
    }

    func testModifierKeysKeepTheirSlotsAcrossOrientationsAndKeyboardModes() async throws {
        let keyboard = try RepeatKeyboardWindow { _ in }
        defer { keyboard.close() }
        try await keyboard.waitUntilReady()
        let failures = try await keyboard.run(#"""
            const issues = [];
            const screens = window.jikaKeyboardSpec.screens;
            const iphone = id => screens.find(screen => screen.id === 'iphone-' + id);
            const displays = [...screens,
                {...iphone('portrait'), id:'Pro Max portrait', width:440, height:956},
                {...iphone('landscape'), id:'Pro Max landscape', width:956, height:440}];
            const modifiers = new Set(['Ctrl', 'Shift', 'Alt']);
            for (const screen of displays) for (const full of [false,true]) for (const screenSharing of [false,true]) {
                const {width,height,pad} = screen;
                custom.parentElement.style.width = width + 'px';
                TerminalKeyboardLayout.render(custom, null, {width, height, viewportWidth:width, full, screenSharing,
                    safeInsets:{left:pad.side,right:pad.side,bottom:pad.bottom}});
                const id = [screen.id, full ? 'full' : 'compact', screenSharing ? 'screen' : 'terminal'].join(' ');
                if (custom.dataset.family !== screen.family) issues.push(id + ' family: ' + custom.dataset.family);
                // Each pair identifies a modifier and its right-hand neighbor in its own row.
                // On the screen keyboard Command occupies part of Space's original slot.
                const observed = [...custom.children].map(row => {
                    const buttons = [...row.children].filter(button => button.dataset.key !== 'Command');
                    return buttons.flatMap((button, index) => {
                        if (!modifiers.has(button.dataset.key)) return [];
                        const name = button.dataset.key;
                        const next = buttons[index+1]?.dataset.key;
                        if (name === 'Ctrl' && button.dataset.down !== (screen.family === 'c19' ? undefined : 'Alt')) {
                            issues.push(id + ' Ctrl/Alt assignment before ' + next);
                        }
                        if (screen.family === 'c16' && name === 'Ctrl' && next === 'Space' &&
                            button.style.getPropertyValue('--key-units') !== '1.5') issues.push(id + ' left Ctrl width');
                        return [name + '/' + next];
                    }).join(' ');
                }).filter(Boolean);
                const expected = {
                    c10: [full ? 'Ctrl/Space Shift/Left' : 'Ctrl/Shift Shift/PagePad'],
                    c12: ['Shift/z', 'Ctrl/Space Ctrl/Left'],
                    c15: ['Shift/Ctrl Ctrl/a'],
                    c16: ['Shift/Hide Ctrl/Enter', 'Ctrl/Space'],
                    c19: ['Shift/Ctrl Ctrl/Alt Alt/a Ctrl/Up']
                }[screen.family];
                if (observed.join(';') !== expected.join(';')) issues.push(id + ': ' + observed.join(';'));
            }
            return issues;
            """#)
        XCTAssertEqual(failures as? [String], [])
    }

    func testLeftAndRightControlShareOneHoldOnTheScreenKeyboard() async throws {
        var sent = [GuestInputFrame]()
        let keyboard = try RepeatKeyboardWindow { sent.append($0) }
        defer { keyboard.close() }
        try await keyboard.waitUntilReady()
        try await keyboard.run(#"""
            TerminalKeyboardLayout.render(custom, null, {width:466, height:678, viewportWidth:466, full:false,
                screenSharing:true, safeInsets:{left:4,right:4,bottom:34}});
            const controls = custom.querySelectorAll('[data-key=Ctrl]');
            const press = (index,type) => controls[index].dispatchEvent(new PointerEvent(type, {
                button:0, pointerType:'touch', pointerId:index+1, bubbles:true, cancelable:true
            }));
            press(0,'pointerdown'); tap('c');
            press(1,'pointerdown'); press(0,'pointerup'); tap('a');
            press(1,'pointerup'); tap('e');
            """#)
        XCTAssertEqual(sent, [.heldModifiers([.control]), .key(.c, modifiers: [.control]),
                              .key(.a, modifiers: [.control]), .heldModifiers([]), .key(.e, modifiers: [])])
        XCTAssertEqual(keyboard.input.state(of: .control), .off)
    }

    func testCommandCopiesPastesAndModifiesClickWithoutOpeningPalette() async throws {
        var sent = [GuestInputFrame]()
        let keyboard = try RepeatKeyboardWindow { sent.append($0) }
        defer { keyboard.close() }
        try await keyboard.waitUntilReady()
        try await keyboard.tap("Command")
        XCTAssertEqual(keyboard.input.state(of: .command), .once)
        XCTAssertFalse(keyboard.input.showsCommands)
        try await keyboard.tap("c")
        try await keyboard.tap("Command")
        try await keyboard.tap("v")
        try await keyboard.tap("v")
        try await keyboard.tap("Command")
        keyboard.input.send(.click(x: 0.3, y: 0.7))
        XCTAssertEqual(sent, [
            .key(.c, modifiers: [.command]), .key(.v, modifiers: [.command]), .key(.v, modifiers: []),
            .modifiedPointer(.click, x: 0.3, y: 0.7, modifiers: [.command])
        ])
        XCTAssertEqual(keyboard.input.state(of: .command), .off)

        try await keyboard.tap("Space")
        try await keyboard.tap("Command")
        try await keyboard.tap("Command")
        XCTAssertEqual(keyboard.input.state(of: .command), .locked)
        XCTAssertFalse(keyboard.input.showsCommands)
        try await keyboard.tap("Tab")
        try await keyboard.tap("Command")
        XCTAssertEqual(sent.suffix(3), [.heldModifiers([.command]), .key(.tab, modifiers: []), .heldModifiers([])])
    }

    func testOldKeyboardPanelCannotReleaseNewPanelsControls() {
        var sent = [GuestInputFrame]()
        let input = ScreenAccessoryInput { sent.append($0) }
        let first = UUID(), second = UUID()
        input.setHeldControls(.init(keys: [.w]), owner: first)
        input.setHeldControls(.init(keys: [.d]), owner: second)
        input.releaseAll(from: first)
        input.setHeldControls(.init(), owner: first)
        input.releaseAll(from: second)
        XCTAssertEqual(sent, [.heldControls(.init(keys: [.w])), .heldControls(.init()),
                              .heldControls(.init(keys: [.d])), .heldControls(.init())])
    }

    func testImportedScreenLayoutSendsJISPhysicalKeysAndReleasesPressedKeysOnSwitch() async throws {
        var sent = [GuestInputFrame]()
        let keyboard = try RepeatKeyboardWindow { sent.append($0) }
        defer { keyboard.close() }
        try await keyboard.waitUntilReady()
        let currentSlot = try await keyboard.run("""
            return {device:custom.dataset.device, orientation:custom.dataset.orientation === 'portrait' ? 'vertical' : 'horizontal',
                compact:{startPage:'keys'}, full:{startPage:'keys'}, pages:{keys:{heightPercent:25,size:[3,1],keys:[
                    {id:'eisu',label:'Eisu',rect:[0,0,1,1],tap:{key:'Lang2'},longPress:{app:'hideKeyboard'}},
                    {id:'kana',label:'Kana',rect:[1,0,1,1],tap:{key:'Lang1'}},
                    {id:'forward',label:'W',rect:[2,0,1,1],press:{key:'KeyW'}}]}}};
            """)
        let data = try JSONSerialization.data(withJSONObject: ["version": 1, "name": "Test", "layouts": [try XCTUnwrap(currentSlot as? [String: Any])]])
        keyboard.view.setKeyboardDefinition(try KeyboardLayoutFile(data: data).definition, supportsDefinitionInput: true)
        try await keyboard.run("""
            for (const id of ['eisu','kana']) custom.querySelector('[data-definition-key="'+id+'"]').click();
            const w = custom.querySelector('[data-definition-key="forward"]');
            w.dispatchEvent(new PointerEvent('pointerdown', {pointerId:1, pointerType:'touch', bubbles:true, cancelable:true}));
            """)
        XCTAssertEqual(sent, [.key(.jisEisu, modifiers: []), .key(.jisKana, modifiers: []), .heldControls(.init(keys: [.w]))])
        keyboard.view.setKeyboardDefinition(nil)
        XCTAssertEqual(sent.last, .heldControls(.init()))
    }

    func testRepeatKeyboardSendsHostInputSourceShortcutAndRomajiAsKeystrokes() async throws {
        var sent = [GuestInputFrame]()
        let keyboard = try RepeatKeyboardWindow { sent.append($0) }
        defer { keyboard.close() }
        try await keyboard.waitUntilReady()
        try await keyboard.tap("Ctrl")
        try await keyboard.tap("Space")
        XCTAssertEqual(keyboard.input.state(of: .control), .off)
        for character in "ohayou" { try await keyboard.tap(String(character)) }
        try await keyboard.tap("Space")
        try await keyboard.tap("Enter")
        XCTAssertEqual(sent, [
            .key(.space, modifiers: [.control]), .key(.o, modifiers: []), .key(.h, modifiers: []),
            .key(.a, modifiers: []), .key(.y, modifiers: []), .key(.o, modifiers: []),
            .key(.u, modifiers: []), .key(.space, modifiers: []), .key(.returnKey, modifiers: [])
        ])
        try await keyboard.tap("Shift")
        try await keyboard.tap("a")
        try await keyboard.tap("b")
        XCTAssertEqual(sent.suffix(2), [.key(.a, modifiers: [.shift]), .key(.b, modifiers: [])])
    }

    func testShortTapsFlicksAndLayoutSwitchesDeliverScreenInput() async throws {
        var sent = [GuestInputFrame]()
        let keyboard = try RepeatKeyboardWindow { sent.append($0) }
        defer { keyboard.close() }
        try await keyboard.waitUntilReady()
        let initialFull = try await keyboard.run("return custom.dataset.full === 'true';") as? Bool
        if initialFull == true { try await keyboard.tap("NumberRow") }
        let checks = try await keyboard.run("""
            flick('w', 0, 60);
            flick('w', 0, -60);
            flick('Tab', 0, 60);
            flick('Ctrl', 0, 60);
            tap('b');
            const toggler = key('NumberRow');
            toggler.click();
            return custom.dataset.full === 'true';
            """)
        XCTAssertEqual(checks as? Bool, true)
        try await keyboard.tap("Shift")
        try await keyboard.tap("2")
        try await keyboard.tap("Backspace")
        XCTAssertEqual(sent, [.text("@"), .text("2"), .key(.tab, modifiers: [.shift]),
                              .heldModifiers([.control]), .heldModifiers([]),
                              .key(.b, modifiers: [.option]), .text("@"), .key(.backspace, modifiers: [])])
        try await keyboard.tap("Command")
        try await keyboard.tap("Shift")
        try await keyboard.tap("2")
        XCTAssertEqual(sent.last, .key(.two, modifiers: [.shift, .command]))
        try await keyboard.tap("System")
        XCTAssertEqual(keyboard.systemRequests, 1)
        keyboard.view.resume()
        try await keyboard.tap("Hide")
        XCTAssertEqual(keyboard.hideRequests, 1)
    }

    func testShiftedKeycapsTrackScreenModifierAcrossTapsAndHolds() async throws {
        var sent = [GuestInputFrame]()
        let keyboard = try RepeatKeyboardWindow { sent.append($0) }
        defer { keyboard.close() }
        try await keyboard.waitUntilReady()
        try await keyboard.run("if (custom.dataset.full !== 'true') tap('NumberRow');")

        func assertLabels(_ expected: String, line: UInt = #line) async throws {
            // Latched and locked modifiers are acknowledged by the native screen input controller.
            let deadline = ContinuousClock.now + .seconds(2)
            var labels: String?
            repeat {
                labels = try await keyboard.run("""
                    return ['a','2','-','/'].map(name => key(name).querySelector('.key-label').textContent).join('');
                    """) as? String
                if labels == expected { break }
                try await Task.sleep(for: .milliseconds(20))
            } while ContinuousClock.now < deadline
            XCTAssertEqual(labels, expected, line: line)
        }

        try await assertLabels("a2-/")
        // Hold the native tap in the paste queue while a separate modifier update reaches the page.
        var pending = [() -> Void]()
        keyboard.view.afterPendingPaste = { pending.append($0) }
        let releasedLabel = try await keyboard.run("""
            pointer('Shift', 'pointerdown');
            pointer('Shift', 'pointerup');
            return key('a').querySelector('.key-label').textContent;
            """)
        XCTAssertEqual(releasedLabel as? String, "A")
        keyboard.input.tap(.control)
        let whilePending = try await keyboard.run("""
            const deadline = performance.now() + 2000;
            while (key('Ctrl').getAttribute('aria-pressed') !== 'true' && performance.now() < deadline) {
                await new Promise(resolve => setTimeout(resolve, 10));
            }
            return [key('Ctrl').getAttribute('aria-pressed'), key('a').querySelector('.key-label').textContent];
            """)
        XCTAssertEqual(whilePending as? [String], ["true", "A"])
        keyboard.input.tap(.control)
        pending.forEach { $0() }
        keyboard.view.afterPendingPaste = { $0() }
        XCTAssertEqual(keyboard.input.state(of: .shift), .once)
        try await assertLabels("A@_?")
        try await keyboard.tap("2")
        try await assertLabels("a2-/")
        XCTAssertEqual(sent.last, .text("@"))
        try await keyboard.run("tap('Shift'); tap('Shift');")
        try await keyboard.tap("-")
        try await assertLabels("A@_?")
        XCTAssertTrue(sent.contains(.text("_")))
        try await keyboard.tap("Shift")
        try await assertLabels("a2-/")
        try await keyboard.run("pointer('Shift', 'pointerdown');")
        try await assertLabels("A@_?")
        try await keyboard.tap("a")
        try await keyboard.run("pointer('Shift', 'pointerup');")
        try await assertLabels("a2-/")
        XCTAssertEqual(sent.suffix(3), [.heldModifiers([.shift]), .key(.a, modifiers: [.shift]), .heldModifiers([])])
        try await keyboard.run("pointer('Shift', 'pointerdown'); pointer('Shift', 'pointercancel');")
        try await assertLabels("a2-/")
        XCTAssertEqual(keyboard.input.state(of: .shift), .off)
    }

    func testScreenKeyboardDistinguishesSpecialKeysInLightAndDarkAppearance() async throws {
        let keyboard = try RepeatKeyboardWindow(viewportWidth: 390) { _ in }
        defer { keyboard.close() }
        try await keyboard.waitUntilReady()
        let web = try XCTUnwrap(keyboard.view.subviews.compactMap { $0 as? WKWebView }.first)
        try await assertTerminalKeyboardIcons(in: web, row: "terminal-custom-keys", host: keyboard.window,
                                              label: "Screen sharing")
        try await assertKeyboardKeyColors(in: web)
    }

    func testTerminalAndScreenRepeatDelaysPersistIndependently() throws {
        let suite = "jika.test.repeat-delay." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let terminal = TerminalKeyboardPreferences.Scope.terminal
        let screen = TerminalKeyboardPreferences.Scope.screen
        func saved(_ scope: TerminalKeyboardPreferences.Scope) throws -> Int {
            let reopened = try XCTUnwrap(UserDefaults(suiteName: suite))
            return TerminalKeyboardPreferences.repeatDelayMilliseconds(for: scope, in: reopened)
        }
        XCTAssertEqual(try saved(terminal), 1_000)
        XCTAssertEqual(try saved(screen), 1_000)
        defaults.set(7, forKey: terminal.repeatDelayTenthsKey)
        XCTAssertEqual(try saved(terminal), 700)
        XCTAssertEqual(try saved(screen), 1_000)
        defaults.set(21, forKey: screen.repeatDelayTenthsKey)
        XCTAssertEqual(try saved(terminal), 700)
        XCTAssertEqual(try saved(screen), 2_000)
        defaults.set(0, forKey: terminal.repeatDelayTenthsKey)
        XCTAssertEqual(try saved(terminal), 100)
        XCTAssertEqual(try saved(screen), 2_000)
        defaults.set("invalid", forKey: screen.repeatDelayTenthsKey)
        XCTAssertEqual(try saved(screen), 1_000)
    }

    func testMountedScreenKeyboardUsesStoredDelayForKeysAndFlicks() async throws {
        let defaults = UserDefaults.standard
        let terminalKey = TerminalKeyboardPreferences.Scope.terminal.repeatDelayTenthsKey
        let screenKey = TerminalKeyboardPreferences.Scope.screen.repeatDelayTenthsKey
        let originalTerminal = defaults.object(forKey: terminalKey)
        let originalScreen = defaults.object(forKey: screenKey)
        defer {
            defaults.set(originalTerminal, forKey: terminalKey)
            defaults.set(originalScreen, forKey: screenKey)
        }
        defaults.set(1, forKey: terminalKey)
        defaults.set(20, forKey: screenKey)

        var sent = [GuestInputFrame]()
        var firstInput: ContinuousClock.Instant?
        let keyboard = try RepeatKeyboardWindow(viewportWidth: 390) { frame in
            if sent.isEmpty { firstInput = .now }
            sent.append(frame)
        }
        defer { keyboard.close() }
        try await keyboard.waitUntilReady()
        let start = ContinuousClock.now
        try await keyboard.run("""
            pointer('a', 'pointerdown');
            await new Promise(resolve => setTimeout(resolve, 2_350));
            pointer('a', 'pointerup');
            """)
        XCTAssertGreaterThanOrEqual(sent.count, 2)
        XCTAssertEqual(sent, Array(repeating: .key(.a, modifiers: []), count: sent.count))
        XCTAssertGreaterThanOrEqual(start.duration(to: try XCTUnwrap(firstInput)), .milliseconds(1_900))

        defaults.set(1, forKey: screenKey)
        defaults.set(20, forKey: terminalKey)
        keyboard.view.setNeedsLayout()
        keyboard.view.layoutIfNeeded()
        sent.removeAll()
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        try await keyboard.run("""
            const name = isPad ? 'Right' : 'CursorPad';
            pointer(name, 'pointerdown'); pointer(name, 'pointermove', isPad ? 0 : 50, isPad ? 50 : 0);
            await new Promise(resolve => setTimeout(resolve, 300));
            pointer(name, 'pointercancel');
            """, arguments: ["isPad": isPad])
        XCTAssertGreaterThanOrEqual(sent.count, 2)
        let repeated = sent
        XCTAssertEqual(repeated, Array(repeating: .key(isPad ? .end : .rightArrow, modifiers: []), count: repeated.count))
        try await Task.sleep(for: .milliseconds(180))
        XCTAssertEqual(sent, repeated)
    }

    func testFlickHoldRepeatsSelectedScreenInputUntilReleaseOrCancellation() async throws {
        var sent = [GuestInputFrame]()
        let keyboard = try RepeatKeyboardWindow(viewportWidth: 390) { sent.append($0) }
        defer { keyboard.close() }
        try await keyboard.waitUntilReady()
        try await keyboard.run("if (custom.dataset.full === 'true') tap('NumberRow');")

        try await keyboard.run("flick('g', 0, -50); flick('g', 0, 50);")
        XCTAssertEqual(sent, [.text("<"), .text("<")])
        var gestures: [(String, Int, Int, GuestInputFrame, String)] = [
            ("g", 0, -50, .text("<"), "pointerup"),
            ("w", 0, 50, .text("@"), "pointercancel"),
            ("Tab", 0, -50, .key(.tab, modifiers: [.shift]), "pointerup")
        ]
        if UIDevice.current.userInterfaceIdiom == .pad {
            // iPad gives each arrow a key with a navigation flick instead of the phone's two pads.
            gestures += [("Left", 0, 50, .key(.home, modifiers: []), "pointerup"),
                         ("Right", 0, 50, .key(.end, modifiers: []), "pointerup")]
        } else {
            gestures += [("CursorPad", -50, 0, .key(.leftArrow, modifiers: []), "pointerup"),
                         ("PagePad", 50, 0, .key(.end, modifiers: []), "pointerup")]
        }
        for (name, dx, dy, expected, end) in gestures {
            sent.removeAll()
            let arguments: [String: Any] = ["name": name, "dx": dx, "dy": dy, "end": end]
            try await keyboard.run("pointer(name, 'pointerdown'); pointer(name, 'pointermove', dx, dy);", arguments: arguments)
            let deadline = ContinuousClock.now + .seconds(3)
            while sent.count < 3 && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            try await keyboard.run("pointer(name, end, dx, dy);", arguments: arguments)
            let count = sent.count
            XCTAssertGreaterThanOrEqual(count, 3, name)
            try await Task.sleep(for: .milliseconds(150))
            XCTAssertEqual(sent, Array(repeating: expected, count: count), name)
        }
        try await keyboard.run("pointer('Ctrl', 'pointerdown'); pointer('Ctrl', 'pointermove', 0, -50);")
        try await Task.sleep(for: .milliseconds(650))
        XCTAssertEqual(keyboard.input.state(of: .option), .off)
        try await keyboard.run("pointer('Ctrl', 'pointerup', 0, -50);")
        XCTAssertEqual(keyboard.input.state(of: .option), .once)
    }

    func testPrintablePunctuationCanBeEnteredUsingVisibleKeysAndFlicks() async throws {
        var sent = [GuestInputFrame]()
        let keyboard = try RepeatKeyboardWindow { sent.append($0) }
        defer { keyboard.close() }
        try await keyboard.waitUntilReady()
        let punctuation = (33...126).compactMap(UnicodeScalar.init).filter {
            !CharacterSet.alphanumerics.contains($0)
        }.map(String.init)
        let missing = try await keyboard.run("""
            const buttons = [...custom.querySelectorAll('button[data-key]')];
            const missing = [];
            for (const symbol of symbols) {
                const direct = buttons.find(button => button.dataset.key === symbol);
                if (direct) { direct.click(); continue; }
                const button = buttons.find(button => button.dataset.down === symbol || button.dataset.up === symbol);
                if (button) flick(button.dataset.key, 0, button.dataset.down === symbol ? 50 : -50);
                else missing.push(symbol);
            }
            return missing;
            """, arguments: ["symbols": punctuation])
        XCTAssertEqual(missing as? [String], [])
        XCTAssertEqual(sent, punctuation.map(GuestInputFrame.text))
    }

    func testShortcutControlOpensMenuWithoutArmingCommandOrTogglingLayout() async throws {
        var sent = [GuestInputFrame]()
        let keyboard = try RepeatKeyboardWindow { sent.append($0) }
        defer { keyboard.close() }
        try await keyboard.waitUntilReady()
        let heldNumberRow = try await keyboard.run("""
            if (key('NumberRow')?.dataset.hold === 'Shortcuts') {
                pointer('NumberRow', 'pointerdown');
                return true;
            }
            (key('Shortcuts') ?? key('Menu')).click();
            return false;
            """) as? Bool
        let deadline = ContinuousClock.now + .seconds(2)
        while !keyboard.input.showsCommands && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(keyboard.input.showsCommands)
        if heldNumberRow == true {
            let sameMode = try await keyboard.run("""
                const full = custom.dataset.full;
                pointer('NumberRow', 'pointerup');
                return custom.dataset.full === full;
                """)
            XCTAssertEqual(sameMode as? Bool, true)
        }
        XCTAssertEqual(keyboard.input.state(of: .command), .off)
        XCTAssertTrue(sent.isEmpty)
    }

    func testRepeatingKeysStopOnReleaseRevocationAndCancellation() async throws {
        var sent = [GuestInputFrame]()
        let keyboard = try RepeatKeyboardWindow { sent.append($0) }
        defer { keyboard.close() }
        try await keyboard.waitUntilReady()
        for (name, code, stop) in [("a", GuestInputFrame.Key.a, "pointerup"),
                                   ("Backspace", .backspace, "pointercancel"),
                                   ("Tab", .tab, "pointerup"),
                                   ("Enter", .returnKey, "pointerup")] {
            sent.removeAll()
            _ = try await keyboard.run("pointer(name, 'pointerdown');", arguments: ["name": name])
            let deadline = ContinuousClock.now + .seconds(3)
            while sent.count < 3 && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
            _ = try await keyboard.run("pointer(name, stop);", arguments: ["name": name, "stop": stop])
            let count = sent.count
            XCTAssertGreaterThanOrEqual(count, 3)
            try await Task.sleep(for: .milliseconds(150))
            XCTAssertEqual(sent, Array(repeating: .key(code, modifiers: []), count: count))
        }
        _ = try await keyboard.run("pointer('b', 'pointerdown');")
        keyboard.view.acceptsInput = { false }
        let count = sent.count
        try await Task.sleep(for: .milliseconds(550))
        _ = try await keyboard.run("pointer('b', 'pointerup'); tap('c');")
        XCTAssertEqual(sent.count, count)
    }

    func testSoftwareKeyboardCanRepeatedlyDeleteBeforeTheRemoteCaret() throws {
        let responder = ScreenKeyboardResponder(frame: .zero, textContainer: nil)
        var sent = [GuestInputFrame]()
        responder.send = { sent.append($0) }
        responder.configure(enabled: true, softwareKeyboardVisible: true)
        responder.insertText(JapaneseSample.text("country.name"))
        for index in 0..<8 {
            // Software keyboards can stop requesting deletes when there is no text before the caret.
            let caret = try XCTUnwrap(responder.selectedTextRange?.start)
            let preceding = try XCTUnwrap(responder.position(from: caret, offset: -1))
            let range = try XCTUnwrap(responder.textRange(from: preceding, to: caret))
            XCTAssertFalse(try XCTUnwrap(responder.text(in: range)).isEmpty)
            if index.isMultiple(of: 2) {
                responder.deleteBackward()
            } else {
                responder.replace(range, withText: "")
            }
        }
        XCTAssertEqual(sent, [.text(JapaneseSample.text("country.name"))] + Array(repeating: .key(.backspace, modifiers: []), count: 8))
    }

    func testDeletingLastMarkedKanaStaysLocalAndNextDeleteReachesHost() {
        let responder = ScreenKeyboardResponder(frame: .zero, textContainer: nil)
        var sent = [GuestInputFrame]()
        responder.send = { sent.append($0) }
        responder.configure(enabled: true, softwareKeyboardVisible: true)
        responder.setMarkedText(JapaneseSample.text("kana.first"), selectedRange: NSRange(location: 1, length: 0))
        responder.deleteBackward()
        responder.unmarkText()
        XCTAssertTrue(sent.isEmpty)
        responder.deleteBackward()
        XCTAssertEqual(sent, [.key(.backspace, modifiers: [])])
    }

    func testRepeatingBackspaceFollowsQueuedPaste() async throws {
        let responder = ScreenKeyboardResponder(frame: .zero, textContainer: nil)
        var sent = [GuestInputFrame]()
        responder.send = { sent.append($0) }
        responder.configure(enabled: true, softwareKeyboardVisible: true)
        responder.insertText(" A\nB\nC")
        responder.deleteBackward()
        responder.deleteBackward()
        let expected: [GuestInputFrame] = [
            .text(" A"), .key(.returnKey, modifiers: []), .text("B"), .key(.returnKey, modifiers: []),
            .text("C"), .key(.backspace, modifiers: []), .key(.backspace, modifiers: [])
        ]
        let deadline = ContinuousClock.now + .seconds(3)
        while sent.count < expected.count && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(sent, expected)
    }

    func testHardwareNavigationKeysPreserveModifiersAndLettersUseTextInput() {
        XCTAssertEqual(ScreenKeyboardResponder.hardwareFrame(.keyboardLeftArrow, flags: [.alternate, .shift]),
                       .key(.leftArrow, modifiers: [.shift, .option]))
        XCTAssertEqual(ScreenKeyboardResponder.hardwareFrame(.keypadEnter, flags: []), .key(.returnKey, modifiers: []))
        XCTAssertNil(ScreenKeyboardResponder.hardwareFrame(.keyboardA, flags: [.shift]))
    }

    func testShortcutListAndHardwareKeyboardSendControlChords() {
        let keys: [GuestInputFrame.Key: UIKeyboardHIDUsage] = [
            .c: .keyboardC, .d: .keyboardD, .z: .keyboardZ, .l: .keyboardL, .r: .keyboardR,
            .a: .keyboardA, .e: .keyboardE, .u: .keyboardU, .k: .keyboardK, .w: .keyboardW
        ]
        XCTAssertEqual(Set(ProgrammingAccessory.shortcuts.map(\.letter)), Set(keys.keys))
        for (letter, code) in keys {
            let expected = GuestInputFrame.key(letter, modifiers: [.control])
            XCTAssertTrue(expected.isValid)
            XCTAssertEqual(ScreenKeyboardResponder.hardwareFrame(code, flags: .control), expected)
            XCTAssertNil(ScreenKeyboardResponder.hardwareFrame(code, flags: []))
            XCTAssertNil(ScreenKeyboardResponder.hardwareFrame(code, flags: [.control, .command]))
        }
        XCTAssertNil(ScreenKeyboardResponder.hardwareFrame(.keyboardQ, flags: .control))
    }

    func testMultilinePasteHonorsTextByteLimitAndKeyOrder() {
        let line = String(repeating: "€", count: 85)
        let text = line + "★\t☕\r\n⚓\n"
        let frames = ScreenKeyboardResponder.frames(forCommittedText: text)
        XCTAssertEqual(frames, [.text(line), .text("★"), .key(.tab, modifiers: []), .text("☕"),
                                .key(.returnKey, modifiers: []), .text("⚓"), .key(.returnKey, modifiers: [])])
        XCTAssertTrue(frames.allSatisfy(\.isValid))
    }

    func testAccessoryPasteSendsScreenTextInOrderAndChecksTheCurrentControlGrant() async throws {
        var frames = [GuestInputFrame]()
        let fixture = try InlineKeyboardFixture { frames.append($0) }
        defer { fixture.close() }
        try await fixture.waitFor { fixture.responder?.isFirstResponder == true }
        let responder = try XCTUnwrap(fixture.responder)
        var grantIsCurrent = true
        var releases = 0
        let paste = { (text: String) in
            responder.pasteText(text, releaseModifiers: { releases += 1 }, isCurrent: { grantIsCurrent })
        }
        XCTAssertTrue(paste("東\t京\r\nB"))
        responder.deleteBackward()
        try await fixture.waitFor { frames.last == .key(.backspace, modifiers: []) }
        XCTAssertEqual(frames, [.text("東"), .key(.tab, modifiers: []), .text("京"),
                                .key(.returnKey, modifiers: []), .text("B"), .key(.backspace, modifiers: [])])
        XCTAssertEqual(releases, 1)
        XCTAssertFalse(fixture.hasVisibleSystemKeyboard)

        frames.removeAll()
        XCTAssertTrue(paste("A\nB\nC\nD"))
        grantIsCurrent = false
        XCTAssertFalse(paste("after revocation"))
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(frames, [.text("A")])
    }
}

@MainActor
private final class InlineKeyboardFixture {
    let window: UIWindow
    let touchSurface = UIView()
    private let previous: UIWindow?
    private let controller = UIHostingController(rootView: AnyView(EmptyView()))
    private let input: ScreenAccessoryInput
    private let bridge = ScreenInlineKeyboardBridge()
    private var enabled = true
    private var custom = true
    private var request: UUID?
    private var height = ScreenRepeatKeyboard.initialHeight
    private var draft: ScreenDictationDraft?
    private(set) var systemKeyboardReportedVisible = false

    private struct Viewport: UIViewRepresentable {
        let surface: UIView
        func makeUIView(context: Context) -> UIView { surface }
        func updateUIView(_ view: UIView, context: Context) {}
    }

    init(send: @escaping (GuestInputFrame) -> Void) throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        previous = scene.keyWindow
        window = UIWindow(windowScene: scene)
        input = ScreenAccessoryInput(send: send)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        render()
    }

    var responder: ScreenKeyboardResponder? { bridge.responder }

    var hasVisibleSystemKeyboard: Bool {
        controller.view.layoutIfNeeded()
        return controller.view.keyboardLayoutGuide.layoutFrame.height > controller.view.safeAreaInsets.bottom + 80
    }

    private func render() {
        // Keep the same layout contract as the viewer: video takes the remaining
        // space, custom keys participate in app layout, and the input target stays mounted.
        controller.rootView = AnyView(VStack(spacing: 0) {
            Viewport(surface: touchSurface)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            ZStack(alignment: .bottomLeading) {
                ScreenKeyboardInput(softwareKeyboardVisible: request != nil, presentationRequest: request,
                                    prefersLetterRepeat: custom, isEnabled: enabled, send: input.send,
                                    onKeyboardVisibilityChange: { [weak self] in self?.systemKeyboardReportedVisible = $0 },
                                    onSoftwareKeyboardDismissed: { [weak self] in self?.hide() }, inlineKeyboard: bridge)
                    .frame(width: 1, height: 1)
                    .allowsHitTesting(false)
                if enabled && custom && request != nil {
                    ScreenInlineKeyboard(input: input, bridge: bridge, showSystemKeyboard: { [weak self] in self?.openSystem() },
                                         hideKeyboard: { [weak self] in self?.hide() }, updateHeight: { [weak self] height in
                        guard let self, self.height != height else { return }
                        self.height = height
                        self.render()
                    })
                    .frame(height: height)
                }
            }
        }.ignoresSafeArea(.container, edges: .bottom)
          .overlay { draft }
          .environment(\.voiceDraftAutoStartsRecording, false))
        controller.view.layoutIfNeeded()
    }

    func openSystem() {
        custom = false
        request = UUID()
        render()
    }

    func openCustom() {
        custom = true
        request = UUID()
        render()
    }

    private func hide() {
        request = nil
        render()
    }

    func setEnabled(_ newValue: Bool) {
        enabled = newValue
        render()
    }

    func setDraft(_ newValue: ScreenDictationDraft?) {
        draft = newValue
        setEnabled(newValue == nil)
    }

    func waitFor(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(condition(), file: file, line: line)
    }

    func presentedKeyboard() async throws -> ScreenRepeatKeyboard {
        func find(in view: UIView) -> ScreenRepeatKeyboard? {
            if let keyboard = view as? ScreenRepeatKeyboard { return keyboard }
            return view.subviews.lazy.compactMap(find(in:)).first
        }
        try await waitFor { find(in: window)?.isReady == true && self.responder?.isFirstResponder == true }
        return try XCTUnwrap(find(in: window))
    }

    func close() {
        window.isHidden = true
        previous?.makeKey()
    }
}

/// Exercise the actual iOS appearance change on both WKWebView entry points.
@MainActor
func assertKeyboardKeyColors(in web: WKWebView, file: StaticString = #filePath, line: UInt = #line) async throws {
    let window = try XCTUnwrap(web.window, file: file, line: line)
    let previous = window.overrideUserInterfaceStyle
    defer { window.overrideUserInterfaceStyle = previous }
    for style in [UIUserInterfaceStyle.light, .dark] {
        let dark = style == .dark
        window.overrideUserInterfaceStyle = style
        let issues = try await web.callAsyncJavaScript(#"""
            const waitFor = async predicate => {
                for (let i = 0; i < 100; ++i) {
                    if (predicate()) return;
                    await new Promise(resolve => setTimeout(resolve, 20));
                }
                throw new Error('Appearance or keyboard state did not change');
            };
            await waitFor(() => matchMedia('(prefers-color-scheme: dark)').matches === dark);
            const root = document.getElementById('terminal-custom-keys');
            const key = name => root.querySelector('button[data-key="' + name + '"]');
            const color = name => getComputedStyle(key(name)).backgroundColor;
            const canvas = document.createElement('canvas').getContext('2d');
            function luminance(cssColor) {
                canvas.fillStyle = cssColor;
                canvas.fillRect(0, 0, 1, 1);
                const rgb = Array.from(canvas.getImageData(0, 0, 1, 1).data).slice(0, 3).map(channel => {
                    const value = channel / 255;
                    return value <= 0.04045 ? value / 12.92 : ((value + 0.055) / 1.055) ** 2.4;
                });
                return rgb[0] * .2126 + rgb[1] * .7152 + rgb[2] * .0722;
            }
            const issues = [];
            function checkSpecial(name) {
                const difference = luminance(color(name)) - luminance(color('a'));
                if ((dark ? difference : -difference) <= 0) issues.push(name + ': ' + color(name) + ' vs ' + color('a'));
            }
            if (root.dataset.full === 'true') key('NumberRow').click();
            checkSpecial('NumberRow');
            key('NumberRow').click();
            for (const name of ['1', '/', '-', ...(root.dataset.family === 'c10' ? ['~'] : [])]) {
                if (color(name) !== color('a')) issues.push(name + ' should match letter keys');
            }
            for (const name of ['Esc', 'Tab', 'Ctrl', 'Shift', 'Space', 'Backspace', 'Enter', 'Left', 'Right', 'Up', 'Down']) {
                checkSpecial(name);
            }
            const idle = color('Shift');
            const keyboardSwitch = color('System');
            if (color('Hide') !== keyboardSwitch || [idle, color('a')].includes(keyboardSwitch)) {
                issues.push('Hide and globe should share their own color');
            }
            key('Shift').click();
            await waitFor(() => key('Shift').getAttribute('aria-pressed') === 'true');
            if ([idle, color('a'), keyboardSwitch].includes(color('Shift'))) issues.push('activated Shift should have a distinct color');
            key('a').click();
            await waitFor(() => key('Shift').getAttribute('aria-pressed') === 'false');
            if (color('Shift') !== idle) issues.push('Shift should restore its idle color');
            const closed = document.getElementById('terminal-closed-keys');
            if (closed) {
                key('Hide').click();
                await waitFor(() => closed.getClientRects().length > 0);
                for (const name of ['OpenCustom', 'OpenSystem']) {
                    const button = closed.querySelector('[data-key="' + name + '"]');
                    const fill = getComputedStyle(button).backgroundColor;
                    if (fill !== keyboardSwitch) issues.push('closed ' + name + ': ' + fill + ' vs ' + keyboardSwitch);
                }
                closed.querySelector('[data-key=OpenCustom]').click();
                await waitFor(() => root.getClientRects().length > 0);
            }
            return issues;
            """#, arguments: ["dark": dark], in: nil, contentWorld: .page)
        XCTAssertEqual(issues as? [String], [], dark ? "Dark" : "Light", file: file, line: line)
    }
}

@MainActor
private final class RepeatKeyboardWindow {
    let window: UIWindow
    let previous: UIWindow?
    let view: ScreenRepeatKeyboard
    let input: ScreenAccessoryInput
    private let web: WKWebView
    private(set) var systemRequests = 0
    private(set) var hideRequests = 0

    init(viewportWidth: CGFloat? = nil, send: @escaping (GuestInputFrame) -> Void) throws {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = try XCTUnwrap(scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first)
        previous = scene.keyWindow
        window = UIWindow(windowScene: scene)
        let controller = UIViewController()
        window.rootViewController = controller
        window.makeKeyAndVisible()
        let accessory = ScreenAccessoryInput(send: send)
        input = accessory
        view = ScreenRepeatKeyboard(send: accessory.send)
        controller.view.addSubview(view)
        // Some checks exercise keys that only exist in the ten-column iPhone layout.
        let width: NSLayoutConstraint
        if let viewportWidth {
            width = view.widthAnchor.constraint(equalToConstant: viewportWidth)
        } else {
            width = view.widthAnchor.constraint(equalTo: controller.view.widthAnchor)
        }
        NSLayoutConstraint.activate([
            width, view.centerXAnchor.constraint(equalTo: controller.view.centerXAnchor),
            view.bottomAnchor.constraint(equalTo: controller.view.bottomAnchor)
        ])
        controller.view.layoutIfNeeded()
        web = try XCTUnwrap(view.subviews.compactMap { $0 as? WKWebView }.first)
        view.updateControls(input: input, showSystemKeyboard: { [weak self] in self?.systemRequests += 1 },
                            hideKeyboard: { [weak self] in self?.hideRequests += 1 })
    }

    func waitUntilReady(timeout: Duration = .seconds(6)) async throws {
        let deadline = ContinuousClock.now + timeout
        while !view.isReady && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(view.isReady)
    }

    @discardableResult
    func run(_ script: String, arguments: [String: Any] = [:]) async throws -> Any? {
        try await web.callAsyncJavaScript("""
            const custom = document.getElementById('terminal-custom-keys');
            const key = name => [...custom.querySelectorAll('button[data-key]')].find(b => b.dataset.key === name);
            const tap = name => key(name).click();
            function pointer(name, type, dx = 0, dy = 0, id = 1) {
                key(name).dispatchEvent(new PointerEvent(type, {button:0, pointerId:id, pointerType:'touch',
                    clientX:100 + dx, clientY:100 + dy, bubbles:true, cancelable:true}));
            }
            function flick(name, dx, dy) {
                pointer(name, 'pointerdown');
                pointer(name, 'pointermove', dx, dy);
                pointer(name, 'pointerup', dx, dy);
            }
            \(script)
            """, arguments: arguments, in: nil, contentWorld: .page)
    }

    func tap(_ name: String) async throws {
        try await run("tap(name);", arguments: ["name": name])
    }

    func close() {
        window.isHidden = true
        previous?.makeKey()
    }
}

@MainActor
final class ScreenKeyboardSetDisplayTests: XCTestCase {
    private func install(_ slots: [[String: Any]], on keyboard: RepeatKeyboardWindow) throws {
        let data = try JSONSerialization.data(withJSONObject: ["version": 1, "name": "Display test", "layouts": slots])
        keyboard.view.setKeyboardDefinition(try KeyboardLayoutFile(data: data).definition, supportsDefinitionInput: true)
    }

    private func waitFor(_ keyboard: RepeatKeyboardWindow, _ condition: String,
                         arguments: [String: Any] = [:], file: StaticString = #filePath, line: UInt = #line) async throws {
        let ready = try await keyboard.run("""
            for (let i = 0; i < 160; ++i) {
                if (\(condition)) return true;
                await new Promise(resolve => setTimeout(resolve, 25));
            }
            return false;
            """, arguments: arguments)
        XCTAssertEqual(ready as? Bool, true, condition, file: file, line: line)
    }

    func testPageHeightUsesWindowAndLayoutUsesPaneWidth() async throws {
        let keyboard = try RepeatKeyboardWindow(viewportWidth: 310) { _ in }
        defer { keyboard.close() }
        let scene = try XCTUnwrap(keyboard.window.windowScene)
        let screen = scene.screen
        let horizontal = scene.effectiveGeometry.interfaceOrientation.isLandscape
        try await keyboard.waitUntilReady(timeout: .seconds(15))
        let rawDevice = try await keyboard.run("return custom.dataset.device;")
        let device = try XCTUnwrap(rawDevice as? String)
        let geometry = "device=\(device), UIDevice idiom=\(UIDevice.current.userInterfaceIdiom.rawValue), window idiom=\(keyboard.window.traitCollection.userInterfaceIdiom.rawValue), screen=\(screen.bounds.size), native=\(screen.nativeBounds.size), window=\(keyboard.window.bounds.size), pane=\(keyboard.view.bounds.width)"
        let measurement = XCTAttachment(string: geometry)
        measurement.name = "Keyboard display measurements"
        measurement.lifetime = .keepAlways
        add(measurement)
        let nativeSize = Set([screen.nativeBounds.width, screen.nativeBounds.height])
        if nativeSize == [1398, 2034] {
            XCTAssertEqual(device, "duo-outer", geometry)
        } else if nativeSize == [2007, 2853] {
            XCTAssertEqual(device, "duo-inner", geometry)
        } else if UIDevice.current.userInterfaceIdiom == .pad {
            XCTAssertEqual(device, "ipad", geometry)
        }

        let modeKey = horizontal ? TerminalKeyboardPreferences.landscapeFullKey : TerminalKeyboardPreferences.portraitFullKey
        let old = UserDefaults.standard.object(forKey: modeKey)
        defer { UserDefaults.standard.set(old, forKey: modeKey) }
        func setFull(_ full: Bool) {
            UserDefaults.standard.set(full, forKey: modeKey)
            keyboard.view.setNeedsLayout()
            keyboard.view.layoutIfNeeded()
        }
        setFull(true)
        try await waitFor(keyboard, "custom.dataset.full === 'true' && key('a') != null")
        let builtinKeys = try await keyboard.run("return Array.from(custom.querySelectorAll('button'), b => b.dataset.key);") as? [String]
        let baseline = try XCTUnwrap(builtinKeys)
        let orientation = horizontal ? "horizontal" : "vertical"
        let compact: [String: Any] = ["size": [4, 1], "keyInset": ["x": 0.1, "y": 0.2], "keys": [
            ["id": "left", "label": "A", "rect": [0, 0, 1, 1], "tap": ["key": "KeyA"], "longPress": ["app": "hideKeyboard"]],
            ["id": "right", "label": "B", "rect": [1, 0, 3, 1], "tap": ["key": "KeyB"]]
        ], "heightPercent": 22]
        let slot: [String: Any] = ["device": device, "orientation": orientation,
                                   "compact": ["startPage": "compact"], "pages": ["compact": compact]]
        try install([slot], on: keyboard)
        func checkHeight(_ percent: CGFloat) async throws {
            let expected = keyboard.window.bounds.height * percent / 100
            try await waitFor(keyboard, "Math.abs(custom.parentElement.getBoundingClientRect().height - expected) <= 1.1",
                              arguments: ["expected": expected])
            let end = ContinuousClock.now + .seconds(2)
            while abs(keyboard.view.bounds.height - expected) > 1.1, ContinuousClock.now < end {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(keyboard.view.bounds.height, expected, accuracy: 1.1)
        }
        try await waitFor(keyboard, "custom.dataset.standardSet === 'jika-standard-desktop' && key('a') != null")
        let afterHeightOverride = try await keyboard.run("return Array.from(custom.querySelectorAll('button'), b => b.dataset.key);")
        XCTAssertEqual(afterHeightOverride as? [String], baseline)

        setFull(false)
        try await waitFor(keyboard, "custom.querySelector('[data-definition-key=left]') != null")
        try await checkHeight(22)
        let widths = try await keyboard.run("""
            const board = custom.querySelector('.definition-board');
            return [custom.parentElement.clientWidth, board.clientWidth, ...Array.from(board.children, b => b.getBoundingClientRect().width)];
            """) as? [Double]
        let sizes = try XCTUnwrap(widths)
        XCTAssertEqual(sizes.count, 4)
        if sizes.count == 4 {
            XCTAssertEqual(sizes[0], 310, accuracy: 1)
            XCTAssertEqual(sizes[2] * 4, sizes[1], accuracy: 1)
            XCTAssertEqual(sizes[3], sizes[2] * 3, accuracy: 1)
        }
        let measurements = try await keyboard.run("""
            const board = custom.querySelector('.definition-board');
            const {width, height} = board.getBoundingClientRect();
            return Array.from(board.children, button => {
                const hit = button.getBoundingClientRect();
                const cap = button.querySelector('.definition-keycap').getBoundingClientRect();
                const pointInMargin = document.elementFromPoint(hit.left + 1, hit.top + hit.height / 2);
                return {
                    left: (cap.left - hit.left) / (width / 4), right: (hit.right - cap.right) / (width / 4),
                    top: (cap.top - hit.top) / height, bottom: (hit.bottom - cap.bottom) / height,
                    acceptsMarginTouch: pointInMargin?.closest('button') === button
                };
            });
            """)
        let insets = try XCTUnwrap(measurements as? [[String: Any]])
        XCTAssertEqual(insets.count, 2)
        for inset in insets {
            for (edge, expected) in [("left", 0.1), ("right", 0.1), ("top", 0.2), ("bottom", 0.2)] {
                XCTAssertEqual(try XCTUnwrap(inset[edge] as? Double), expected, accuracy: 0.001, edge)
            }
            XCTAssertEqual(inset["acceptsMarginTouch"] as? Bool, true)
        }
        setFull(true)
        try await waitFor(keyboard, "key('a') != null")
        var otherDevice = slot
        otherDevice["device"] = device == "iphone" ? "ipad" : "iphone"
        try install([otherDevice], on: keyboard)
        try await waitFor(keyboard, "custom.dataset.standardSet === 'jika-standard-desktop' && key('a') && !custom.style.getPropertyValue('--key-height')")
        let fallbackKeys = try await keyboard.run("return Array.from(custom.querySelectorAll('button'), b => b.dataset.key);")
        XCTAssertEqual(fallbackKeys as? [String], baseline)
    }

    func testPageNavigationRestoresHeightAndSendsResolvedShiftAndShortcutStrokes() async throws {
        var frames: [GuestInputFrame] = []
        let keyboard = try RepeatKeyboardWindow { frames.append($0) }
        defer { keyboard.close() }
        try await keyboard.waitUntilReady()
        let slot = try await keyboard.run("""
            const menu = {heightPercent:12,size:[1,1],keys:[
                {id:'open',label:'Open',rect:[0,0,1,1],tap:{page:'symbols'},longPress:{app:'hideKeyboard'}}]};
            const symbols = {heightPercent:38,size:[5,1],keys:[
                {id:'shift',label:'Shift',rect:[0,0,1,1],tap:{modifier:'shift'}},
                {id:'at',label:'2',rect:[1,0,1,1],tap:{key:'Digit2'},shift:{text:'@'},flick:{up:{key:'Digit1'}}},
                {id:'cmd',label:'⌘',rect:[2,0,1,1],tap:{modifier:'command'}},
                {id:'slash',label:'/',rect:[3,0,1,1],tap:{text:'/',shortcut:{key:'Slash'}}},
                {id:'text',label:'OK',rect:[4,0,1,1],tap:{text:'確認',after:{app:'goBack'}}}]};
            return {device:custom.dataset.device,orientation:custom.dataset.orientation === 'portrait' ? 'vertical' : 'horizontal',
                full:{startPage:'menu'},compact:{startPage:'menu'},pages:{menu,symbols}};
            """)
        keyboard.input.tap(.shift)
        try install([try XCTUnwrap(slot as? [String: Any])], on: keyboard)
        XCTAssertEqual(keyboard.input.state(of: .shift), .off)
        try await waitFor(keyboard, "custom.dataset.page === 'menu'")
        try await keyboard.run("custom.querySelector('[data-definition-key=open]').click()")
        try await waitFor(keyboard, "custom.dataset.heightPercent === '38'")
        keyboard.view.cancelRepeating()
        keyboard.view.resume()
        try await waitFor(keyboard, "custom.dataset.page === 'symbols'")
        let legend = try await keyboard.run("""
            const find = id => custom.querySelector('[data-definition-key=' + id + ']');
            find('shift').click();
            const legend = find('at').getAttribute('aria-label');
            find('at').click();
            find('at').click();
            find('shift').click();
            for (const [type,y] of [['pointerdown',80],['pointerup',30]]) {
                find('at').dispatchEvent(new PointerEvent(type, {bubbles:true,button:0,pointerId:5,clientY:y}));
            }
            find('cmd').click();
            find('slash').click();
            find('text').click();
            return legend;
            """)
        XCTAssertEqual(legend as? String, "@")
        try await waitFor(keyboard, "custom.dataset.page === 'menu' && custom.dataset.heightPercent === '12'")
        XCTAssertEqual(frames, [.text("@"), .key(.two, modifiers: []), .key(.one, modifiers: []),
                                .key(.slash, modifiers: [.command]), .text("確認")])
    }

    func testSceneRotationReleasesSimultaneousKeyAndMouseBeforeUsingOtherSlot() async throws {
        var sent: [GuestInputFrame] = []
        let keyboard = try RepeatKeyboardWindow { sent.append($0) }
        defer { keyboard.close() }
        try await keyboard.waitUntilReady(timeout: .seconds(15))
        let scene = try XCTUnwrap(keyboard.window.windowScene)
        let initial = scene.effectiveGeometry.interfaceOrientation
        let rawDevice = try await keyboard.run("return custom.dataset.device;")
        let device = try XCTUnwrap(rawDevice as? String)
        let initialSlot = initial.isLandscape ? "horizontal" : "vertical"
        let game: [String: Any] = ["heightPercent": 32, "size": [3, 1], "keys": [
            ["id": "walk", "label": "W", "rect": [0, 0, 1, 1], "press": ["key": "KeyW"]],
            ["id": "place", "label": "Place", "rect": [1, 0, 1, 1], "press": ["mouse": "secondary"]],
            ["id": "close", "label": "Close", "rect": [2, 0, 1, 1], "tap": ["app": "hideKeyboard"]]
        ]]
        try install([["device": device, "orientation": initialSlot, "full": ["startPage": "game"],
                      "compact": ["startPage": "game"], "pages": ["game": game]]], on: keyboard)
        try await waitFor(keyboard, "custom.querySelector('[data-definition-key=place]') != null")
        try await keyboard.run("""
            for (const [id, name] of [[1, 'walk'], [2, 'place']]) {
                custom.querySelector('[data-definition-key=' + name + ']').dispatchEvent(
                    new PointerEvent('pointerdown', {bubbles:true, pointerType:'touch', pointerId:id, button:0}));
            }
            """)
        XCTAssertEqual(sent.last, .heldControls(.init(keys: [.w], mouse: [.secondary])))
        func rotate(_ mask: UIInterfaceOrientationMask, landscape: Bool) async throws {
            var error: NSError?
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { error = $0 as NSError }
            let end = ContinuousClock.now + .seconds(5)
            while error == nil, scene.effectiveGeometry.interfaceOrientation.isLandscape != landscape, ContinuousClock.now < end {
                try await Task.sleep(for: .milliseconds(20))
            }
            if let error {
                if error.domain == UISceneErrorDomain, error.code == UISceneError.Code.geometryRequestDenied.rawValue {
                    throw XCTSkip("UIKit denied programmatic rotation in this windowing mode: \(error.localizedDescription)")
                }
                throw error
            }
            XCTAssertEqual(scene.effectiveGeometry.interfaceOrientation.isLandscape, landscape)
        }
        let restore = UIInterfaceOrientationMask(rawValue: 1 << initial.rawValue)
        defer {
            if scene.effectiveGeometry.interfaceOrientation != initial {
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: restore))
            }
        }
        try await rotate(initial.isLandscape ? .portrait : .landscapeRight, landscape: !initial.isLandscape)
        try await waitFor(keyboard, "custom.dataset.orientation === orientation && key('a') != null",
                          arguments: ["orientation": initial.isLandscape ? "portrait" : "landscape"])
        XCTAssertNotEqual(scene.effectiveGeometry.interfaceOrientation.isLandscape, initial.isLandscape)
        XCTAssertEqual(sent.last, .heldControls(.init()))
        try await rotate(restore, landscape: initial.isLandscape)
        try await waitFor(keyboard, "custom.querySelector('[data-definition-key=walk]') != null")
        XCTAssertEqual(sent.last, .heldControls(.init()))
    }
}
#endif
