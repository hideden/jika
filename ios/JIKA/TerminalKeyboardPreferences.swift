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
    @AppStorage(TerminalKeyboardPreferences.portraitFullKey) private var portraitFull = false
    @AppStorage(TerminalKeyboardPreferences.landscapeFullKey) private var landscapeFull = false
    @AppStorage private var storedTenths: Int

    init(scope: TerminalKeyboardPreferences.Scope) {
        self.scope = scope
        _storedTenths = AppStorage(wrappedValue: TerminalKeyboardPreferences.defaultRepeatDelayTenths,
                                   scope.repeatDelayTenthsKey)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("独自キーボード").font(.headline).accessibilityAddTraits(.isHeader)
            modePicker("縦向き", selection: $portraitFull, id: "\(scope.rawValue).settings.keyboard.portrait")
            modePicker("横向き", selection: $landscapeFull, id: "\(scope.rawValue).settings.keyboard.landscape")
            Text("フルでは数字の段を表示します。コンパクトでは英字キーをフリックして数字を入力できます。")
                .font(.footnote)
                .foregroundStyle(.secondary)
            repeatDelayStepper
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var repeatDelayStepper: some View {
        let tenths = Binding(
            get: { TerminalKeyboardPreferences.boundedTenths(storedTenths) },
            set: { storedTenths = $0 }
        )
        let seconds = (Double(tenths.wrappedValue) / 10).formatted(.number.precision(.fractionLength(1)))
        let value = Text("\(seconds) 秒")
        return Stepper(value: tenths, in: TerminalKeyboardPreferences.repeatDelayTenthsRange) {
            VStack(alignment: .leading, spacing: 2) {
                Text("キーリピート開始まで")
                value.font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
            }
        }
        .frame(minHeight: 44)
        .accessibilityLabel("キーリピート開始まで")
        .accessibilityValue(value)
        .accessibilityIdentifier("\(scope.rawValue).settings.keyboard.repeat-delay")
    }

    private func modePicker(_ title: LocalizedStringKey, selection: Binding<Bool>, id: String) -> some View {
        LabeledContent(title) {
            Picker(title, selection: selection) {
                Text("フル").tag(true)
                Text("コンパクト").tag(false)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .frame(maxWidth: 200)
            .accessibilityIdentifier(id)
        }
    }
}
