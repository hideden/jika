import Combine
import Foundation

enum ScreenClosedRowAction {
    case key(GuestInputFrame.Key)
    case chord(GuestInputFrame.Key, [GuestInputFrame.Modifier])
    case modifier(GuestInputFrame.Modifier)
    case shortcuts, dictation, paste

    init?(id: String) {
        switch id {
        case "dictation": self = .dictation
        case "paste": self = .paste
        case "backtab": self = .chord(.tab, [.shift])
        case "commandEnter": self = .chord(.returnKey, [.command])
        case "enter": self = .key(.returnKey)
        case "left": self = .key(.leftArrow)
        case "down": self = .key(.downArrow)
        case "up": self = .key(.upArrow)
        case "right": self = .key(.rightArrow)
        case "ctrl": self = .modifier(.control)
        case "alt": self = .modifier(.option)
        case "shift": self = .modifier(.shift)
        case "command": self = .modifier(.command)
        case "shortcuts": self = .shortcuts
        default:
            guard let key = GuestInputFrame.Key(rawValue: id) else { return nil }
            self = .key(key)
        }
    }

    var repeats: Bool {
        if case .key = self { return true }
        return false
    }

    @MainActor func perform(with input: ScreenAccessoryInput, tapCount: Int = 1, openDictation: () -> Void) {
        switch self {
        case .key(let key): input.send(.key(key, modifiers: []))
        case .chord(let key, let modifiers): input.performCommand(.key(key, modifiers: modifiers))
        case .modifier(let modifier): input.tap(modifier, count: tapCount)
        case .shortcuts: input.toggleCommands()
        case .dictation: openDictation()
        case .paste: break // The system paste control delivers the clipboard contents.
        }
    }
}

/// The touch surface, software keyboard and accessory share one set of modifiers per connection.
@MainActor
final class ScreenAccessoryInput: ObservableObject {
    typealias Modifier = GuestInputFrame.Modifier
    enum Mode { case off, once, locked }

    @Published private var modes: [Modifier: Mode] = [:]
    @Published private(set) var showsCommands = false
    let pressedModifiersConsumed = PassthroughSubject<Void, Never>()
    private var pressedModifiers = Set<Modifier>()
    private var heldControls = GuestInputFrame.HeldControls()
    private var controlsOwner: UUID?
    private let emit: (GuestInputFrame) -> Void

    init(send: @escaping (GuestInputFrame) -> Void) { emit = send }

    func state(of modifier: Modifier) -> Mode { modes[modifier] ?? .off }

    func tap(_ modifier: Modifier, count: Int = 1, showCommands: Bool = true) {
        let previous = heldModifiers
        if count == 2 {
            if state(of: modifier) != .locked {
                modes[modifier] = .locked
                updateHeldModifiers(from: previous)
            }
            dismissCommands()
            return
        }
        switch state(of: modifier) {
        case .off:
            modes[modifier] = .once
        case .once:
            modes.removeValue(forKey: modifier)
        case .locked:
            modes.removeValue(forKey: modifier)
            updateHeldModifiers(from: previous)
        }
        if modifier == .command { showsCommands = showCommands && state(of: .command) == .once }
    }

    func dismissCommands() { if showsCommands { showsCommands = false } }
    func toggleCommands() { showsCommands.toggle() }

    private var heldModifiers: [Modifier] {
        Modifier.allCases.filter { pressedModifiers.contains($0) || modes[$0] == .locked }
    }

    func setPressedModifiers(_ modifiers: [Modifier]) {
        let previous = heldModifiers
        pressedModifiers = Set(modifiers)
        updateHeldModifiers(from: previous)
    }

    func setHeldControls(_ controls: GuestInputFrame.HeldControls, owner: UUID) {
        guard controls.isValid, !controls.isEmpty || controlsOwner == owner else { return }
        if let previous = controlsOwner, previous != owner { clearHeldControls() }
        guard controls != heldControls else { return }
        controlsOwner = controls.isEmpty ? nil : owner
        heldControls = controls
        emit(.heldControls(controls))
    }

