import AppKit
import SwiftUI

enum MacServiceLevel: Int {
    case off, view, interact

    init(enabled: Bool, input: Bool) {
        self = !enabled ? .off : input ? .interact : .view
    }
}

private extension MacServiceLevel {
    /// A guest gets a tab of its own; a registered device sees the tabs already open on this Mac.
    func terminalNote(guest: Bool = false) -> LocalizedStringKey {
        switch self {
        case .off: "terminal.level.off.hint"
        case .view: guest ? "terminal.level.view.guest.hint" : "terminal.level.view.hint"
        case .interact: "terminal.level.input.hint"
        }
    }

    var screenNote: LocalizedStringKey {
        switch self {
        case .off: "screen.level.off.hint"
        case .view: "screen.level.view.hint"
        case .interact: "screen.level.control.hint"
        }
    }
}

/// The line under a permission picker that says what the selected level lets the other device do.
struct MacPermissionNote: View {
    let text: LocalizedStringKey
    // Levels that let the other device type, control this Mac or write files stand out.
    let strong: Bool

    init(_ text: LocalizedStringKey, strong: Bool = false) {
        self.text = text
        self.strong = strong
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            if strong { Image(systemName: "exclamationmark.triangle.fill").accessibilityHidden(true) }
            Text(text)
        }
        .font(.caption)
        .foregroundStyle(strong ? JIKAStyle.warning : JIKAStyle.muted)
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: MacServicePicker.width, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

struct MacServicePicker: View {
    nonisolated static let width: CGFloat = 146
    let title: String
    let interaction: String
    @Binding var level: MacServiceLevel
    var body: some View {
        MacPermissionPicker(title: title, options: [(.off, L("setting.off")), (.view, L("control.view")), (.interact, interaction)],
                            selection: $level)
    }
}

extension EnvironmentValues {
    @Entry var isPermissionCard = false
}

/// The SwiftUI segmented picker hugs its labels even inside a wider frame. Size the native
/// control itself to the card so its hit targets and keyboard focus match the visible segments.
private struct CardSegments: NSViewRepresentable {
    let labels: [String]
    let selected: Int
    let select: (Int) -> Void

    final class Coordinator: NSObject {
        var selected = -1
        var select: ((Int) -> Void)?

