import AppKit
import SwiftUI

enum MacLaunchPreferences {
    static let skipShellOnLaunchKey = "mac.launch.skipShell"
}

enum MacDisplayAwakeMode: String, Codable, CaseIterable, Sendable {
    case whileRunning, whileSharing
}

enum MacScreenSharingPreferences {
    static let displayAwakeEnabledKey = "mac.screen.displayAwakeEnabled"
    static let displayAwakeModeKey = "mac.screen.displayAwakeMode"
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
}

enum MacPreferencesSection: String, CaseIterable {
    case terminal, screen, connection, appearance, debugLog

    var title: String {
        switch self {
        case .terminal: L("ターミナル")
        case .screen: L("画面共有")
        case .connection: L("接続設定")
        case .appearance: L("外観")
        case .debugLog: L("デバッグログ")
        }
    }

    var symbol: String {
        switch self {
        case .terminal: "terminal"
        case .screen: "display"
        case .connection: "network"
        case .appearance: "circle.lefthalf.filled"
        case .debugLog: "list.bullet.rectangle"
        }
    }
}

@MainActor
struct MacPreferencesView: View {
    @Binding var section: MacPreferencesSection
    @ObservedObject var connections: OutgoingConnections
    @AppStorage(MacScreenSharingPreferences.displayAwakeEnabledKey) private var displayAwakeEnabled = false
    @AppStorage(MacScreenSharingPreferences.displayAwakeModeKey) private var displayAwakeMode = MacDisplayAwakeMode.whileRunning
    @AppStorage(MacScreenSharingPreferences.blockScreenControlOfJIKAKey) private var blockScreenControlOfJIKA = false
    private var model: SessionModel { connections.setup }

