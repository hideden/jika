import Combine
import SwiftUI

struct ScreenQualitySettings: View {
    var body: some View {
        Section {
            ScreenQualityPicker(direction: .receive)
            #if os(macOS)
            ScreenQualityPicker(direction: .send)
            #elseif os(iOS)
            ScreenCursorPicker()
            #endif
        } header: {
            Text("画面共有")
        } footer: {
            Text("回線が混み合うと、最低フレームレートまでコマ数を下げてから解像度を下げます。低くすると文字の読みやすさを、高くすると動きの滑らかさを優先します。")
        }
    }
}

#if os(iOS)
struct ScreenCursorPicker: View {
    @AppStorage(ScreenCursorPreferences.key) private var mode: GuestCursorMode = .embedded

    var body: some View {
        Picker("カーソル表示", selection: Binding(get: { mode }, set: { ScreenCursorPreferences.save($0) })) {
            Text("Macのカーソルをそのまま表示").tag(GuestCursorMode.embedded)
            Text("iOSで描画").tag(GuestCursorMode.local)
        }
        .pickerStyle(.menu)
        .accessibilityIdentifier("screen.cursor.mode")
    }
}
#endif

struct ScreenQualityPicker: View {
    private let direction: ScreenQualityPreferences.Direction
    private let compact: Bool
    private let screen: GuestConnectionModel?
    @AppStorage private var quality: GuestVideoQuality
    @State private var receivedSize: CGSize?
    @State private var showsQualitySettings = false

    init(direction: ScreenQualityPreferences.Direction = .receive, compact: Bool = false,
         screen: GuestConnectionModel? = nil) {
        self.direction = direction
        self.compact = compact
        self.screen = screen
        _quality = AppStorage(wrappedValue: .high, direction.key)
    }

    var body: some View {
        if compact {
            if let screen {
                menu.onReceive(screen.$receivedImage.map { image in
                    image.map { CGSize(width: $0.width, height: $0.height) }
                }.removeDuplicates()) { receivedSize = $0 }
            } else {
                menu
            }
        } else {
            VStack(alignment: .leading, spacing: 5) {
                picker.pickerStyle(.menu)
                Text(verbatim: L("最大 \(quality.maximumSize.long) × \(quality.maximumSize.short) px · 最大 \(Int(quality.framesPerSecond)) fps"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if direction == .receive { ScreenMinimumFrameRatePicker() }
        }
    }

    private var menu: some View {
        Button {
            showsQualitySettings.toggle()
        } label: {
            Label("画質", systemImage: "slider.horizontal.3")
        }
        .accessibilityLabel("受信画質")
        .accessibilityValue(quality.title)
        .accessibilityIdentifier("screen.quality.menu")
        .popover(isPresented: $showsQualitySettings) {
            VStack(alignment: .leading, spacing: 12) {
                picker.pickerStyle(.menu)
                ScreenMinimumFrameRatePicker()
                if let receivedSize {
                    Divider()
                    Text(verbatim: L("受信中 \(Int(receivedSize.width)) × \(Int(receivedSize.height)) px"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding()
            .frame(width: 280)
        }
    }

    private var picker: some View {
        Picker(direction == .receive ? L("受信画質") : L("送信画質の上限"),
               selection: Binding(get: { quality }, set: { ScreenQualityPreferences.save($0, for: direction) })) {
            ForEach(GuestVideoQuality.allCases, id: \.self) { option in
                let megabits = Double(option.maximumBitRate) / 1_000_000
                Text("\(option.title)（\(megabits.formatted(.number.precision(.fractionLength(0...2)))) Mbps）")
                    .tag(option)
            }
        }
        .accessibilityIdentifier(direction == .receive ? "screen.quality.receive" : "screen.quality.send")
    }
}

private struct ScreenMinimumFrameRatePicker: View {
    @AppStorage(ScreenQualityPreferences.minimumFPSKey)
    private var savedFPS = ScreenQualityPreferences.defaultMinimumFPS
    @State private var draftFPS: Double?

    private var displayedFPS: Double {
        draftFPS ?? ScreenQualityPreferences.normalizedMinimumFPS(savedFPS)
    }

    var body: some View {
        let value = "\(displayedFPS.formatted(.number.precision(.fractionLength(0...1)))) fps"
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("最低フレームレート")
                Spacer()
                Text(verbatim: value).monospacedDigit()
            }
            .accessibilityHidden(true)
            Slider(value: Binding(get: { displayedFPS }, set: { fps in
                if draftFPS != nil { draftFPS = fps }
                else { ScreenQualityPreferences.saveMinimumFPS(fps) }
            }), in: ScreenQualityPreferences.minimumFPSRange, step: ScreenQualityPreferences.minimumFPSStep) {
                Text("最低フレームレート")
            } onEditingChanged: { editing in
                if editing { draftFPS = displayedFPS }
                else if let draftFPS {
                    ScreenQualityPreferences.saveMinimumFPS(draftFPS)
                    self.draftFPS = nil
                }
            }
            .labelsHidden()
            .accessibilityValue(Text(verbatim: value))
            .accessibilityIdentifier("screen.quality.minimumFPS")
        }
    }
}

private extension GuestVideoQuality {
    var title: String {
        switch self {
        case .high: L("高画質")
        case .medium: L("標準")
        case .low: L("通信量を節約")
        }
    }
}