        @objc func changed(_ sender: NSSegmentedControl) {
            // A folder chooser or system permission prompt can reject the request.
            let requested = sender.selectedSegment
            sender.selectedSegment = selected
            select?(requested)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSSegmentedControl {
        let segments = NSSegmentedControl(labels: labels, trackingMode: .selectOne,
                                          target: context.coordinator, action: #selector(Coordinator.changed))
        segments.segmentDistribution = .fillEqually
        return segments
    }

    func updateNSView(_ segments: NSSegmentedControl, context: Context) {
        context.coordinator.selected = selected
        context.coordinator.select = select
        segments.isEnabled = context.environment.isEnabled
        segments.selectedSegment = selected
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSSegmentedControl, context: Context) -> CGSize? {
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? MacServicePicker.width
        return CGSize(width: width, height: nsView.intrinsicContentSize.height)
    }
}

struct MacPermissionPicker<Option: Hashable>: View {
    let title: String
    // The first segment turns the service off.
    let options: [(value: Option, title: String)]
    @Binding var selection: Option
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isPermissionCard) private var inCard

    var body: some View {
        // AppKit delivers segment actions inside SwiftUI's update transaction.
        let choice = Binding(get: { selection }, set: { newValue in
            Task { @MainActor in selection = newValue }
        })
        Group {
            if inCard {
                CardSegments(labels: options.map(\.title), selected: options.firstIndex { $0.value == selection } ?? -1) { index in
                    if options.indices.contains(index) { choice.wrappedValue = options[index].value }
                }
            } else {
                Picker(title, selection: choice) {
                    ForEach(options, id: \.value) { option in Text(verbatim: option.title).tag(option.value) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: MacServicePicker.width)
            }
        }
        .accessibilityLabel(title)
        // Keep AppKit's selected bezel inside the opaque part of the rounded track.
        // The full segment hit targets and keyboard focus ring remain native.
        .clipShape(Rectangle().inset(by: 4))
        .overlay {
            HStack(spacing: 0) {
                ForEach(options, id: \.value) { option in
                    let selected = option.value == selection
                    let grantsService = selected && option.value != options.first?.value
                    // The last of three levels lets the peer type, control or upload.
                    let grantsControl = grantsService && options.count > 2 && option.value == options.last?.value
                    let ink = grantsControl ? JIKAStyle.controlGrantInk : grantsService ? JIKAStyle.accentText :
                        selected ? JIKAStyle.ink : JIKAStyle.muted
                    let fill = grantsControl ? JIKAStyle.controlGrantFill : grantsService ? JIKAStyle.accentSoft :
                        selected ? JIKAStyle.surface : Color.clear
                    let line = grantsControl ? Color.clear : grantsService ? JIKAStyle.accentLine : JIKAStyle.separator
                    Text(verbatim: option.title)
                        .font(.system(size: inCard ? 12 : 11, weight: .semibold))
                        // The compact device list has less room for labels such as 読み取り.
                        .lineLimit(1).minimumScaleFactor(0.8)
                        .foregroundStyle(ink)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(fill, in: RoundedRectangle(cornerRadius: JIKAStyle.insetRadius))
                        .overlay {
                            if selected {
                                RoundedRectangle(cornerRadius: JIKAStyle.insetRadius).strokeBorder(line)
                            }
                        }
                }
            }
            .padding(2)
            .background(JIKAStyle.raised, in: RoundedRectangle(cornerRadius: JIKAStyle.buttonRadius))
            .overlay { RoundedRectangle(cornerRadius: JIKAStyle.buttonRadius).strokeBorder(JIKAStyle.separator) }
            .overlay {
                if !isEnabled { RoundedRectangle(cornerRadius: JIKAStyle.buttonRadius).fill(JIKAStyle.raised.opacity(0.45)) }
            }
            .accessibilityHidden(true)
            .allowsHitTesting(false)
        }
    }
}

struct MacPermissionCardTitle: View {
    let title: LocalizedStringKey
    let icon: String

    var body: some View {
        Label(title, systemImage: icon)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(JIKAStyle.ink)
            .frame(minHeight: 18)
            .accessibilityAddTraits(.isHeader)
    }
}

/// Keep each pair as tall as its larger card, including any live display or permission messages.
/// Use the same controls when resizing to a single column so open menus keep their state.
private struct PermissionCardGrid: Layout {
    private let spacing: CGFloat = 12
    private let minimumWidth: CGFloat = 220

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? minimumWidth
        return CGSize(width: width, height: frames(width: width, subviews: subviews).last?.maxY ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (card, frame) in zip(subviews, frames(width: bounds.width, subviews: subviews)) {
            card.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                       anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
    }

    private func frames(width: CGFloat, subviews: Subviews) -> [CGRect] {
        let columns = width >= 2 * minimumWidth + spacing ? 2 : 1
        let cardWidth = columns == 2 ? (width - spacing) / 2 : width
        let proposal = ProposedViewSize(width: cardWidth, height: nil)
        var frames: [CGRect] = []
        var y: CGFloat = 0
        for start in stride(from: 0, to: subviews.count, by: columns) {
            let row = subviews[start..<min(start + columns, subviews.count)]
            let height = row.map { $0.sizeThatFits(proposal).height }.max() ?? 0
            for column in 0..<row.count {
                frames.append(CGRect(x: CGFloat(column) * (cardWidth + spacing), y: y, width: cardWidth, height: height))
            }
            y += height + spacing
        }
        return frames
    }
}

@MainActor
struct MacReceiverServices: View {
    enum Layout {
        case columns, popover, detail
    }

    @ObservedObject var model: SessionModel
    let fingerprint: String
    var columnWidth: CGFloat = MacServicePicker.width
    var columnCount = 4
    var showsColumnLabels = false
    var showsDisplayPicker = true
    var layout: Layout = .columns

    var body: some View {
        let services = model.receiverServices(for: fingerprint)
        // These are the owner's own devices, so what each level allows is a tooltip rather than a line under every picker.
        let terminalLevel = MacServiceLevel(enabled: services.terminalEnabled, input: services.terminalInputAllowed)
        let terminal = VStack(alignment: .leading, spacing: layout == .detail ? 10 : 5) {
            MacServicePicker(title: L("terminal.title"), interaction: L("terminal.input.title"), level: Binding(get: {
                MacServiceLevel(enabled: services.terminalEnabled, input: services.terminalInputAllowed)
            }, set: { level in
                model.setReceiverTerminalPermissions(enabled: level != .off, allowsInput: level == .interact, for: fingerprint)
            }))
            .help(terminalLevel.terminalNote())
            .accessibilityHint(Text(terminalLevel.terminalNote()))
            .accessibilityIdentifier("receive.terminal")

            Toggle(isOn: Binding(
                get: { services.terminalImagePasteAllowed },
                set: { model.setReceiverTerminalImagePasteAllowed($0, for: fingerprint) }
            )) {
                Text("terminal.image.paste.allow")
                    .frame(maxWidth: layout == .detail ? .infinity : nil, alignment: .leading)
            }
            .toggleStyle(.switch)
            .controlSize(.mini)
            .disabled(!services.terminalEnabled || !services.terminalInputAllowed)
            .help("terminal.image.paste.allow.hint")
            .accessibilityHint("terminal.image.paste.allow.hint")
            .accessibilityIdentifier("receive.terminal.imagePaste")
        }
        let hosting = model.incomingRegisteredSession(for: fingerprint) ?? (model.registeredScreenPeer == fingerprint ? model : nil)
        let screen = ReceiverScreenControls(enabled: services.screenEnabled, displayID: services.screenDisplayID,
                                            allowsControl: services.screenControlAllowed, showsDisplayPicker: showsDisplayPicker,
                                            hostedScreen: hosting?.registeredScreen,
                                            setDisplay: { model.setReceiverScreenDisplay($0, for: fingerprint) },
                                            setControl: { model.setReceiverScreenControlAllowed($0, for: fingerprint) })
        let files = MacSharedFolderControls(model: model, peer: fingerprint)
        let browser = MacBrowserPermissionControl(model: model, peer: fingerprint)
        switch layout {
        case .popover:
            VStack(spacing: 8) {
                MacTerminalDeviceToggle(model: model, session: hosting ?? model, peer: fingerprint)
                Divider()
                LabeledContent("terminal.title") { terminal }
                Divider()
                LabeledContent("screen.sharing.title") { screen }
                Divider()
                LabeledContent("files.sharing.title") { files }
                Divider()
                LabeledContent("browser.title") { browser }
            }
        case .detail:
            PermissionCardGrid {
                permissionCard {
                    MacPermissionCardTitle(title: "terminal.title", icon: "terminal")
                    terminal
                }
                permissionCard {
                    MacPermissionCardTitle(title: "screen.sharing.title", icon: "display")
                    screen
                }
                permissionCard {
                    files
                    // The clipboard and files taken from this device follow it too, so it stays usable with sharing off.
                    if let registration = model.mcpRegistration(for: fingerprint) {
                        GatekeeperCheckToggle(registration: registration, defaults: model.cloudPreferences)
                    }
                }
                permissionCard {
                    MacPermissionCardTitle(title: "browser.title", icon: "globe")
                    browser
                }
            }
            .environment(\.isPermissionCard, true)
        case .columns:
            let column = GridItem(.fixed(columnWidth), spacing: 0, alignment: .topLeading)
            LazyVGrid(columns: Array(repeating: column, count: columnCount), alignment: .leading, spacing: 10) {
                serviceColumn("terminal.title") { terminal }
                serviceColumn("screen.sharing.title") { screen }
                serviceColumn("files.sharing.title") { files }
                serviceColumn("browser.title") { browser }
            }
            .frame(width: columnWidth * CGFloat(columnCount), alignment: .leading)
        }
    }

    private func permissionCard<Control: View>(@ViewBuilder control: () -> Control) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            control()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(14)
        .dashboardSurface()
    }

    private func serviceColumn<Control: View>(_ title: LocalizedStringKey,
                                              @ViewBuilder control: () -> Control) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if showsColumnLabels { Text(title).font(.caption).foregroundStyle(JIKAStyle.muted) }
            control()
        }
    }
}

@MainActor
struct MacGuestServices: View {
    @ObservedObject var guest: GuestConnectionModel
    var showsDisplayPicker = true
    var showsLevelNotes = true

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let terminal = guest.terminalSession {
                GuestTerminalControls(model: terminal, showsLevelNote: showsLevelNotes)
            }
            LabeledContent("screen.sharing.title") {
                ReceiverScreenControls(enabled: guest.isSharing, displayID: guest.sharingDisplayID,
                                       allowsControl: guest.guestControlRequested, showsDisplayPicker: showsDisplayPicker,
                                       showsLevelNote: showsLevelNotes, hostedScreen: guest,
                                       preparing: guest.isSelectingScreen,
                                       allowsDisplayChangeWhileSharing: false,
                                       setDisplay: { display in
                                           if let display { await guest.startSharingAndWaitForDisplay(displayID: display) }
                                           else { guest.stopScreenSharing() }
                                       },
                                       setControl: { await guest.setRemoteControlAllowed($0) })
            }
            if let reason = guest.errorMessage ?? guest.remoteControlStatus {
                Text(reason).font(.callout).foregroundStyle(JIKAStyle.muted)
            }
        }
        .accessibilityElement(children: .contain)
    }
}

