import AppKit
import ServiceManagement
import SwiftUI

enum MacLaunchPreferences {
    static let skipShellOnLaunchKey = "mac.launch.skipShell"
    // A new install opens Home, so the first window isn't an unexplained shell.
    static let skipShellOnLaunchByDefault = true
    static let addCommandToPathKey = "mac.terminal.addCommandToPath"
    static let addCommandToPathByDefault = true

    /// Run before anything writes preferences, while a new install still has none.
    /// Earlier versions opened a shell when this was unset, so existing installs keep doing that.
    static func settleSkipShellOnLaunch(in defaults: UserDefaults, domain: String?) {
        guard defaults.object(forKey: skipShellOnLaunchKey) == nil else { return }
        let existingInstall = domain.flatMap(defaults.persistentDomain(forName:))?.isEmpty == false
        defaults.set(existingInstall ? false : skipShellOnLaunchByDefault, forKey: skipShellOnLaunchKey)
    }

    static func skipsShellOnLaunch(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: skipShellOnLaunchKey) as? Bool ?? skipShellOnLaunchByDefault
    }
}

enum MacDisplayAwakeMode: String, Codable, CaseIterable, Sendable {
    case whileRunning, whileSharing
}

enum MacScreenSharingPreferences {
    static let sendShortcutsKey = "mac.screen.sendShortcuts"
    static let threeFingerSwipesKey = "mac.screen.threeFingerSwipesEnabled"
    static let displayAwakeEnabledKey = "mac.screen.displayAwakeEnabled"
    static let displayAwakeModeKey = "mac.screen.displayAwakeMode"
    static let keepAwakeWithLidClosedKey = "mac.screen.keepAwakeWithLidClosed"
    static let blockScreenControlOfJIKAKey = "blockScreenControlOfJIKA"
    static let didChange = Notification.Name("jika.macScreenSharingPreferencesDidChange")

    static func migrateDisplayAwakePreference(in defaults: UserDefaults = .standard) {
        guard defaults.object(forKey: displayAwakeEnabledKey) == nil else { return }
        // Older versions used a single value: "system" (or no preference) meant off.
        let storedMode = defaults.string(forKey: displayAwakeModeKey).flatMap(MacDisplayAwakeMode.init(rawValue:))
        defaults.set(storedMode != nil, forKey: displayAwakeEnabledKey)
        if storedMode == nil { defaults.set(MacDisplayAwakeMode.whileRunning.rawValue, forKey: displayAwakeModeKey) }
    }

    static func displayAwakeMode(in defaults: UserDefaults = .standard) -> MacDisplayAwakeMode {
        defaults.string(forKey: displayAwakeModeKey).flatMap(MacDisplayAwakeMode.init(rawValue:)) ?? .whileRunning
    }

    static func setDisplayAwakeEnabled(_ enabled: Bool, in defaults: UserDefaults = .standard) {
        guard enabled != defaults.bool(forKey: displayAwakeEnabledKey) else { return }
        defaults.set(enabled, forKey: displayAwakeEnabledKey)
        NotificationCenter.default.post(name: didChange, object: defaults)
    }

    static func saveDisplayAwakeMode(_ mode: MacDisplayAwakeMode, in defaults: UserDefaults = .standard) {
        guard mode != displayAwakeMode(in: defaults) else { return }
        defaults.set(mode.rawValue, forKey: displayAwakeModeKey)
        NotificationCenter.default.post(name: didChange, object: defaults)
    }

    static func setKeepAwakeWithLidClosed(_ enabled: Bool, in defaults: UserDefaults = .standard) {
        guard enabled != defaults.bool(forKey: keepAwakeWithLidClosedKey) else { return }
        defaults.set(enabled, forKey: keepAwakeWithLidClosedKey)
        NotificationCenter.default.post(name: didChange, object: defaults)
    }
}

enum MacPreferencesSection: String, CaseIterable {
    case connection, terminal, screen, mcp, general, debugLog

    var title: String {
        switch self {
        case .mcp: L("mcp.title")
        case .terminal: L("terminal.title")
        case .screen: L("screen.sharing.title")
        case .connection: L("connection.list.title")
        case .general: L("settings.general")
        case .debugLog: L("debug.log.title")
        }
    }