    var body: some View {
        GeometryReader { area in
            if area.size.width >= 600 {
                HStack(spacing: 0) {
                    VStack(alignment: .leading, spacing: 0) {
                        Text("設定").font(.system(size: 11, weight: .semibold))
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
                            .background(item == section ? JIKAStyle.accentSoft : .clear, in: RoundedRectangle(cornerRadius: 7))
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
                        Picker("設定", selection: $section) {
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
        Text("バージョン \(JIKABrand.version)（ビルド \(JIKABrand.build)）")
            .font(.caption)
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 8)
            .accessibilityIdentifier("mac.settings.appVersion")
    }

    @ViewBuilder private var form: some View {
        switch section {
        case .debugLog:
            DebugLogView()
        case .appearance:
            settingsForm {
                Section("アプリの外観") { JIKAAppearancePicker() }
            }
        case .terminal:
            settingsForm { MacTerminalSettings() }
        case .screen:
            settingsForm {
                Section {
                    Toggle(isOn: $blockScreenControlOfJIKA) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("画面共有からJIKAの操作を禁止")
                            Text("オンの間、共有画面上の JIKA は閲覧専用になります。他のアプリは操作できます。")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityIdentifier("mac.settings.screen.blockScreenControlOfJIKA")
                    .onChange(of: blockScreenControlOfJIKA) { _, blocked in
                        if blocked { GuestScreenInput.releaseHeldInput() }
                    }
                    Toggle("画面ロックを防止する", isOn: Binding(
                        get: { displayAwakeEnabled },
                        set: { MacScreenSharingPreferences.setDisplayAwakeEnabled($0) }
                    ))
                    .toggleStyle(.switch)
                    .accessibilityIdentifier("mac.settings.screen.displayAwakeEnabled")
                    Picker("防止するタイミング", selection: Binding(
                        get: { displayAwakeMode },
                        set: { MacScreenSharingPreferences.saveDisplayAwakeMode($0) }
                    )) {
                        Text("JIKA起動中は防止").tag(MacDisplayAwakeMode.whileRunning)
                        Text("画面共有中は防止").tag(MacDisplayAwakeMode.whileSharing)
                    }
                    .pickerStyle(.menu)
                    .padding(.leading, 16)
                    .accessibilityIdentifier("mac.settings.screen.displayAwakeMode")
                } header: {
                    Text("この Mac")
                } footer: {
                    if displayAwakeEnabled {
                        switch displayAwakeMode {
                        case .whileSharing: Text("この Mac の画面を共有している間だけ有効です。画面は手動でロックできます。")
                        case .whileRunning: Text("接続を待っている間も点灯を保ちます。画面は手動でロックできます。")
                        }
                    }
                }
                ScreenQualitySettings()
            }
        case .connection:
            settingsForm {
                RegisteredConnectionSettings(model: model)
                CloudSharingSection(model: model)
                    .disabled(model.phase != .idle || model.cloudBusy || model.personalPairing != nil || model.personalDiscoveryBusy)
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
private struct MacTerminalSettings: View {
    @ObservedObject private var store = TerminalProfileStore.shared
    @AppStorage(MacLaunchPreferences.skipShellOnLaunchKey) private var skipShellOnLaunch = false

    var body: some View {
        Section("起動") {
            Toggle("起動時にシェルを開かない", isOn: $skipShellOnLaunch)
                .accessibilityIdentifier("terminal.settings.skipShellOnLaunch")
            Text("オンにすると、次回の起動時はホームを表示します。")
                .font(.caption).foregroundStyle(.secondary)
        }
        Section("外観") {
            Picker("テーマ", selection: Binding(get: { store.profile.theme }, set: { theme in
                var profile = store.profile
                profile.selectTheme(theme)
                store.save(profile)
            })) {
                ForEach(TerminalTheme.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .accessibilityIdentifier("terminal.settings.theme")
            ColorPicker("文字色", selection: color(\.foreground), supportsOpacity: false)
            ColorPicker("背景色", selection: color(\.background), supportsOpacity: false)
            LabeledContent("背景の不透明度") {
                HStack {
                    Slider(value: Binding(get: { Double(store.profile.backgroundOpacity) }, set: {
                        binding(\.backgroundOpacity).wrappedValue = Int($0.rounded())
                    }), in: Double(TerminalAppearance.opacityRange.lowerBound)...Double(TerminalAppearance.opacityRange.upperBound),
                           step: 1)
                        .frame(width: 120)
                        .accessibilityLabel("背景の不透明度")
                    Text(verbatim: "\(store.profile.backgroundOpacity)%")
                        .monospacedDigit().frame(width: 42, alignment: .trailing)
                }
            }
            Picker("フォント", selection: binding(\.fontFamily)) {
                ForEach(TerminalFontFamily.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            LabeledContent("フォントサイズ") {
                Stepper(value: binding(\.fontSize), in: TerminalAppearance.fontSizeRange) {
                    Text(verbatim: "\(store.profile.fontSize) pt").monospacedDigit()
                }
                .accessibilityLabel("フォントサイズ")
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
                .accessibilityLabel("ANSIカラー16色の見本")
            }
            .font(.custom(store.profile.fontFamily.title, size: CGFloat(store.profile.fontSize)))
            .foregroundStyle(Color(terminalHex: store.profile.foreground))
            .padding(14)
            .background(Color(terminalHex: store.profile.background).opacity(Double(store.profile.backgroundOpacity) / 100),
                        in: RoundedRectangle(cornerRadius: 8))
            .accessibilityLabel("ターミナルのプレビュー")
        }
        Section("カーソルとキーボード") {
            Picker("カーソルの形", selection: binding(\.cursorStyle)) {
                ForEach(TerminalCursorStyle.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            Toggle("カーソルを点滅させる", isOn: binding(\.cursorBlink))
            Toggle("OptionキーをMetaキーとして使用", isOn: binding(\.optionAsMeta))
                .accessibilityIdentifier("terminal.settings.optionMeta")
            Toggle("ベルで画面をフラッシュ", isOn: binding(\.visualBell))
        }
        Section("スクロールバック") {
            LabeledContent("保持する行数") {
                HStack(spacing: 6) {
                    TextField("行数", value: binding(\.scrollback), format: .number.grouping(.never))
                        .multilineTextAlignment(.trailing)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 76)
                        .accessibilityIdentifier("terminal.settings.scrollback")
                    Text("行").foregroundStyle(.secondary)
                }
            }
            Text("0行にするとスクロールバックを無効にします。最大100,000行まで保持できます。")
                .font(.caption).foregroundStyle(.secondary)
        }
        Section {
            Button("ターミナル設定を初期値に戻す") {
                skipShellOnLaunch = false
                store.save(.standard)
            }
            .disabled(store.profile == .standard && !skipShellOnLaunch)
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
