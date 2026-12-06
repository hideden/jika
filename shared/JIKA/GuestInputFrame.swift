import Foundation

enum ScreenSwipeMode: String {
    case shortcut, direct

    static let preferenceKey = "screen.swipe.mode"
}

enum ScreenSystemAction: String, Codable, CaseIterable, Sendable {
    case missionControl, previousDesktop, nextDesktop

    /// Finger travel in points, with positive Y pointing down.
    static func swipe(for delta: CGPoint, minimumTravel: CGFloat = 40) -> Self? {
        let (x, y) = (abs(delta.x), abs(delta.y))
        if x >= minimumTravel, x >= 1.25 * y { return delta.x < 0 ? .nextDesktop : .previousDesktop }
        if delta.y <= -minimumTravel, y >= 1.25 * x { return .missionControl }
        return nil
    }

    var title: String {
        switch self {
        case .missionControl: L(.screenShortcutMissionControl)
        case .previousDesktop: L(.screenShortcutPreviousDesktop)
        case .nextDesktop: L(.screenShortcutNextDesktop)
        }
    }

    var standardArrow: GuestInputFrame.Key {
        switch self {
        case .missionControl: .upArrow
        case .previousDesktop: .leftArrow
        case .nextDesktop: .rightArrow
        }
    }
}

struct TrackpadContact: Codable, Equatable, Sendable {
    let id: UInt8
    let x: Double
    let y: Double
}

struct TrackpadContactFrame: Codable, Equatable, Sendable {
    enum Phase: String, Codable, Sendable { case began, moved, ended, cancelled }
    let phase: Phase
    let contacts: [TrackpadContact]

    var isValid: Bool {
        switch phase {
        case .began, .moved:
            return (3...4).contains(contacts.count) && Set(contacts.map(\.id)) == Set(0..<UInt8(contacts.count)) &&
                contacts.allSatisfy { (0...1).contains($0.x) && (0...1).contains($0.y) }
        case .ended, .cancelled:
            return contacts.isEmpty
        }
    }
}

/// Input sent by the viewer during an explicitly enabled guest control session.
enum GuestInputFrame: Codable, Equatable, Sendable {
    enum Key: String, Codable, CaseIterable, Sendable {
        case returnKey, tab, escape, backspace, delete, space
        case leftArrow, rightArrow, upArrow, downArrow
        case home, end, pageUp, pageDown, insert
        case shiftLeft, shiftRight, controlLeft, controlRight, altLeft, altRight, metaLeft, metaRight
        case a, b, c, d, e, f, g, h, i, j, k, l, m, n, o, p, q, r, s, t, u, v, w, x, y, z
        case zero = "0", one = "1", two = "2", three = "3", four = "4", five = "5"
        case six = "6", seven = "7", eight = "8", nine = "9"
        case minus = "-", equal = "=", leftBracket = "[", rightBracket = "]", backslash = "\\"
        case semicolon = ";", quote = "'", comma = ",", period = ".", slash = "/", grave = "\u{60}"
        case isoSection, jisYen, jisUnderscore, jisEisu, jisKana, jisKeypadComma
        case keypadDecimal, keypadMultiply, keypadPlus, keypadClear, keypadDivide, keypadEnter, keypadMinus, keypadEquals
        case keypad0, keypad1, keypad2, keypad3, keypad4, keypad5, keypad6, keypad7, keypad8, keypad9
        case f1 = "F1", f2 = "F2", f3 = "F3", f4 = "F4", f5 = "F5", f6 = "F6", f7 = "F7", f8 = "F8"
        case f9 = "F9", f10 = "F10", f11 = "F11", f12 = "F12", f13 = "F13", f14 = "F14", f15 = "F15"
        case f16 = "F16", f17 = "F17", f18 = "F18", f19 = "F19", f20 = "F20"

        private static let shiftedKeys = Dictionary(uniqueKeysWithValues: zip(
            "!@#$%^&*()_+{}|:\"<>?~",
            "1234567890-=[]\\;',./\u{60}"
        ))