    var symbol: String {
        switch self {
        case .mcp: "switch.2"
        case .terminal: "terminal"
        case .screen: "display"
        case .connection: "network"
        case .general: "gearshape"
        case .debugLog: "list.bullet.rectangle"
        }
    }
}

@MainActor
struct MacPreferencesView: View {
    @Binding var section: MacPreferencesSection
    @ObservedObject var connections: OutgoingConnections
    @ObservedObject private var displayAwakeController = MacDisplayAwakeController.shared
    @AppStorage(MacScreenSharingPreferences.displayAwakeEnabledKey) private var displayAwakeEnabled = false
    @AppStorage(MacScreenSharingPreferences.displayAwakeModeKey) private var displayAwakeMode = MacDisplayAwakeMode.whileRunning
    @AppStorage(MacScreenSharingPreferences.keepAwakeWithLidClosedKey) private var keepAwakeWithLidClosed = false
    @AppStorage(MacScreenSharingPreferences.blockScreenControlOfJIKAKey) private var blockScreenControlOfJIKA = false
    @AppStorage(MacScreenSharingPreferences.sendShortcutsKey) private var sendShortcuts = false
    private var model: SessionModel { connections.setup }

    var body: some View {
        GeometryReader { area in
            if area.size.width >= 600 {
                HStack(spacing: 0) {
                    VStack(alignment: .leading, spacing: 0) {
                        Text("settings.title").font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(JIKAStyle.muted)
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .accessibilityAddTraits(.isHeader)
                        ForEach(MacPreferencesSection.allCases, id: \.self) { item in
                            Button { section = item } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: item.symbol).frame(width: 17)
                                    Text(item.title)
                                    Spacer()
                                }
                                .font(.system(size: 13, weight: item == section ? .semibold : .regular))
                                .padding(.horizontal, 10)
                                .frame(height: 30)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(item == section ? JIKAStyle.accentText : JIKAStyle.ink)
                            .background(item == section ? JIKAStyle.accentSoft : .clear, in: RoundedRectangle(cornerRadius: JIKAStyle.insetRadius))
                            .accessibilityAddTraits(item == section ? .isSelected : [])
                            .accessibilityIdentifier("mac.settings." + item.rawValue)
                        }
                        Spacer()
                        versionFooter.padding(.horizontal, 10)
                    }
                    .padding(.horizontal, 10).padding(.top, 8)
                    .frame(width: min(236, max(180, area.size.width * 0.24)))
                    .background(JIKAStyle.sidebar)
                    Divider()
                    form.frame(maxWidth: section == .debugLog ? .infinity : 590).frame(maxWidth: .infinity)
                }
            } else {
                VStack(spacing: 0) {
                    HStack {
                        Picker("settings.title", selection: $section) {
                            ForEach(MacPreferencesSection.allCases, id: \.self) { Text($0.title).tag($0) }
                        }
                        .fixedSize()
                        Spacer()
                    }
                    .padding(.horizontal, 14).frame(height: 44).background(JIKAStyle.sidebar)
                    Divider()
                    form
                    versionFooter.padding(.horizontal, 14)
                }
            }
        }
        .background(JIKAStyle.canvas)
    }

    private var versionFooter: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(.appVersionBuild(JIKABrand.version, JIKABrand.build))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .accessibilityIdentifier("mac.settings.appVersion")
            Button("about.licenses") { MacOpenSourceLicensesWindow.shared.show() }
                .buttonStyle(.plain)
                .foregroundStyle(JIKAStyle.accentText)
                .accessibilityIdentifier("mac.settings.licenses")
        }
        .font(.caption)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 8)
    }

    @ViewBuilder private var form: some View {
        switch section {
        case .mcp:
            settingsForm { MCPSettingsView() }
        case .debugLog:
            DebugLogView()
        case .terminal:
            settingsForm { MacTerminalSettings() }
        case .general:
            settingsForm {
                Section("appearance.app.title") {
                    JIKAAppearancePicker()
                    MacTabLayoutPicker()
                }
                Section("startup.title") { MacLoginItemSettings() }
                Section {
                    Toggle("screen.lock.prevent", isOn: Binding(
                        get: { displayAwakeEnabled },
                        set: { MacScreenSharingPreferences.setDisplayAwakeEnabled($0) }
                    ))
                    .toggleStyle(.switch)
                    .accessibilityIdentifier("mac.settings.screen.displayAwakeEnabled")
                    Picker("screen.lock.prevention.period", selection: Binding(
                        get: { displayAwakeMode },
                        set: { MacScreenSharingPreferences.saveDisplayAwakeMode($0) }
                    )) {
                        Text("screen.lock.while.running").tag(MacDisplayAwakeMode.whileRunning)
                        Text("screen.lock.while.sharing").tag(MacDisplayAwakeMode.whileSharing)
                    }
                    .pickerStyle(.menu)
                    .padding(.leading, 16)
                    .accessibilityIdentifier("mac.settings.screen.displayAwakeMode")
                    if displayAwakeEnabled && MacDisplayAwakeController.hasLid {
                        Toggle(isOn: Binding(
                            get: { keepAwakeWithLidClosed },
                            set: { MacScreenSharingPreferences.setKeepAwakeWithLidClosed($0) }
                        )) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("screen.lock.closed.lid")
                                Text("screen.lock.closed.lid.hint")
                                    .font(.caption).foregroundStyle(.secondary)
                                Text("screen.lock.closed.lid.caution")
                                    .font(.caption).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                if keepAwakeWithLidClosed && displayAwakeController.lidStatus == .requiresApproval {
                                    Text("screen.lock.closed.lid.approval")
                                        .font(.caption).foregroundStyle(.secondary)
                                } else if keepAwakeWithLidClosed && displayAwakeController.lidStatus == .failed {
                                    Text("screen.lock.closed.lid.failed")
                                        .font(.caption).foregroundStyle(.secondary)
                                } else if keepAwakeWithLidClosed && displayAwakeController.lidStatus == .pending {
                                    Text("screen.lock.closed.lid.checking")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                        .toggleStyle(.switch)
                        .padding(.leading, 16)
                        .accessibilityIdentifier("mac.settings.screen.keepAwakeWithLidClosed")
                        if keepAwakeWithLidClosed && [.requiresApproval, .failed].contains(displayAwakeController.lidStatus) {
                            HStack {
                                Button("settings.system.open") { SMAppService.openSystemSettingsLoginItems() }
                                if displayAwakeController.lidStatus == .failed {
                                    Button("action.try.again") { displayAwakeController.retryLidPower() }
                                }
                            }
                            .padding(.leading, 16)
                        }
                    }
                } header: {
                    Text("device.this.mac")
                } footer: {
                    if displayAwakeEnabled {
                        switch displayAwakeMode {
                        case .whileSharing: Text("screen.lock.while.sharing.hint")
                        case .whileRunning: Text("screen.lock.while.waiting.hint")
                        }
                    }
                }
            }
        case .screen:
            settingsForm {
                Section {
                    Toggle(isOn: $blockScreenControlOfJIKA) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("control.block.app")
                            Text("control.block.app.hint")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityIdentifier("mac.settings.screen.blockScreenControlOfJIKA")
                    .onChange(of: blockScreenControlOfJIKA) { _, blocked in
                        if blocked { GuestScreenInput.releaseHeldInput() }
                    }
                    MacScreenAudioPreferenceToggle()
                    MacScreenMicrophonePreferences()
                } header: { Text("device.this.mac") }
                Section("screen.keyboard.section") {
                    Toggle(isOn: $sendShortcuts) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("screen.capture.title")
                            Text("screen.capture.hint")
                                .font(.caption).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .accessibilityLabel(Text("screen.capture.title"))
                    .accessibilityHint(Text("screen.capture.hint"))
                    .accessibilityIdentifier("mac.settings.screen.sendShortcuts")
                }
                Section("screen.trackpad.swipes") {
                    MacScreenSwipeControls()
                }
                MacScreenShortcutSettings()
                ScreenQualitySettings()
            }
        case .connection:
            settingsForm {
                Section("device.this.mac") {
                    OwnFingerprintRow(model: model)
                }
                ConnectionRouteSettings(model: model)
                MacTURNSettings(store: MacTURNStore(defaults: model.cloudPreferences))
                CloudDeviceDirectorySettings(model: model)
                MacBrowserAuthoritySettings()
                PairingResetSection(connections: connections)
                if let error = model.error {
                    Text(error).font(.callout).foregroundStyle(JIKAStyle.danger).textSelection(.enabled)
                }
            }
        }
    }

    private func settingsForm<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        Form(content: content)
            .tint(JIKAStyle.accent)
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .background(JIKAStyle.canvas)
            .task(id: section == .connection && model.phase == .ended) {
                if section == .connection && model.phase == .ended { await model.reset() }
            }
    }
}

