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
            ScreenSwipeModePicker()
            #endif
        } header: {
            Text("screen.sharing.title")
        } footer: {
            Text("screen.quality.minimum.frame.rate.hint")
        }
    }
}

#if os(iOS)
struct ScreenCursorPicker: View {
    @AppStorage(ScreenCursorPreferences.key) private var mode: GuestCursorMode = .embedded

    var body: some View {
        Picker("terminal.cursor.title", selection: Binding(get: { mode }, set: { ScreenCursorPreferences.save($0) })) {
            Text("screen.cursor.use.mac").tag(GuestCursorMode.embedded)
            Text("screen.cursor.draw.on.ios").tag(GuestCursorMode.local)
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
                Text(verbatim: L(.screenQualityLimitFormat(quality.maximumSize.long, quality.maximumSize.short, Int(quality.framesPerSecond))))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if direction == .receive { ScreenMinimumFrameRatePicker() }
        }
    }

    private var menu: some View {
        Button {
            showsQualitySettings.toggle()
        } label: {
            Label("screen.quality.title", systemImage: "slider.horizontal.3")
        }
        .accessibilityLabel("screen.quality.receive")
        .accessibilityValue(quality.title)
        .accessibilityIdentifier("screen.quality.menu")
        .popover(isPresented: $showsQualitySettings) {
            VStack(alignment: .leading, spacing: 12) {
                picker.pickerStyle(.menu)
                ScreenMinimumFrameRatePicker()
                if let receivedSize {
                    Divider()
                    Text(verbatim: L(.screenVideoReceivedSize(Int(receivedSize.width), Int(receivedSize.height))))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding()
            .frame(width: 280)
        }
    }

    private var picker: some View {
        Picker(direction == .receive ? L("screen.quality.receive") : L("screen.quality.send.limit"),
               selection: Binding(get: { quality }, set: { ScreenQualityPreferences.save($0, for: direction) })) {
            ForEach(GuestVideoQuality.allCases, id: \.self) { option in
                let megabits = Double(option.maximumBitRate) / 1_000_000
                Text(.screenQualityBitrate(option.title, megabits.formatted(.number.precision(.fractionLength(0...2)))))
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
                Text("screen.quality.minimum.frame.rate")
                Spacer()
                Text(verbatim: value).monospacedDigit()
            }
            .accessibilityHidden(true)
            Slider(value: Binding(get: { displayedFPS }, set: { fps in
                if draftFPS != nil { draftFPS = fps }
                else { ScreenQualityPreferences.saveMinimumFPS(fps) }
            }), in: ScreenQualityPreferences.minimumFPSRange, step: ScreenQualityPreferences.minimumFPSStep) {
                Text("screen.quality.minimum.frame.rate")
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
        case .high: L("screen.quality.high")
        case .medium: L("screen.quality.standard")
        case .low: L("screen.quality.data.saver")
        }
    }
}
