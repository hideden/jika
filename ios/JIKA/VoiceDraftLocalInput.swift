import UIKit

/// The custom keyboard edits the same selection and text storage as the system keyboard.
@MainActor
final class VoiceDraftLocalInput {
    private var selectionAnchor: Int?

    func apply(_ frame: GuestInputFrame, to editor: UITextView) {
        switch frame {
        case .text(let text):
            editor.insertText(text)
        case let .key(key, modifiers):
            let shift = modifiers.contains(.shift)
            if modifiers.contains(.command) {
                switch key {
                case .a: editor.selectAll(nil)
                case .c: editor.copy(nil)
                case .v: editor.paste(nil)
                case .x: editor.cut(nil)
                case .z: shift ? editor.undoManager?.redo() : editor.undoManager?.undo()
                case .leftArrow: move(.home, extending: shift, in: editor)
                case .rightArrow: move(.end, extending: shift, in: editor)
                case .upArrow: move(.pageUp, extending: shift, in: editor)
                case .downArrow: move(.pageDown, extending: shift, in: editor)
                default: break
                }
                return
            }
            if modifiers.contains(.control) {
                switch key {
                case .a: move(.home, extending: shift, in: editor)
                case .e: move(.end, extending: shift, in: editor)
                case .h: editor.deleteBackward()
                case .d: deleteForward(in: editor)
                default: break
                }
                return
            }
            switch key {
            case .backspace: editor.deleteBackward()
            case .delete: deleteForward(in: editor)
            case .returnKey: editor.insertText("\n")
            case .space: editor.insertText(" ")
            case .tab: if !shift { editor.insertText("\t") }
            case .leftArrow, .rightArrow, .upArrow, .downArrow, .home, .end, .pageUp, .pageDown:
                move(key, extending: shift, in: editor)
            default:
                if !modifiers.contains(.option), let text = key.printableText(shifted: shift) {
                    editor.insertText(text)
                }
            }
        default: break
        }
    }

    private func deleteForward(in editor: UITextView) {
        guard let selection = editor.selectedTextRange else { return }
        if selection.isEmpty {
            let text = editor.text as NSString
            let offset = editor.selectedRange.location
            guard offset < text.length else { return }
            editor.selectedRange = text.rangeOfComposedCharacterSequence(at: offset)
        }
        editor.deleteBackward()
    }

    private func move(_ key: GuestInputFrame.Key, extending: Bool, in editor: UITextView) {
        guard let selection = editor.selectedTextRange else { return }
        let backward = [.leftArrow, .upArrow, .home, .pageUp].contains(key)
        let selected = editor.selectedRange
        let wasExtendingBackward = !selection.isEmpty && selectionAnchor == NSMaxRange(selected)
        let caret = (extending ? wasExtendingBackward : backward) ? selection.start : selection.end
        let offset = editor.offset(from: editor.beginningOfDocument, to: caret)
        let text = editor.text as NSString
        let destination: UITextPosition?
        switch key {
        case .leftArrow, .rightArrow:
            if !extending && !selection.isEmpty {
                destination = caret
            } else if backward && offset > 0 {
                let range = text.rangeOfComposedCharacterSequence(at: offset - 1)
                destination = editor.position(from: editor.beginningOfDocument, offset: range.location)
            } else if !backward && offset < text.length {
                let range = text.rangeOfComposedCharacterSequence(at: offset)
                destination = editor.position(from: editor.beginningOfDocument, offset: NSMaxRange(range))
            } else { destination = caret }
        case .upArrow, .downArrow:
            destination = editor.position(from: caret, in: backward ? .up : .down, offset: 1)
        case .home, .end:
            var start = 0, end = 0
            text.getLineStart(&start, end: nil, contentsEnd: &end, for: NSRange(location: offset, length: 0))
            destination = editor.position(from: editor.beginningOfDocument, offset: backward ? start : end)
        case .pageUp: destination = editor.beginningOfDocument
        case .pageDown: destination = editor.endOfDocument
        default: return
        }
        guard let destination else { return }
        let anchor = extending ? (wasExtendingBackward ? selection.end : selection.start) : destination
        let movingBackward = editor.compare(destination, to: anchor) == .orderedAscending
        editor.selectedTextRange = editor.textRange(from: movingBackward ? destination : anchor,
                                                    to: movingBackward ? anchor : destination)
        selectionAnchor = extending ? editor.offset(from: editor.beginningOfDocument, to: anchor) : nil
        editor.scrollRangeToVisible(editor.selectedRange)
    }
}