    private func clearHeldControls() {
        if !heldControls.isEmpty { emit(.heldControls(.init())) }
        heldControls = .init()
        controlsOwner = nil
    }

    private func updateHeldModifiers(from previous: [Modifier]) {
        let next = heldModifiers
        if next != previous { emit(.heldModifiers(next)) }
    }

    private var armedModifiers: [Modifier] { Modifier.allCases.filter { modes[$0] == .once } }

    private func didSendInput() {
        if !pressedModifiers.isEmpty { pressedModifiersConsumed.send() }
        if modes.values.contains(.once) { modes = modes.filter { $0.value == .locked } }
        dismissCommands()
    }

    /// A named action has its own chord, even when a modifier is armed on the viewer.
    func performCommand(_ frame: GuestInputFrame, consuming: Bool = true) {
        let modifiers: [Modifier]
        switch frame {
        case let .key(_, flags): modifiers = flags
        case .systemAction: modifiers = [] // The Mac supplies its own configured modifiers.
        default: return
        }
        let held = heldModifiers
        let needed = held.filter { modifiers.contains($0) }
        let controls = heldControls
        let keptKeys = controls.keys.filter { key in key.modifier.map(modifiers.contains) ?? true }
        if keptKeys != controls.keys { emit(.heldControls(.init(keys: keptKeys, mouse: controls.mouse))) }
        if needed != held { emit(.heldModifiers(needed)) }
        emit(frame)
        if needed != held { emit(.heldModifiers(held)) }
        if keptKeys != controls.keys { emit(.heldControls(controls)) }
        if consuming { didSendInput() }
    }

    /// The custom layout already resolved a symbol from Shift or a flick.
    func sendLiteral(_ text: String, local: Bool = false, consuming: Bool = true) {
        let frame = GuestInputFrame.text(text)
        guard local || frame.isValid else { return }
        emit(frame)
        if consuming { didSendInput() }
    }

    func send(_ frame: GuestInputFrame) {
        let armed = armedModifiers
        switch frame {
        case .systemAction:
            performCommand(frame)
            return
        case let .key(key, physical):
            let combined = Modifier.allCases.filter { armed.contains($0) || physical.contains($0) }
            emit(.key(key, modifiers: combined))
        case let .text(value):
            // UIKit commits composed text as Unicode. Only a single printable key with
            // modifiers becomes a physical chord; multi-character commits stay together.
            if (!modes.isEmpty || !pressedModifiers.isEmpty), let ascii = GuestInputFrame.Key.fromASCII(value) {
                let flags = Modifier.allCases.filter { armed.contains($0) || ($0 == .shift && ascii.shifted) }
                emit(.key(ascii.key, modifiers: flags))
            } else {
                emit(frame)
            }
        case let .click(x, y):
            emit(armed.isEmpty ? frame : .modifiedPointer(.click, x: x, y: y, modifiers: armed))
        case let .doubleClick(x, y):
            emit(armed.isEmpty ? frame : .modifiedPointer(.doubleClick, x: x, y: y, modifiers: armed))
        case let .secondaryClick(x, y):
            emit(armed.isEmpty ? frame : .modifiedPointer(.secondaryClick, x: x, y: y, modifiers: armed))
        case let .beginDrag(x, y):
            emit(armed.isEmpty ? frame : .modifiedPointer(.beginDrag, x: x, y: y, modifiers: armed))
        default:
            // Hover, scroll and drag samples do not consume a pending click/key chord.
            emit(frame)
            return
        }
        didSendInput()
    }

    func releaseAll(from owner: UUID) {
        guard controlsOwner == nil || controlsOwner == owner else { return }
        releaseAll()
    }

    func releaseAll() {
        let wasHolding = !heldModifiers.isEmpty
        clearHeldControls()
        grantEnded()
        if wasHolding { emit(.heldModifiers([])) }
    }

    /// The receiver releases its keys when the grant ends, including on transport loss.
    func grantEnded() {
        controlsOwner = nil
        heldControls = .init()
        pressedModifiers.removeAll()
        if !modes.isEmpty { modes = [:] }
        dismissCommands()
    }
}