@MainActor
private struct GuestTerminalControls: View {
    @ObservedObject var model: SessionModel
    let showsLevelNote: Bool

    var body: some View {
        let level = MacServiceLevel(enabled: model.guestTerminalAllowed, input: model.guestTerminalInputConsent)
        LabeledContent("terminal.title") {
            VStack(alignment: .leading, spacing: 5) {
                MacServicePicker(title: L("terminal.title"), interaction: L("terminal.input.title"), level: Binding(get: {
                    MacServiceLevel(enabled: model.guestTerminalAllowed, input: model.guestTerminalInputConsent)
                }, set: { level in
                    model.setGuestTerminalAllowed(level != .off, acceptsInput: level == .interact)
                }))
                .disabled(!model.terminalChannelReady)
                .help("terminal.input.permission.hint")
                .accessibilityIdentifier("receive.terminal")
                if showsLevelNote { MacPermissionNote(level.terminalNote(guest: true), strong: level == .interact) }
            }
        }
    }
}

@MainActor
enum ReceiverPermissionIssue {
    case screenRecording, accessibility

    func isResolved(screenAccess: MacScreenCaptureAccess, accessibilityTrusted: () -> Bool) -> Bool {
        switch self {
        case .screenRecording: screenAccess.check(requestIfNeeded: false)
        case .accessibility: accessibilityTrusted()
        }
    }

