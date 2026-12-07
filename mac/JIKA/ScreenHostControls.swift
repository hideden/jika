import AppKit
import SwiftUI

enum MacServiceLevel: Int {
    case off, view, interact

    init(enabled: Bool, input: Bool) {
        self = !enabled ? .off : input ? .interact : .view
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

struct MacPermissionPicker<Option: Hashable>: View {
    let title: String
    // The first segment turns the service off.
    let options: [(value: Option, title: String)]
    @Binding var selection: Option
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        // AppKit delivers segment actions inside SwiftUI's update transaction.
        let choice = Binding(get: { selection }, set: { newValue in
            Task { @MainActor in selection = newValue }
        })
        Picker(title, selection: choice) {
            ForEach(options, id: \.value) { option in Text(verbatim: option.title).tag(option.value) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .accessibilityLabel(title)
        .frame(width: MacServicePicker.width)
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
                        .font(.system(size: 11, weight: .semibold))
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
        let terminal = VStack(alignment: .leading, spacing: 5) {
            MacServicePicker(title: L("terminal.title"), interaction: L("terminal.input.title"), level: Binding(get: {
                MacServiceLevel(enabled: services.terminalEnabled, input: services.terminalInputAllowed)
            }, set: { level in
                model.setReceiverTerminalPermissions(enabled: level != .off, allowsInput: level == .interact, for: fingerprint)
            }))
            .help("terminal.input.permission.hint")
            .accessibilityIdentifier("receive.terminal")

            Toggle("terminal.image.paste.allow", isOn: Binding(
                get: { services.terminalImagePasteAllowed },
                set: { model.setReceiverTerminalImagePasteAllowed($0, for: fingerprint) }
            ))
            .toggleStyle(.switch)
            .controlSize(.mini)
            .disabled(!services.terminalEnabled || !services.terminalInputAllowed)
            .help("terminal.image.paste.allow.hint")
            .accessibilityHint("terminal.image.paste.allow.hint")
            .accessibilityIdentifier("receive.terminal.imagePaste")
            .frame(maxWidth: layout == .detail ? 204 : nil, alignment: .leading)
        }
        let screen = ReceiverScreenControls(enabled: services.screenEnabled, displayID: services.screenDisplayID,
                                            allowsControl: services.screenControlAllowed, showsDisplayPicker: showsDisplayPicker,
                                            setDisplay: { model.setReceiverScreenDisplay($0, for: fingerprint) },
                                            setControl: { model.setReceiverScreenControlAllowed($0, for: fingerprint) })
        let files = MacSharedFolderControls(model: model, peer: fingerprint)
        let browser = MacBrowserPermissionControl(model: model, peer: fingerprint)
        switch layout {
        case .popover:
            VStack(spacing: 8) {
                LabeledContent("terminal.title") { terminal }
                Divider()
                LabeledContent("screen.sharing.title") { screen }
                Divider()
                LabeledContent("files.sharing.title") { files }
                Divider()
                LabeledContent("browser.title") { browser }
            }
        case .detail:
            let column = GridItem(.adaptive(minimum: 220), spacing: 12, alignment: .topLeading)
            LazyVGrid(columns: [column], alignment: .leading, spacing: 12) {
                permissionCard("terminal.title", icon: "terminal") { terminal }
                permissionCard("screen.sharing.title", icon: "display") { screen }
                permissionCard("files.sharing.title", icon: "folder") { files }
                permissionCard("browser.title", icon: "globe") { browser }
            }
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

    private func permissionCard<Control: View>(_ title: LocalizedStringKey, icon: String,
                                               @ViewBuilder control: () -> Control) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: icon)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(JIKAStyle.ink)
                .accessibilityAddTraits(.isHeader)
            control()
        }
        .frame(maxWidth: .infinity, minHeight: 68, alignment: .topLeading)
        .padding(12)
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
    var invitation: MacGuestReception.InvitationServices? = nil
    var showsDisplayPicker = true

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let terminal = guest.terminalSession { GuestTerminalControls(model: terminal, willChange: { invitation?.cancelPendingTerminal() }) }
            LabeledContent("screen.sharing.title") {
                ReceiverScreenControls(enabled: guest.isSharing, displayID: guest.sharingDisplayID,
                                       allowsControl: guest.guestControlRequested, showsDisplayPicker: showsDisplayPicker,
                                       preparing: guest.isSelectingScreen,
                                       allowsDisplayChangeWhileSharing: false,
                                       willChange: { invitation?.cancelPendingScreen() },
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
    let willChange: () -> Void

    var body: some View {
        LabeledContent("terminal.title") {
            MacServicePicker(title: L("terminal.title"), interaction: L("terminal.input.title"), level: Binding(get: {
                MacServiceLevel(enabled: model.guestTerminalAllowed, input: model.guestTerminalInputConsent)
            }, set: { level in
                willChange()
                model.setGuestTerminalAllowed(level != .off, acceptsInput: level == .interact)
            }))
            .disabled(!model.terminalChannelReady)
            .help("terminal.input.permission.hint")
            .accessibilityIdentifier("receive.terminal")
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
    var preparing = false
    var allowsDisplayChangeWhileSharing = true
    var willChange: () -> Void = {}
    let setDisplay: (CGDirectDisplayID?) async -> Void
    let setControl: (Bool) async -> Void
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
        VStack(alignment: .leading, spacing: 5) {
            MacServicePicker(title: L("screen.sharing.title"), interaction: L("control.title"), level: Binding(get: {
                MacServiceLevel(enabled: enabled, input: allowsControl)
            }, set: { change($0) }))
            .disabled(changing || preparing || (!enabled && selectedDisplay == nil))
            .accessibilityIdentifier("receive.screen")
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
        willChange()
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