        private static let physicalCodes: [String: Self] = {
            var result: [String: Self] = [
                "Enter": .returnKey, "Escape": .escape, "Backspace": .backspace, "Space": .space,
                "Tab": .tab, "Delete": .delete, "Insert": .insert, "Home": .home, "End": .end,
                "PageUp": .pageUp, "PageDown": .pageDown, "ArrowLeft": .leftArrow, "ArrowRight": .rightArrow,
                "ArrowUp": .upArrow, "ArrowDown": .downArrow, "Minus": .minus, "Equal": .equal,
                "BracketLeft": .leftBracket, "BracketRight": .rightBracket, "Backslash": .backslash,
                "Semicolon": .semicolon, "Quote": .quote, "Comma": .comma, "Period": .period,
                "Slash": .slash, "Backquote": .grave, "IntlBackslash": .isoSection, "IntlYen": .jisYen,
                "IntlRo": .jisUnderscore, "Lang2": .jisEisu, "Lang1": .jisKana, "NumpadComma": .jisKeypadComma,
                "NumpadDecimal": .keypadDecimal, "NumpadMultiply": .keypadMultiply, "NumpadAdd": .keypadPlus,
                "NumLock": .keypadClear, "NumpadDivide": .keypadDivide, "NumpadEnter": .keypadEnter,
                "NumpadSubtract": .keypadMinus, "NumpadEqual": .keypadEquals,
                "ShiftLeft": .shiftLeft, "ShiftRight": .shiftRight, "ControlLeft": .controlLeft,
                "ControlRight": .controlRight, "AltLeft": .altLeft, "AltRight": .altRight,
                "MetaLeft": .metaLeft, "MetaRight": .metaRight
            ]
            for key in allCases {
                let raw = key.rawValue
                if raw.count == 1, raw.first?.isLetter == true { result["Key" + raw.uppercased()] = key }
                if raw.count == 1, raw.first?.isNumber == true {
                    result["Digit" + raw] = key
                    result["Numpad" + raw] = Self(rawValue: "keypad" + raw)
                }
                if raw.first == "F" { result[raw] = key }
            }
            return result
        }()

        init?(keyboardCode: String) {
            guard let key = Self.physicalCodes[keyboardCode] else { return nil }
            self = key
        }

        var modifier: Modifier? {
            switch self {
            case .shiftLeft, .shiftRight: .shift
            case .controlLeft, .controlRight: .control
            case .altLeft, .altRight: .option
            case .metaLeft, .metaRight: .command
            default: nil
            }
        }

        var legacyDefinitionKey: Bool {
            switch self {
            case .returnKey, .tab, .escape, .backspace, .delete, .space, .leftArrow, .rightArrow,
                 .upArrow, .downArrow, .home, .end, .pageUp, .pageDown: true
            default: rawValue.utf8.count == 1
            }
        }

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

        var physicalKey: Key {
            switch self {
            case .shift: .shiftLeft
            case .control: .controlLeft
            case .option: .altLeft
            case .command: .metaLeft
            }
        }

        init?(keyboardCode: String) {
            guard let modifier = Key(keyboardCode: keyboardCode)?.modifier else { return nil }
            self = modifier
        }
    }

    enum MouseButton: String, Codable, CaseIterable, Sendable { case primary, secondary }

    struct HeldControls: Codable, Equatable, Sendable {
        var keys: [Key] = []
        var mouse: [MouseButton] = []

        var isEmpty: Bool { keys.isEmpty && mouse.isEmpty }
        var isValid: Bool {
            keys.count <= 16 && Set(keys).count == keys.count &&
                mouse.count <= MouseButton.allCases.count && Set(mouse).count == mouse.count
        }
    }

    enum PointerPress: String, Codable, Sendable {
        case click, doubleClick, secondaryClick, beginDrag, middleClick, backClick, forwardClick
    }

    case wakeDisplay
    case heldModifiers([Modifier])
    case heldControls(HeldControls)
    case modifiedPointer(PointerPress, x: Double, y: Double, modifiers: [Modifier])
    case movePointer(x: Double, y: Double)
    case click(x: Double, y: Double)
    case doubleClick(x: Double, y: Double)
    case secondaryClick(x: Double, y: Double)
    case beginDrag(x: Double, y: Double)
    case moveDrag(x: Double, y: Double)
    case endDrag(x: Double, y: Double)
    /// x/y are a routing hint for older hosts. The Mac scrolls at its current cursor position.
    case scroll(x: Double, y: Double, deltaX: Double, deltaY: Double)
    case text(String)
    case key(Key, modifiers: [Modifier])
    case systemAction(ScreenSystemAction)
    case trackpad(TrackpadContactFrame)

    // Keep in sync with maxGuestInputBytes in transport.html.
    static let maximumBytes = 1024
    static let maximumTextBytes = 256
    static let maximumScrollDelta = 120.0

    var releasesHeldInput: Bool {
        self == .heldModifiers([]) || self == .heldControls(HeldControls())
    }

    var isValid: Bool {
        switch self {
        case .wakeDisplay, .systemAction: return true
        case .heldControls(let held): return held.isValid
        case let .trackpad(frame): return frame.isValid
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

    /// Merge adjacent motion without crossing a click, a direction change, or another scroll target.
    func coalesced(after previous: Self) -> Self? {
        switch (self, previous) {
        case (.movePointer, .movePointer), (.moveDrag, .moveDrag): return self
        case let (.trackpad(sample), .trackpad(older))
            where sample.phase == .moved && older.phase == .moved && sample.contacts.count == older.contacts.count:
            return self
        case let (.scroll(x, y, dx, dy), .scroll(px, py, pdx, pdy)):
            guard x == px, y == py, dx * pdx >= 0, dy * pdy >= 0 else { return nil }
            let combined = Self.scroll(x: x, y: y, deltaX: dx + pdx, deltaY: dy + pdy)
            return combined.isValid ? combined : nil
        default: return nil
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