    var message: String {
        switch self {
        case .screenRecording: MacScreenCaptureAccess.recoveryInstructions
        case .accessibility: L(.permissionAccessibilityRequired(JIKABrand.name))
        }
    }

    var settingsURL: URL {
        let pane = self == .screenRecording ? "Privacy_ScreenCapture" : "Privacy_Accessibility"
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!
    }
}

@MainActor
struct ReceiverScreenControls: View {
    let enabled: Bool
    let displayID: CGDirectDisplayID?
    let allowsControl: Bool
    var showsDisplayPicker = true
    var showsLevelNote = false
    /// The live screen session, when this Mac is hosting one for the device.
    var hostedScreen: GuestConnectionModel? = nil
    var preparing = false
    var allowsDisplayChangeWhileSharing = true
    let setDisplay: (CGDirectDisplayID?) async -> Void
    let setControl: (Bool) async -> Void
    @AppStorage(MacScreenSharingPreferences.shareAudioKey) private var sharesAudio = true
    @State private var displays: [GuestScreenDisplayOption] = []
    @State private var selection: CGDirectDisplayID?
    @State private var permissionIssue: ReceiverPermissionIssue?
    @State private var changing = false

    private var selectedDisplay: GuestScreenDisplayOption? {
        if enabled && displayID == nil { return nil }
        if let id = displayID ?? selection { return displays.first { $0.id == id } }
        return displays.first(where: \.isMain) ?? displays.first
    }

