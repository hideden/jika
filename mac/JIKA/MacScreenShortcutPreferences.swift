import AppKit
import Carbon.HIToolbox

struct MacScreenShortcut: Codable, Equatable {
    let keyCode: CGKeyCode
    let modifiers: [GuestInputFrame.Modifier]
    let keyLabel: String

    static let modifierKeys: [(modifier: GuestInputFrame.Modifier, flag: NSEvent.ModifierFlags, symbol: String)] = [
        (.control, .control, "⌃"), (.option, .option, "⌥"), (.shift, .shift, "⇧"), (.command, .command, "⌘")
    ]

    init(keyCode: CGKeyCode, modifierFlags: NSEvent.ModifierFlags, keyLabel: String) {
        self.keyCode = keyCode
        self.modifiers = Self.modifierKeys.filter { modifierFlags.contains($0.flag) }.map(\.modifier)
        self.keyLabel = keyLabel
    }

    var flags: CGEventFlags {
        let native = Self.modifierKeys.filter { modifiers.contains($0.modifier) }
            .reduce(into: NSEvent.ModifierFlags()) { $0.insert($1.flag) }
        return CGEventFlags(rawValue: UInt64(native.rawValue))
    }

    var label: String {
        Self.modifierKeys.filter { modifiers.contains($0.modifier) }.map(\.symbol).joined() + keyLabel
    }

    init(event: NSEvent, selectedModifiers: NSEvent.ModifierFlags) {
        self.init(keyCode: event.keyCode, modifierFlags: event.modifierFlags.union(selectedModifiers),
                  keyLabel: Self.keyLabel(for: event))
    }

    private static func keyLabel(for event: NSEvent) -> String {
        switch Int(event.keyCode) {
        case kVK_UpArrow: return "↑"
        case kVK_DownArrow: return "↓"
        case kVK_LeftArrow: return "←"
        case kVK_RightArrow: return "→"
        case kVK_Space: return "␣"
        case kVK_Tab: return "⇥"
        case kVK_Return: return "↩"
        case kVK_ANSI_KeypadEnter: return "⌤"
        case kVK_Escape: return "⎋"
        case kVK_Delete: return "⌫"
        case kVK_ForwardDelete: return "⌦"
        case kVK_Home: return "↖"
        case kVK_End: return "↘"
        case kVK_PageUp: return "⇞"
        case kVK_PageDown: return "⇟"
        default: break
        }
        if let key = event.specialKey, (NSEvent.SpecialKey.f1.rawValue...NSEvent.SpecialKey.f35.rawValue).contains(key.rawValue) {
            return "F\(key.rawValue - NSEvent.SpecialKey.f1.rawValue + 1)"
        }
        if let characters = event.characters(byApplyingModifiers: []), !characters.isEmpty,
           characters.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) && $0.properties.generalCategory != .privateUse }) {
            return characters.uppercased()
        }
        return "⌨ \(event.keyCode)"
    }
}

enum MacScreenShortcutPreferences {
    static func storageKey(for action: ScreenSystemAction) -> String {
        "mac.screen.shortcut." + action.rawValue
    }

    static func shortcut(for action: ScreenSystemAction, in defaults: UserDefaults = .standard) -> MacScreenShortcut? {
        resolved(for: action, stored: defaults.data(forKey: storageKey(for: action)))
    }

    // An absent preference means the standard chord; the encoded JSON null explicitly disables it.
    static func resolved(for action: ScreenSystemAction, stored: Data?) -> MacScreenShortcut? {
        if let stored { return try? JSONDecoder().decode(MacScreenShortcut?.self, from: stored) }
        switch action {
        case .missionControl: return MacScreenShortcut(keyCode: CGKeyCode(kVK_UpArrow), modifierFlags: .control, keyLabel: "↑")
        case .previousDesktop: return MacScreenShortcut(keyCode: CGKeyCode(kVK_LeftArrow), modifierFlags: .control, keyLabel: "←")
        case .nextDesktop: return MacScreenShortcut(keyCode: CGKeyCode(kVK_RightArrow), modifierFlags: .control, keyLabel: "→")
        }
    }
}
