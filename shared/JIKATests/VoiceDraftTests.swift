#if os(iOS)
import UIKit
import XCTest
@testable import JIKA

final class VoiceDraftTests: XCTestCase {
    @MainActor func testHoldingTheTextFieldMovesThePanelWithoutEditingItsText() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true; previous?.makeKey() }
        let controller = UIViewController()
        window.rootViewController = controller
        window.makeKeyAndVisible()
        let field = VoiceDraftTextView(frame: CGRect(x: 30, y: 50, width: 160, height: 42), textContainer: nil)
        controller.view.addSubview(field)
        field.enablePanelMovement()
        let hold = try XCTUnwrap(field.gestureRecognizers?.last as? UILongPressGestureRecognizer)
        XCTAssertEqual(hold.minimumPressDuration, 0.3, accuracy: 0.001)
        XCTAssertTrue(hold.delaysTouchesBegan)
        let tap = UITapGestureRecognizer()
        field.addGestureRecognizer(tap)
        XCTAssertTrue(hold.shouldBeRequiredToFail(by: tap))

        let gesture = DraftTestPress()
        field.movePanel = { delta in
            field.frame.origin.x += delta.width
            field.frame.origin.y += delta.height
        }
        field.text = "Draft"
        field.selectedRange = NSRange(location: 1, length: 0)
        for mode in [VoiceDraftKeyboardMode.closed, .system, .custom] {
            field.show(mode)
            if mode == .system { field.setMarkedText(JapaneseSample.text("kana.reading"), selectedRange: NSRange(location: 2, length: 0)) }
            let before = field.frame.origin
            let selected = field.selectedRange
            let text = field.text
            let marked = field.markedTextRange.flatMap(field.text(in:))

            // A short contact fails without moving the field and passes to the native text interaction.
            gesture.send(.failed, at: CGPoint(x: 80, y: 90), to: field)
            XCTAssertEqual(field.frame.origin, before)
            gesture.send(.began, at: CGPoint(x: 80, y: 90), to: field)
            gesture.send(.changed, at: CGPoint(x: 98, y: 102), to: field)
            gesture.send(.ended, at: CGPoint(x: 100, y: 110), to: field)
            XCTAssertEqual(field.frame.origin, CGPoint(x: before.x + 20, y: before.y + 20))
            XCTAssertEqual(field.text, text)
            XCTAssertEqual(field.selectedRange, selected)
            XCTAssertEqual(field.markedTextRange.flatMap(field.text(in:)), marked)
            XCTAssertEqual(field.mode, mode)
            XCTAssertEqual(field.isFirstResponder, mode != .closed)
            XCTAssertTrue(gesture.coordinateView === window)
        }
    }

    @MainActor func testCollapsedRowCanEditDraftWithoutOpeningAKeyboard() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true; previous?.makeKey() }
        let host = UIViewController()
        window.rootViewController = host
        window.makeKeyAndVisible()
        let field = VoiceDraftTextView(frame: CGRect(x: 0, y: 0, width: 250, height: 50), textContainer: nil)
        host.view.addSubview(field)
        let target = VoiceDraftKeyboardTarget()
        target.editor = field
        field.text = "AB"
        field.selectedRange = NSRange(location: 1, length: 0)

        for id in ["space", "left", "backspace", "enter"] {
            let action = try XCTUnwrap(ScreenClosedRowAction(id: id))
            action.perform(with: target.input, openDictation: { XCTFail("Unexpected microphone action") })
        }
        XCTAssertEqual(field.text, "\n B")
        field.selectedRange = NSRange(location: 1, length: 1)
        XCTAssertTrue(target.paste("東京\n\tX"))
        XCTAssertEqual(field.text, "\n東京\n\tXB")
        XCTAssertFalse(target.paste(""))
        XCTAssertEqual(field.mode, .closed)
        XCTAssertFalse(field.isFirstResponder)
    }

    @MainActor func testLocalKeyboardEditsSelectionAndKeepsEnterInDraft() {
        let editor = UITextView()
        let input = VoiceDraftLocalInput()
        editor.text = "a👩🏽‍💻b"
        editor.selectedRange = (editor.text as NSString).range(of: "👩🏽‍💻")
        input.apply(.key(.two, modifiers: [.shift]), to: editor)
        input.apply(.key(.returnKey, modifiers: []), to: editor)
        input.apply(.text(JapaneseSample.text("country.language")), to: editor)
        XCTAssertEqual(editor.text, "a@\n" + JapaneseSample.text("country.language") + "b")
    }

    @MainActor func testLocalKeyboardMovesAcrossWholeCharactersAndDeletesSelection() {
        let editor = UITextView()
        let input = VoiceDraftLocalInput()
        let emoji = "👩🏽‍💻"
        editor.text = "A" + emoji + "Z"
        editor.selectedRange = NSRange(location: 1, length: 0)
        input.apply(.key(.rightArrow, modifiers: [.shift]), to: editor)
        XCTAssertEqual(editor.selectedRange, (editor.text as NSString).range(of: emoji))
        input.apply(.key(.delete, modifiers: []), to: editor)
        XCTAssertEqual(editor.text, "AZ")
        input.apply(.key(.leftArrow, modifiers: []), to: editor)
        input.apply(.key(.delete, modifiers: []), to: editor)
        XCTAssertEqual(editor.text, "Z")
    }

    @MainActor func testChangingDirectionShrinksDraftSelection() {
        let editor = UITextView()
        let input = VoiceDraftLocalInput()
        editor.text = "abcd"
        editor.selectedRange = NSRange(location: 3, length: 0)
        for key in [GuestInputFrame.Key.leftArrow, .leftArrow, .rightArrow] {
            input.apply(.key(key, modifiers: [.shift]), to: editor)
        }
        XCTAssertEqual(editor.selectedRange, NSRange(location: 2, length: 1))
        input.apply(.key(.a, modifiers: [.shift]), to: editor)
        XCTAssertEqual(editor.text, "abAd")
    }

    func testDictationUsesPreferredLanguageFromClosedRow() {
        XCTAssertEqual(VoiceDraftTranscription.locale(preferred: ["ja-JP", "en-US"]).identifier, "ja-JP")
        XCTAssertEqual(VoiceDraftTranscription.locale(preferred: []).identifier, Locale.current.identifier)
    }

    func testDictationRevisionsPreserveTypedPrefixAndDoNotRepeatPartialWords() {
        let prefix = JapaneseSample.text("meeting.prefix")
        let reading = JapaneseSample.text("meeting.reading")
        let candidate = JapaneseSample.text("meeting.candidate")
        let suffix = JapaneseSample.text("kana.suffix")
        let japanese = VoiceDraftTranscription(initialText: prefix)
        XCTAssertEqual(japanese.replacingPartial(with: reading), prefix + reading)
        let corrected = japanese.replacingPartial(with: candidate)
        XCTAssertEqual(corrected, prefix + candidate)
        let nextRecording = VoiceDraftTranscription(initialText: corrected)
        XCTAssertEqual(nextRecording.replacingPartial(with: suffix), prefix + candidate + suffix)

        let english = VoiceDraftTranscription(initialText: "Please")
        XCTAssertEqual(english.replacingPartial(with: "run"), "Please run")
        XCTAssertEqual(english.replacingPartial(with: "run tests"), "Please run tests")
        let afterNewline = VoiceDraftTranscription(initialText: "line 1\n")
        XCTAssertEqual(afterNewline.replacingPartial(with: "line 2"), "line 1\nline 2")
        XCTAssertEqual(VoiceDraftTranscription(initialText: "").replacingPartial(with: "echo"), "echo")
    }
}

@MainActor
private final class DraftTestPress: UILongPressGestureRecognizer {
    private var phase = UIGestureRecognizer.State.possible
    private var point = CGPoint.zero
    weak var coordinateView: UIView?

    override var state: UIGestureRecognizer.State {
        get { phase }
        set { phase = newValue }
    }

    override func location(in view: UIView?) -> CGPoint {
        coordinateView = view
        return point
    }

    func send(_ phase: UIGestureRecognizer.State, at point: CGPoint, to field: VoiceDraftTextView) {
        self.phase = phase
        self.point = point
        field.dragPanel(self)
    }
}
#endif