@MainActor
private struct MacLoginItemSettings: View {
    @State private var status = SMAppService.mainApp.status
    @State private var error: String?

    var body: some View {
        Toggle("startup.at.login", isOn: Binding(
            get: { status == .enabled || status == .requiresApproval },
            set: { setEnabled($0) }
        ))
        .onAppear { status = SMAppService.mainApp.status }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            status = SMAppService.mainApp.status
        }
        if status == .requiresApproval {
            Text("startup.at.login.approval").font(.caption).foregroundStyle(.secondary)
            Button("settings.system.open") { SMAppService.openSystemSettingsLoginItems() }
        }
        if let error { Text(verbatim: error).foregroundStyle(JIKAStyle.danger) }
    }

    private func setEnabled(_ enabled: Bool) {
        let service = SMAppService.mainApp
        do {
            if enabled { try service.register() }
            else { try service.unregister() }
            error = nil
        } catch { self.error = error.localizedDescription }
        status = service.status
    }
}

private struct MacTabLayoutPicker: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ViewThatFits(in: .horizontal) {
                HStack {
                    title
                    Spacer(minLength: 0)
                    choices.fixedSize()
                }
                VStack(alignment: .leading, spacing: 6) {
                    title
                    choices
                }
            }
            Text("workspace.tabs.hint")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var title: some View {
        HStack(spacing: 8) {
            Image(systemName: "sidebar.left").foregroundStyle(.tint).accessibilityHidden(true)
            Text("workspace.tabs.layout").fixedSize()
        }
    }

    private var choices: some View {
        MacTabLayoutSelector()
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityIdentifier("mac.settings.tabLayout")
    }
}

