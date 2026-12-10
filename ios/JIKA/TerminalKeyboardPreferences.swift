import SwiftUI

enum TerminalKeyboardPreferences {
    enum Scope: String {
        case terminal, screen

        var repeatDelayTenthsKey: String { "\(rawValue).keyboard.repeatDelayTenths" }
    }

    static let portraitFullKey = "terminal.keyboard.portraitFull"
    static let landscapeFullKey = "terminal.keyboard.landscapeFull"
    static let defaultRepeatDelayTenths = 10
    static let repeatDelayTenthsRange = 1...20

    static var portraitFull: Bool {
        UserDefaults.standard.bool(forKey: portraitFullKey)
    }

    static var landscapeFull: Bool {
        UserDefaults.standard.bool(forKey: landscapeFullKey)
    }

    static func repeatDelayMilliseconds(for scope: Scope, in defaults: UserDefaults = .standard) -> Int {
        let tenths = defaults.object(forKey: scope.repeatDelayTenthsKey) as? Int ?? defaultRepeatDelayTenths
        return repeatDelayMilliseconds(forTenths: tenths)
    }

    static func repeatDelayMilliseconds(forTenths tenths: Int) -> Int {
        boundedTenths(tenths) * 100
    }

    fileprivate static func boundedTenths(_ value: Int) -> Int {
        min(max(value, repeatDelayTenthsRange.lowerBound), repeatDelayTenthsRange.upperBound)
    }
}

struct CustomKeyboardSettings: View {
    let scope: TerminalKeyboardPreferences.Scope
    var session: KeyboardLayoutSession?
    @State private var showsLayoutDefaults = false
    @AppStorage(TerminalKeyboardPreferences.portraitFullKey) private var portraitFull = false
    @AppStorage(TerminalKeyboardPreferences.landscapeFullKey) private var landscapeFull = false
    @AppStorage private var storedTenths: Int

    init(scope: TerminalKeyboardPreferences.Scope, session: KeyboardLayoutSession? = nil) {
        self.scope = scope
        self.session = session
        _storedTenths = AppStorage(wrappedValue: TerminalKeyboardPreferences.defaultRepeatDelayTenths,
                                   scope.repeatDelayTenthsKey)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("keyboard.custom.title").font(.headline).accessibilityAddTraits(.isHeader)
            if let session {
                SessionKeyboardLayoutSettings(session: session, defaultsID: defaultsID,
                                              editDefaults: { showsLayoutDefaults = true }) { isBuiltIn in
                    modeControls(isBuiltIn: isBuiltIn)
                }
            } else {
                defaultsButton
                modeControls(isBuiltIn: true)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .sheet(isPresented: $showsLayoutDefaults) {
            NavigationStack {
                KeyboardLayoutLibraryView()
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("action.close") { showsLayoutDefaults = false }
                        }
                    }
            }
        }
    }

    private var defaultsID: String { "\(scope.rawValue).settings.keyboard.defaults" }

    private var defaultsButton: some View {
        Button {
            showsLayoutDefaults = true
        } label: {
            Label("keyboard.session.edit.defaults", systemImage: "gearshape")
                .font(.subheadline)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(defaultsID)
    }

    @ViewBuilder private func modeControls(isBuiltIn: Bool) -> some View {
        modePicker("orientation.portrait", selection: $portraitFull, id: "\(scope.rawValue).settings.keyboard.portrait")
        modePicker("orientation.landscape", selection: $landscapeFull, id: "\(scope.rawValue).settings.keyboard.landscape")
        if isBuiltIn {
            Text("keyboard.layout.number.row.hint")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        repeatDelayStepper
    }

    private var repeatDelayStepper: some View {
        let tenths = Binding(
            get: { TerminalKeyboardPreferences.boundedTenths(storedTenths) },
            set: { storedTenths = $0 }
        )
        let seconds = (Double(tenths.wrappedValue) / 10).formatted(.number.precision(.fractionLength(1)))
        let value = Text(.durationSecondsDecimal(seconds))
        return Stepper(value: tenths, in: TerminalKeyboardPreferences.repeatDelayTenthsRange) {
            VStack(alignment: .leading, spacing: 2) {
                Text("keyboard.repeat.delay")
                value.font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
            }
        }
        .frame(minHeight: 44)
        .accessibilityLabel("keyboard.repeat.delay")
        .accessibilityValue(value)
        .accessibilityIdentifier("\(scope.rawValue).settings.keyboard.repeat-delay")
    }

    private func modePicker(_ title: LocalizedStringKey, selection: Binding<Bool>, id: String) -> some View {
        LabeledContent(title) {
            Picker(title, selection: selection) {
                Text("keyboard.layout.full").tag(true)
                Text("keyboard.layout.compact").tag(false)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .frame(maxWidth: 200)
            .accessibilityIdentifier(id)
        }
    }
}