    var body: some View {
        let level = MacServiceLevel(enabled: enabled, input: allowsControl)
        VStack(alignment: .leading, spacing: 5) {
            MacServicePicker(title: L("screen.sharing.title"), interaction: L("control.title"), level: Binding(get: {
                MacServiceLevel(enabled: enabled, input: allowsControl)
            }, set: { change($0) }))
            .disabled(changing || preparing || (!enabled && selectedDisplay == nil))
            .help(level.screenNote)
            .accessibilityHint(Text(level.screenNote))
            .accessibilityIdentifier("receive.screen")
            if showsLevelNote { MacPermissionNote(level.screenNote, strong: level == .interact) }
            if showsDisplayPicker && (displays.count > 1 || (enabled && selectedDisplay == nil)) {
                Picker("screen.display.select", selection: Binding(get: { selectedDisplay?.id }, set: { id in
                    selection = id
                    if enabled, allowsDisplayChangeWhileSharing, let id { Task { await setDisplay(id) } }
                })) {
                    if selectedDisplay == nil {
                        Text(enabled ? L("screen.display.waiting") : L("screen.host.disconnected")).tag(CGDirectDisplayID?.none)
                    }
                    ForEach(displays) { display in Text(displayName(display)).tag(Optional(display.id)) }
                }
                .labelsHidden()
                .controlSize(.small)
                .disabled(preparing || changing || (enabled && !allowsDisplayChangeWhileSharing))
                .accessibilityLabel("screen.display.select")
            }
            // With the preference off no sound leaves this Mac, so there is nothing to disclose.
            if enabled && sharesAudio {
                if let hostedScreen { HostedScreenAudioNote(screen: hostedScreen, showsHint: showsLevelNote) }
                else if showsLevelNote { ScreenAudioNote() }
            }
            if let hostedScreen {
                HostedScreenMicrophoneControls(microphone: hostedScreen.microphone)
            }
            if let permissionIssue {
                Text(permissionIssue.message).font(.caption).foregroundStyle(JIKAStyle.danger)
                    .fixedSize(horizontal: false, vertical: true)
                VStack(alignment: .leading, spacing: 4) {
                    Button("settings.system.open") { NSWorkspace.shared.open(permissionIssue.settingsURL) }
                    if permissionIssue == .screenRecording {
                        Button(L(.appShowInFinder(JIKABrand.name))) {
                            NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
                        }
                    }
                }
                .buttonStyle(.link)
                .font(.caption)
            }
        }
        .onAppear(perform: refreshDisplays)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
            refreshDisplays()
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.screensDidWakeNotification)) { _ in
            refreshDisplays()
        }
        .onChange(of: displayID) { _, _ in refreshDisplays() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if permissionIssue?.isResolved(screenAccess: MacScreenCaptureAccess(), accessibilityTrusted: { GuestScreenInput.isTrusted }) == true {
                permissionIssue = nil
            }
        }
    }

    private func change(_ level: MacServiceLevel) {
        guard !changing, !preparing else { return }
        permissionIssue = nil
        if level != .off && !enabled {
            guard selectedDisplay != nil else { return }
            guard MacScreenCaptureAccess().check(requestIfNeeded: true) else {
                permissionIssue = .screenRecording
                return
            }
        }
        if level == .interact && !GuestScreenInput.isTrusted {
            GuestScreenInput.requestAccessibility()
            guard GuestScreenInput.isTrusted else {
                permissionIssue = .accessibility
                return
            }
        }
        changing = true
        Task {
            if level == .off { await setDisplay(nil) }
            else {
                if !enabled, let display = selectedDisplay { await setDisplay(display.id) }
                await setControl(level == .interact)
            }
            changing = false
        }
    }

    private func displayName(_ option: GuestScreenDisplayOption) -> String {
        if option.isMain { return L(.displayMainName(option.name)) }
        let matching = displays.filter { $0.name == option.name && !$0.isMain }
        guard matching.count > 1, let index = matching.firstIndex(of: option) else { return option.name }
        return L(.displayNameNumber(option.name, index + 1))
    }

    private func refreshDisplays() {
        displays = GuestScreenCapture.displayOptions()
        if let selection, !displays.contains(where: { $0.id == selection }) { self.selection = nil }
    }
}