@MainActor
private struct MacTerminalSettings: View {
    @ObservedObject private var store = TerminalProfileStore.shared
    @AppStorage(MacLaunchPreferences.skipShellOnLaunchKey) private var skipShellOnLaunch = MacLaunchPreferences.skipShellOnLaunchByDefault
    @AppStorage(MacLaunchPreferences.addCommandToPathKey) private var addCommandToPath = MacLaunchPreferences.addCommandToPathByDefault

    var body: some View {
        Section("startup.title") {
            Toggle("startup.skip.shell", isOn: $skipShellOnLaunch)
                .accessibilityIdentifier("terminal.settings.skipShellOnLaunch")
            Text("startup.show.home.hint")
                .font(.caption).foregroundStyle(.secondary)
            Toggle("terminal.command.path", isOn: $addCommandToPath)
                .accessibilityIdentifier("terminal.settings.addCommandToPath")
        }
        Section {
            Toggle("terminal.inline.images", isOn: Binding(get: { store.inlineImagesEnabled },
                                                          set: { store.setInlineImagesEnabled($0) }))
                .accessibilityIdentifier("terminal.settings.inlineImages")
            Text("terminal.inline.images.mac.hint").font(.caption).foregroundStyle(.secondary)
        }
        Section("appearance.title") {
            Picker("terminal.theme", selection: Binding(get: { store.profile.theme }, set: { theme in
                var profile = store.profile
                profile.selectTheme(theme)
                store.save(profile)
            })) {
                ForEach(TerminalTheme.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .accessibilityIdentifier("terminal.settings.theme")
            ColorPicker("terminal.text.color", selection: color(\.foreground), supportsOpacity: false)
            ColorPicker("terminal.background.color", selection: color(\.background), supportsOpacity: false)
            LabeledContent("terminal.background.opacity") {
                HStack {
                    Slider(value: Binding(get: { Double(store.profile.backgroundOpacity) }, set: {
                        binding(\.backgroundOpacity).wrappedValue = Int($0.rounded())
                    }), in: Double(TerminalAppearance.opacityRange.lowerBound)...Double(TerminalAppearance.opacityRange.upperBound),
                           step: 1)
                        .frame(width: 120)
                        .accessibilityLabel("terminal.background.opacity")
                    Text(verbatim: "\(store.profile.backgroundOpacity)%")
                        .monospacedDigit().frame(width: 42, alignment: .trailing)
                }
            }
            Picker("terminal.font.title", selection: binding(\.fontFamily)) {
                ForEach(TerminalFontFamily.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            LabeledContent("terminal.font.size") {
                Stepper(value: binding(\.fontSize), in: TerminalAppearance.fontSizeRange) {
                    Text(verbatim: "\(store.profile.fontSize) pt").monospacedDigit()
                }
                .accessibilityLabel("terminal.font.size")
                .accessibilityIdentifier("terminal.settings.fontSize")
            }
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 6) {
                    Text(verbatim: "~").foregroundStyle(Color(terminalHex: store.profile.theme.ansi[4]))
                    Text(verbatim: "$").fontWeight(.semibold)
                    Text(verbatim: "echo JIKA")
                    Spacer()
                }
                HStack(spacing: 2) {
                    ForEach(Array(store.profile.theme.ansi.enumerated()), id: \.offset) { _, hex in
                        RoundedRectangle(cornerRadius: 2)
                            .fill(Color(terminalHex: hex))
                            .frame(maxWidth: .infinity)
                    }
                }
                .frame(height: 8)
                .accessibilityLabel("terminal.colors.swatches")
            }
            .font(.custom(store.profile.fontFamily.title, size: CGFloat(store.profile.fontSize)))
            .foregroundStyle(Color(terminalHex: store.profile.foreground))
            .padding(14)
            .background(Color(terminalHex: store.profile.background).opacity(Double(store.profile.backgroundOpacity) / 100),
                        in: RoundedRectangle(cornerRadius: JIKAStyle.buttonRadius))
            .accessibilityLabel("terminal.preview")
        }
        Section("terminal.cursor.keyboard.title") {
            Picker("terminal.cursor.shape", selection: binding(\.cursorStyle)) {
                ForEach(TerminalCursorStyle.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            Toggle("terminal.cursor.blink", isOn: binding(\.cursorBlink))
            Toggle("terminal.keyboard.option.meta", isOn: binding(\.optionAsMeta))
                .accessibilityIdentifier("terminal.settings.optionMeta")
            Toggle("terminal.bell.flash", isOn: binding(\.visualBell))
        }
        Section("terminal.scrollback.title") {
            LabeledContent("terminal.scrollback.limit") {
                HStack(spacing: 6) {
                    TextField("terminal.scrollback.lines.label", value: binding(\.scrollback), format: .number.grouping(.never))
                        .multilineTextAlignment(.trailing)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 76)
                        .accessibilityIdentifier("terminal.settings.scrollback")
                    Text("terminal.scrollback.lines.unit").foregroundStyle(.secondary)
                }
            }
            Text("terminal.scrollback.help")
                .font(.caption).foregroundStyle(.secondary)
        }
        Section {
            Button("terminal.settings.reset") {
                skipShellOnLaunch = MacLaunchPreferences.skipShellOnLaunchByDefault
                addCommandToPath = MacLaunchPreferences.addCommandToPathByDefault
                store.save(.standard)
            }
            .disabled(store.profile == .standard && skipShellOnLaunch == MacLaunchPreferences.skipShellOnLaunchByDefault
                      && addCommandToPath == MacLaunchPreferences.addCommandToPathByDefault)
        }
    }

    private func binding<Value>(_ key: WritableKeyPath<TerminalAppearance, Value>) -> Binding<Value> {
        Binding(get: { store.profile[keyPath: key] }, set: { value in
            var profile = store.profile
            profile[keyPath: key] = value
            store.save(profile)
        })
    }

    private func color(_ key: WritableKeyPath<TerminalAppearance, String>) -> Binding<Color> {
        Binding(get: { Color(terminalHex: store.profile[keyPath: key]) }, set: { value in
            guard let rgb = NSColor(value).usingColorSpace(.sRGB) else { return }
            let components = [rgb.redComponent, rgb.greenComponent, rgb.blueComponent].map {
                Int((min(1, max(0, $0)) * 255).rounded())
            }
            binding(key).wrappedValue = String(format: "#%02x%02x%02x", components[0], components[1], components[2])
        })
    }
}
