import AppKit
import Carbon.HIToolbox
import SwiftUI

struct MacScreenSwipeControls: View {
    @AppStorage(MacScreenSharingPreferences.threeFingerSwipesKey) private var enabled = false
    @AppStorage(ScreenSwipeMode.preferenceKey) private var mode = ScreenSwipeMode.shortcut

    var body: some View {
        Toggle(isOn: $enabled) {
            VStack(alignment: .leading, spacing: 4) {
                Text("screen.trackpad.three.finger.swipes")
                if enabled {
                    Text("screen.trackpad.swipes.hint")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .toggleStyle(.switch)
        .accessibilityLabel(Text("screen.trackpad.three.finger.swipes"))
        .accessibilityIdentifier("mac.settings.screen.threeFingerSwipes")
        if enabled {
            VStack(alignment: .leading, spacing: 4) {
                Picker("screen.gesture.swipe.mode", selection: $mode) {
                    Text("screen.gesture.swipe.direct").tag(ScreenSwipeMode.direct)
                    Text("screen.gesture.swipe.shortcut").tag(ScreenSwipeMode.shortcut)
                }
                .pickerStyle(.menu)
                .accessibilityIdentifier("mac.settings.screen.swipeMode")
                Group {
                    if mode == .direct {
                        Text("screen.trackpad.direct.hint")
                    } else {
                        Text("screen.gesture.swipe.shortcut.hint")
                    }
                }
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct MacScreenShortcutSettings: View {
    var body: some View {
        Section {
            ForEach(ScreenSystemAction.allCases, id: \.self) { action in
                MacScreenShortcutRow(action: action)
            }
        } header: {
            Text("screen.shortcut.section")
        } footer: {
            Text("screen.shortcut.settings.hint")
        }
    }
}

private struct MacScreenShortcutRow: View {
    let action: ScreenSystemAction
    @AppStorage private var stored: Data?
    @State private var recording = false

    init(action: ScreenSystemAction) {
        self.action = action
        _stored = AppStorage(MacScreenShortcutPreferences.storageKey(for: action))
    }

    var body: some View {
        let shortcut = MacScreenShortcutPreferences.resolved(for: action, stored: stored)
        LabeledContent(action.title) {
            Button(shortcut?.label ?? L("screen.shortcut.unassigned")) { recording = true }
                .monospaced()
                .accessibilityLabel(Text(action.title))
                .accessibilityValue(Text(shortcut?.label ?? L("screen.shortcut.unassigned")))
                .accessibilityIdentifier("mac.settings.shortcut." + action.rawValue)
            Menu {
                Button("screen.shortcut.unassigned") { save(nil) }
                Button("settings.restore.defaults") { stored = nil }
            } label: {
                Label("screen.shortcut.options", systemImage: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .labelStyle(.iconOnly)
            .fixedSize()
        }
        .sheet(isPresented: $recording) {
            MacScreenShortcutRecorder(action: action) { shortcut in
                save(shortcut)
                recording = false
            } cancel: {
                recording = false
            }
        }
    }

    private func save(_ shortcut: MacScreenShortcut?) {
        if let encoded = try? JSONEncoder().encode(shortcut) { stored = encoded }
    }
}

private struct MacScreenShortcutRecorder: View {
    let action: ScreenSystemAction
    let save: (MacScreenShortcut) -> Void
    let cancel: () -> Void
    @State private var selectedModifiers: NSEvent.ModifierFlags = []

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(action.title).font(.headline)
            Text("screen.shortcut.record.hint")
            HStack {
                ForEach(MacScreenShortcut.modifierKeys, id: \.modifier) { key in
                    Toggle(isOn: Binding(
                        get: { selectedModifiers.contains(key.flag) },
                        set: { on in
                            if on { selectedModifiers.insert(key.flag) } else { selectedModifiers.remove(key.flag) }
                        }
                    )) {
                        Text(verbatim: key.symbol)
                    }
                    .toggleStyle(.button)
                    .accessibilityLabel(Text(modifierName(key.modifier)))
                }
            }
            HStack {
                Spacer()
                Button("action.cancel", action: cancel)
            }
        }
        .padding(22)
        .frame(width: 360)
        .background(ShortcutKeyCapture { event in
            let shortcut = MacScreenShortcut(event: event, selectedModifiers: selectedModifiers)
            if Int(event.keyCode) == kVK_Escape, shortcut.modifiers.isEmpty { cancel() }
            else { save(shortcut) }
        })
    }

    private func modifierName(_ modifier: GuestInputFrame.Modifier) -> String {
        switch modifier {
        case .control: L("screen.shortcut.modifier.control")
        case .option: L("screen.shortcut.modifier.option")
        case .shift: L("screen.shortcut.modifier.shift")
        case .command: L("screen.shortcut.modifier.command")
        }
    }
}

/// Record keys only in this sheet. The modifier buttons also allow entering a chord
/// one key at a time when a system or third-party shortcut consumes it before AppKit.
private struct ShortcutKeyCapture: NSViewRepresentable {
    let receive: (NSEvent) -> Void

    func makeNSView(context: Context) -> CaptureView { CaptureView() }
    func updateNSView(_ view: CaptureView, context: Context) { view.receive = receive }
    static func dismantleNSView(_ view: CaptureView, coordinator: ()) { view.detach() }

    final class CaptureView: NSView {
        var receive: ((NSEvent) -> Void)?
        private var monitor: Any?
        private var hotKeyMode: UnsafeMutableRawPointer?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            detach()
            guard let window else { return }
            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(start), name: NSWindow.didBecomeKeyNotification, object: window)
            center.addObserver(self, selector: #selector(stop), name: NSWindow.didResignKeyNotification, object: window)
            if window.isKeyWindow { start() }
        }

        func detach() {
            NotificationCenter.default.removeObserver(self)
            stop()
        }

        @objc private func start() {
            guard monitor == nil else { return }
            hotKeyMode = PushSymbolicHotKeyMode(OptionBits(kHIHotKeyModeAllDisabledExceptUniversalAccess))
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                let captured = MainActor.assumeIsolated {
                    guard let self, let window = self.window, event.window === window, window.isKeyWindow else { return false }
                    if !event.isARepeat { self.receive?(event) }
                    return true
                }
                return captured ? nil : event
            }
        }

        @objc private func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            if let hotKeyMode { PopSymbolicHotKeyMode(hotKeyMode) }
            hotKeyMode = nil
        }
    }
}
