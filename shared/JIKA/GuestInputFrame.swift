import Foundation

/// Input sent by the viewer during an explicitly enabled guest control session.
enum GuestInputFrame: Codable, Equatable, Sendable {
    enum Key: String, Codable, Sendable {
        case returnKey, tab, escape, backspace, delete, space
        case leftArrow, rightArrow, upArrow, downArrow
        case home, end, pageUp, pageDown
        case a, b, c, d, e, f, g, h, i, j, k, l, m, n, o, p, q, r, s, t, u, v, w, x, y, z
        case zero = "0", one = "1", two = "2", three = "3", four = "4", five = "5"
        case six = "6", seven = "7", eight = "8", nine = "9"
        case minus = "-", equal = "=", leftBracket = "[", rightBracket = "]", backslash = "\\"
        case semicolon = ";", quote = "'", comma = ",", period = ".", slash = "/", grave = "\u{60}"

        private static let shiftedKeys = Dictionary(uniqueKeysWithValues: zip(
            "!@#$%^&*()_+{}|:\"<>?~",
            "1234567890-=[]\\;',./\u{60}"
        ))

        /// Physical ANSI keys for shortcuts, independent of the viewer's input source.
        static func fromASCII(_ text: String) -> (key: Key, shifted: Bool)? {
            guard text.utf8.count == 1, let character = text.first else { return nil }
            if character == " " { return (.space, false) }
            if let key = Key(rawValue: text.lowercased()) { return (key, character.isUppercase) }
            guard let unshifted = shiftedKeys[character], let key = Key(rawValue: String(unshifted)) else { return nil }
            return (key, true)
        }

        func printableText(shifted: Bool) -> String? {
            guard rawValue.utf8.count == 1, let character = rawValue.first else { return nil }
            if shifted, let symbol = Self.shiftedKeys.first(where: { $0.value == character }) {
                return String(symbol.key)
            }
            return shifted ? rawValue.uppercased() : rawValue
        }
    }

    enum Modifier: String, Codable, CaseIterable, Sendable {
        case shift, control, option, command
    }

    enum PointerPress: String, Codable, Sendable { case click, doubleClick, secondaryClick, beginDrag }

    case wakeDisplay
    case heldModifiers([Modifier])
    case modifiedPointer(PointerPress, x: Double, y: Double, modifiers: [Modifier])
    case movePointer(x: Double, y: Double)
    case click(x: Double, y: Double)
    case doubleClick(x: Double, y: Double)
    case secondaryClick(x: Double, y: Double)
    case beginDrag(x: Double, y: Double)
    case moveDrag(x: Double, y: Double)
    case endDrag(x: Double, y: Double)
    case scroll(x: Double, y: Double, deltaX: Double, deltaY: Double)
    case text(String)
    case key(Key, modifiers: [Modifier])

    // Keep in sync with maxGuestInputBytes in transport.html.
    static let maximumBytes = 1024
    static let maximumTextBytes = 256
    static let maximumScrollDelta = 120.0

    var isValid: Bool {
        switch self {
        case .wakeDisplay: return true
        case let .modifiedPointer(_, x, y, modifiers): return Self.validPosition(x, y) && Self.validModifiers(modifiers)
        case let .movePointer(x, y), let .click(x, y), let .doubleClick(x, y), let .secondaryClick(x, y), let .beginDrag(x, y),
             let .moveDrag(x, y), let .endDrag(x, y):
            return Self.validPosition(x, y)
        case let .scroll(x, y, deltaX, deltaY):
            let range = -Self.maximumScrollDelta...Self.maximumScrollDelta
            return Self.validPosition(x, y) && deltaX.isFinite && deltaY.isFinite &&
                range.contains(deltaX) && range.contains(deltaY) && (deltaX != 0 || deltaY != 0)
        case let .text(text):
            return !text.isEmpty && text.utf8.count <= Self.maximumTextBytes &&
                text.unicodeScalars.allSatisfy { scalar in
                    switch scalar.properties.generalCategory {
                    case .control, .lineSeparator, .paragraphSeparator: return false
                    default: return true
                    }
                }
        case let .key(_, modifiers), let .heldModifiers(modifiers): return Self.validModifiers(modifiers)
        }
    }

    /// Only adjacent samples of the same kind can replace one another in the send queue.
    func canReplaceQueuedPosition(_ previous: Self?) -> Bool {
        switch (self, previous) {
        case (.movePointer, .movePointer?), (.moveDrag, .moveDrag?): return true
        default: return false
        }
    }

    static func decode(_ text: String) -> Self? {
        guard text.utf8.count <= maximumBytes,
              let frame = try? JSONDecoder().decode(Self.self, from: Data(text.utf8)), frame.isValid else {
            return nil
        }
        return frame
    }

    private static func validPosition(_ x: Double, _ y: Double) -> Bool {
        x.isFinite && y.isFinite && (0...1).contains(x) && (0...1).contains(y)
    }

    private static func validModifiers(_ modifiers: [Modifier]) -> Bool {
        modifiers.count <= Modifier.allCases.count && Set(modifiers).count == modifiers.count
    }
}
