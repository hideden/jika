import Combine
import SwiftUI

struct ScreenQualitySettings: View {
    #if os(iOS)
    @AppStorage(ThreeFingerSwipePreferences.enabledKey) private var threeFingerSwipes = false
    #endif

    var body: some View {
        #if os(macOS)
        Section {
            ScreenQualityPicker(direction: .receive)
            ScreenQualityPicker(direction: .send)
        } header: {
            Text("screen.sharing.title")
        } footer: {
            Text("screen.quality.minimum.frame.rate.hint")
        }
        #elseif os(iOS)
        // The page title already says Screen Sharing. The minimum frame rate is the last row
        // of its section, so the footer sits right under the slider it explains.
        Section {
            ScreenQualityPicker(direction: .receive)
        } header: {
            Text("screen.quality.title")
        } footer: {
            Text("screen.quality.minimum.frame.rate.floor.hint")
        }
        Section {
            ScreenCursorPicker()
            ScreenSwipeModePicker()
        } header: {
            Text("screen.control.section")
        } footer: {
            // Once the switch is on, the send method below it carries its own explanation.
            if !threeFingerSwipes { Text("screen.trackpad.three.finger.swipes.hint") }
        }
        #endif
    }
}

#if os(iOS)
struct ScreenCursorPicker: View {
    @AppStorage(ScreenCursorPreferences.key) private var mode: GuestCursorMode = .embedded

    var body: some View {
        let drawnLocally: LocalizedStringKey = UIDevice.current.userInterfaceIdiom == .pad
            ? "screen.cursor.draw.on.ipad" : "screen.cursor.draw.on.iphone"
        // Outside a Form, a menu picker shows only its selection. The viewer's settings menu is not a Form.
        LabeledContent("terminal.cursor.title") {
            Picker("terminal.cursor.title", selection: Binding(get: { mode }, set: { ScreenCursorPreferences.save($0) })) {
                Text("screen.cursor.use.mac").tag(GuestCursorMode.embedded)
                Text(drawnLocally).tag(GuestCursorMode.local)
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .accessibilityIdentifier("screen.cursor.mode")
        }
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
                #if os(iOS)
                // Outside a Form, a menu picker shows only its selection. The viewer's settings menu is not a Form.
                LabeledContent {
                    picker.labelsHidden().pickerStyle(.menu)
                } label: {
                    Text(verbatim: pickerTitle)
                }
                #else
                picker.pickerStyle(.menu)
                #endif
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

    private var pickerTitle: String {
        direction == .receive ? L("screen.quality.receive") : L("screen.quality.send.limit")
    }

    private var picker: some View {
        Picker(pickerTitle,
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
            slider
                .labelsHidden()
                .accessibilityValue(Text(verbatim: value))
                .accessibilityHint(Text("screen.quality.minimum.frame.rate.hint"))
                #if os(iOS)
                .accessibilityAdjustableAction { direction in
                    let step = ScreenQualityPreferences.minimumFPSStep
                    switch direction {
                    case .increment: ScreenQualityPreferences.saveMinimumFPS(displayedFPS + step)
                    case .decrement: ScreenQualityPreferences.saveMinimumFPS(displayedFPS - step)
                    @unknown default: break
                    }
                }
                #endif
                .accessibilityIdentifier("screen.quality.minimumFPS")
            HStack {
                Text("screen.quality.minimum.frame.rate.sharp")
                Spacer(minLength: 8)
                Text("screen.quality.minimum.frame.rate.smooth")
            }
            .font(.caption).foregroundStyle(.secondary)
            .accessibilityHidden(true)
        }
    }

    private var slider: some View {
        let selection = Binding(get: { displayedFPS }, set: { value in
            // The iOS slider has no step of its own, so every value is snapped here.
            let fps = ScreenQualityPreferences.normalizedMinimumFPS(value)
            if draftFPS != nil { draftFPS = fps }
            else { ScreenQualityPreferences.saveMinimumFPS(fps) }
        })
        let editingChanged: (Bool) -> Void = { editing in
            if editing { draftFPS = displayedFPS }
            else if let draftFPS {
                ScreenQualityPreferences.saveMinimumFPS(draftFPS)
                self.draftFPS = nil
            }
        }
        #if os(iOS)
        // A stepped slider draws a dot for each of its 60 steps on iOS.
        return Slider(value: selection, in: ScreenQualityPreferences.minimumFPSRange,
                      label: { Text("screen.quality.minimum.frame.rate") }, onEditingChanged: editingChanged)
        #else
        return Slider(value: selection, in: ScreenQualityPreferences.minimumFPSRange, step: ScreenQualityPreferences.minimumFPSStep,
                      label: { Text("screen.quality.minimum.frame.rate") }, onEditingChanged: editingChanged)
        #endif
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