/// Sound follows the screen permission, so the row says so and shows when it is leaving this Mac.
@MainActor
private struct ScreenAudioNote: View {
    var sending = false
    /// Without the hint, only a viewer that is listening right now is shown.
    var showsHint = true

    var body: some View {
        Group {
            if sending {
                Label("screen.audio.sending", systemImage: "speaker.wave.2.fill").foregroundStyle(JIKAStyle.warning)
            } else if showsHint {
                Text("screen.sharing.audio.hint").foregroundStyle(JIKAStyle.muted)
            }
        }
        .font(.caption)
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: MacServicePicker.width, alignment: .leading)
    }
}

@MainActor
private struct HostedScreenAudioNote: View {
    @ObservedObject var screen: GuestConnectionModel
    var showsHint = true

    var body: some View {
        ScreenAudioNote(sending: screen.isSendingScreenAudio, showsHint: showsHint)
    }
}

@MainActor
private struct HostedScreenMicrophoneControls: View {
    @ObservedObject var microphone: ScreenMicrophoneSession

    var body: some View {
        if microphone.state != .off {
            VStack(alignment: .leading, spacing: 4) {
                Label(microphone.state == .active ? L("screen.microphone.receiving") : L("screen.microphone.preparing"),
                      systemImage: "mic.fill")
                    .foregroundStyle(JIKAStyle.warning)
                if microphone.state == .active {
                    Text("screen.microphone.receiving.hint")
                        .foregroundStyle(JIKAStyle.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Button("screen.microphone.stop", action: microphone.stop)
                    .buttonStyle(.link)
                    .accessibilityIdentifier("host.screen.microphone.stop")
            }
            .font(.caption)
            .frame(width: MacServicePicker.width, alignment: .leading)
        }
        if let message = microphone.message {
            Text(verbatim: message)
                .font(.caption)
                .foregroundStyle(JIKAStyle.danger)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: MacServicePicker.width, alignment: .leading)
        }
    }
}

extension GuestConnectionModel {
    @MainActor
    func startSharingAndWaitForDisplay(displayID: CGDirectDisplayID) async {
        await startSharing(displayID: displayID)
        // Selection completes on the first frame or when the selected display reports sleep.
        let deadline = ContinuousClock.now + .seconds(6)
        while isSelectingScreen && phase == .connected && ContinuousClock.now < deadline {
            do { try await Task.sleep(for: .milliseconds(30)) } catch { return }
        }
    }
}
