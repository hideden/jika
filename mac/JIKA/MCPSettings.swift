import AppKit
import Combine
import SwiftUI

enum MCPAccess: String, Codable, CaseIterable, Identifiable {
    case fileList, upload, screenView, pointer, keyboard
    case terminalView, terminalInput
    var id: Self { self }

    var title: String { String(localized: String.LocalizationValue("mcp.access." + rawValue.lowercased())) }
}

enum MCPCommonAccess: String, CaseIterable, Codable {
    case peers, connect, pairingQR, pairingCode, joinPairing, guestGet, guestInput
    case localCreate, localRead, localInput, power

    var title: String { String(localized: String.LocalizationValue("mcp.common." + rawValue.lowercased())) }
}

@MainActor
final class MCPSettings: ObservableObject {
    static let shared = MCPSettings(defaults: .standard)

    struct Session: Identifiable {
        let id: UUID
        let clientName: String
        let processID: pid_t?
        let approvedAt = Date()
    }

    enum Change {
        case availability, exportFolder, viewers, common(MCPCommonAccess), device(UUID), revokeSession(UUID)

        func affects(_ tool: MCPTool, registration: UUID?) -> Bool {
            switch self {
            case .availability: true
            case .exportFolder: tool == .upload
            case .viewers: tool.viewerRequest || tool == .peers
            case .common(let access): tool.common == access
            case .device(let id): !tool.viewerRequest && registration == id
            case .revokeSession: false
            }
        }
    }

    let changes = PassthroughSubject<Change, Never>()
    @Published private(set) var sessions: [Session] = []
    var approvedProcessCount: Int? {
        let ids = sessions.compactMap(\.processID)
        guard ids.count == sessions.count else { return nil }
        return Set(ids).count
    }

    private let defaults: UserDefaults
    struct Configuration: Codable {
        var enabled = false
        var allowViewerBrowser = false
        var allowViewerFile = false
        var common: Set<MCPCommonAccess> = []
        // Key by pairing incarnation. Unpairing and registering the same public key starts fresh.
        var devices: [String: Set<MCPAccess>] = [:]
        var exportFolder: MacSharedFolderGrant?
        var enabledDevices: Set<String> = []

        init() {}

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            enabled = try values.decode(Bool.self, forKey: .enabled)
            // In the previous format, enabling MCP included both viewer requests.
            // Its predecessor only had grants for individual devices.
            let previouslyAllowed = enabled && values.contains(.enabledDevices)
            allowViewerBrowser = try values.decodeIfPresent(Bool.self, forKey: .allowViewerBrowser) ?? previouslyAllowed
            allowViewerFile = try values.decodeIfPresent(Bool.self, forKey: .allowViewerFile) ?? previouslyAllowed
            let names = try values.decodeIfPresent([String].self, forKey: .common) ?? []
            common = Set(names.compactMap(MCPCommonAccess.init(rawValue:)))
            exportFolder = try values.decodeIfPresent(MacSharedFolderGrant.self, forKey: .exportFolder)
            let previous = try values.decode([String: [String]].self, forKey: .devices)
            devices = previous.mapValues { Set($0.compactMap(MCPAccess.init(rawValue:))) }
            // Before the per-Mac switch, any outgoing grant (including discovery only) exposed the Mac.
            enabledDevices = try values.decodeIfPresent(Set<String>.self, forKey: .enabledDevices)
                ?? Set(previous.keys.filter { previous[$0]?.contains("status") == true || devices[$0]?.isEmpty == false })
        }

        func permitsViewer(_ tool: MCPTool) -> Bool {
            switch tool {
            case .presentURL: allowViewerBrowser
            case .presentFile: allowViewerFile
            case .status: allowViewerBrowser || allowViewerFile
            default: false
            }
        }

        func permits(_ tool: MCPTool, on registration: UUID) -> Bool {
            enabledDevices.contains(registration.uuidString) && tool.permitted(devices[registration.uuidString] ?? [])
        }
    }
    @Published private(set) var config: Configuration

    init(defaults: UserDefaults) {
        self.defaults = defaults
        config = defaults.data(forKey: "mcp.configuration").flatMap {
            try? JSONDecoder().decode(Configuration.self, from: $0)
        } ?? Configuration()
    }

    func update(_ edit: (inout Configuration) -> Void) {
        var next = config
        edit(&next)
        guard let data = try? JSONEncoder().encode(next) else { return }
        defaults.set(data, forKey: "mcp.configuration")
        let old = config
        config = next
        if old.enabled != next.enabled { changes.send(.availability) }
        if old.exportFolder != next.exportFolder { changes.send(.exportFolder) }
        for access in old.common.symmetricDifference(next.common) { changes.send(.common(access)) }
        if old.allowViewerBrowser != next.allowViewerBrowser || old.allowViewerFile != next.allowViewerFile {
            changes.send(.viewers)
        }
        let ids = Set(old.devices.keys).union(next.devices.keys).union(old.enabledDevices).union(next.enabledDevices)
        for id in ids where old.devices[id] != next.devices[id] || old.enabledDevices.contains(id) != next.enabledDevices.contains(id) {
            if let registration = UUID(uuidString: id) { changes.send(.device(registration)) }
        }
    }

    func addSession(_ id: UUID, clientName: String, processID: pid_t?) {
        sessions.append(Session(id: id, clientName: clientName, processID: processID))
    }

    func removeSession(_ id: UUID) {
        guard let index = sessions.firstIndex(where: { $0.id == id }) else { return }
        sessions.remove(at: index)
    }

    func revokeSession(_ id: UUID) {
        changes.send(.revokeSession(id))
    }

    func setEnabled(_ enabled: Bool, for registration: UUID) {
        update {
            if enabled { $0.enabledDevices.insert(registration.uuidString) }
            else { $0.enabledDevices.remove(registration.uuidString) }
        }
    }

    func permissions(_ registration: UUID) -> Set<MCPAccess> {
        config.devices[registration.uuidString] ?? []
    }

    func exposureBinding(for registration: UUID) -> Binding<Bool> {
        Binding(get: { self.config.enabledDevices.contains(registration.uuidString) },
                set: { self.setEnabled($0, for: registration) })
    }

    func permissionBinding(_ access: MCPAccess, for registration: UUID) -> Binding<Bool> {
        Binding(get: { self.permissions(registration).contains(access) },
                set: { self.set(access, enabled: $0, for: registration) })
    }

    func set(_ access: MCPAccess, enabled: Bool, for registration: UUID) {
        update { config in
            var grants = config.devices[registration.uuidString] ?? []
            if enabled {
                grants.insert(access)
                if access == .pointer || access == .keyboard { grants.insert(.screenView) }
                if access == .terminalInput { grants.insert(.terminalView) }
            } else {
                grants.remove(access)
                if access == .screenView { grants.subtract([.pointer, .keyboard]) }
                if access == .terminalView { grants.remove(.terminalInput) }
            }
            config.devices[registration.uuidString] = grants
        }
    }

}

enum MCPRegistrationClient: String, CaseIterable {
    case codex = "Codex"
    case claude = "Claude Code"

    func command(for bundleURL: URL) -> String {
        let executable = bundleURL.appendingPathComponent("Contents/Helpers/jika")
        let quoted = "'" + executable.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let prefix = self == .codex ? "codex mcp add" : "claude mcp add --transport stdio"
        return "\(prefix) jika -- \(quoted) mcp"
    }
}

/// The terminal's tab label, kept current as its foreground command changes.
private struct ApprovedTerminalName: View {
    @ObservedObject var terminal: LocalTerminalSession

    var body: some View { Text(verbatim: "\(terminal.number)  \(terminal.title)") }
}

@MainActor
struct MCPSettingsView: View {
    @ObservedObject var settings: MCPSettings
    @ObservedObject var terminals: TrustedTerminals
    @State private var error: String?

    init(settings: MCPSettings? = nil, terminals: TrustedTerminals? = nil) {
        _settings = ObservedObject(wrappedValue: settings ?? .shared)
        _terminals = ObservedObject(wrappedValue: terminals ?? .shared)
    }

    /// What kind of session a row is, and when it was approved.
    private static func detail(_ kind: String, since date: Date) -> Text {
        Text(verbatim: kind + " · " + date.formatted(.dateTime.hour().minute().second()))
    }

    var body: some View {
        Section {
            Toggle("mcp.enable", isOn: Binding(get: { settings.config.enabled }, set: { value in
                settings.update { $0.enabled = value }
            }))
            Text("mcp.device.location").font(.callout).foregroundStyle(.secondary)
        }
        Section("mcp.sessions") {
            // Each approved terminal is one shell process.
            let mcp = settings.approvedProcessCount
            let terminalRows = terminals.terminals
            LabeledContent {
                Text((mcp ?? settings.sessions.count) + terminalRows.count, format: .number).monospacedDigit()
            } label: {
                Text(mcp == nil ? LocalizedStringKey("mcp.sessions.approved") : "mcp.sessions.processes")
            }
            .accessibilityIdentifier("mcp.approved.process.count")
            ForEach(settings.sessions) { session in
                LabeledContent {
                    Button("mcp.sessions.revoke") { settings.revokeSession(session.id) }
                } label: {
                    Text(verbatim: session.clientName)
                    Self.detail(L("mcp.sessions.kind.mcp"), since: session.approvedAt)
                }
            }
            ForEach(terminalRows) { entry in
                if let terminal = entry.terminal {
                    LabeledContent {
                        Button("mcp.sessions.revoke") { terminals.remove(entry.id) }
                    } label: {
                        ApprovedTerminalName(terminal: terminal)
                        Self.detail(L("mcp.sessions.kind.terminal"), since: entry.approvedAt)
                    }
                }
            }
            Text("mcp.sessions.terminal.note").font(.callout).foregroundStyle(.secondary)
        }
        Section("mcp.common.permissions") {
            ForEach(MCPCommonAccess.allCases, id: \.self) { access in
                Toggle(access.title, isOn: Binding(get: { settings.config.common.contains(access) }, set: { enabled in
                    settings.update { config in
                        if enabled { config.common.insert(access) } else { config.common.remove(access) }
                    }
                }))
            }
            Toggle("mcp.common.browser", isOn: Binding(get: { settings.config.allowViewerBrowser }, set: { value in
                settings.update { $0.allowViewerBrowser = value }
            }))
            Toggle("mcp.common.file", isOn: Binding(get: { settings.config.allowViewerFile }, set: { value in
                settings.update { $0.allowViewerFile = value }
            }))
        }
        Section("mcp.registration.commands") {
            ForEach(MCPRegistrationClient.allCases, id: \.self) { client in
                let command = client.command(for: Bundle.main.bundleURL)
                HStack(alignment: .top, spacing: 10) {
                    Text(verbatim: command)
                        .font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled)
                        .lineLimit(nil)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    CopyButton(title: "\(client.rawValue) · \(L("action.copy"))", value: command)
                        .labelStyle(.iconOnly)
                        .help("action.copy")
                }
            }
        }
        Section {
            let folder = settings.config.exportFolder
            LabeledContent {
                HStack(spacing: 8) {
                    Button(folder == nil ? LocalizedStringKey("mcp.choosefolder") : "mcp.exportfolder.change",
                           action: chooseExportFolder)
                        .accessibilityIdentifier("mcp.exportfolder.choose")
                    if folder != nil {
                        Button("action.remove") { settings.update { $0.exportFolder = nil } }
                            .accessibilityIdentifier("mcp.exportfolder.remove")
                    }
                }
                .fixedSize()
            } label: {
                if let folder {
                    Label(folder.displayPath, systemImage: "folder")
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(folder.selectedPath ?? folder.name)
                } else {
                    Text("mcp.exportfolder.none").foregroundStyle(.secondary)
                }
            }
            if let error { Text(error).foregroundStyle(.red) }
        } header: {
            Text("mcp.exportfolder")
        } footer: {
            Text("mcp.exportfolder.note")
        }
    }

    private func chooseExportFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.message = L("mcp.exportfolder.choose")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let grant = try MacSharedFolderGrant(url: url, access: .readOnly)
            settings.update { $0.exportFolder = grant }
            error = nil
        } catch { self.error = error.localizedDescription }
    }
}

@MainActor
struct MCPDeviceControls: View {
    let peer: MCPPeer
    @ObservedObject var connections: OutgoingConnections
    @ObservedObject var settings = MCPSettings.shared
    @State private var editing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("mcp.destination.settings").font(.headline).foregroundStyle(JIKAStyle.ink)
                .accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 12) {
                    Toggle(isOn: settings.exposureBinding(for: peer.registration)) {
                        HStack {
                            Label("mcp.list.expose", systemImage: "switch.2")
                                .font(.system(size: 13, weight: .semibold))
                            Spacer(minLength: 8)
                        }
                    }
                    .toggleStyle(.switch)
                    .accessibilityIdentifier("peer.mcp.enabled")
                    if !settings.config.enabled {
                        Text("mcp.device.globaloff").font(.callout).foregroundStyle(JIKAStyle.muted)
                    }
                    permissionsButton
                }
                .padding(16)
                Divider()
                PeerPresentationPreferences(registration: peer.registration, defaults: connections.setup.cloudPreferences)
                    .padding(16)
                Divider()
                GatekeeperCheckToggle(registration: peer.registration, defaults: connections.setup.cloudPreferences,
                                      compact: false)
                    .padding(16)
            }
            .dashboardSurface()
        }
        .sheet(isPresented: $editing) {
            MCPDevicePermissions(peer: peer, settings: settings)
        }
    }

    private var permissionsButton: some View {
        Button { editing = true } label: {
            Label("mcp.device.permissions", systemImage: "slider.horizontal.3")
        }
        .buttonStyle(MacDashboardToolbarButton())
        .accessibilityIdentifier("peer.mcp.permissions")
    }
}

@MainActor
private struct MCPDevicePermissions: View {
    let peer: MCPPeer
    @ObservedObject var settings: MCPSettings
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(verbatim: peer.name).font(.title3.bold())
                Spacer()
                Button("action.done") { dismiss() }.keyboardShortcut(.defaultAction)
            }.padding().background(JIKAStyle.surface)
            Divider()
            Form {
                Section("mcp.device.permissions") {
                    ForEach(MCPAccess.allCases) { access in
                        Toggle(access.title, isOn: settings.permissionBinding(access, for: peer.registration))
                    }
                }
            }.formStyle(.grouped)
        }.frame(minWidth: 400, idealWidth: 460, minHeight: 350, idealHeight: 390)
        .background(JIKAStyle.canvas)
    }
}

struct MCPPeer: Identifiable {
    let id: String
    let registration: UUID
    let name: String
    var label: String { "\(name) · \(id.suffix(8))" }

    @MainActor static func pairedMacs(in connections: OutgoingConnections) -> [Self] {
        connections.pairedMacs.compactMap { target in
            guard let registration = connections.setup.mcpRegistration(for: target.id) else { return nil }
            return Self(id: target.id, registration: registration, name: target.name)
        }
    }

    @MainActor static func all(in connections: OutgoingConnections) -> [Self] {
        let setup = connections.setup
        let people = setup.deviceListPeople.flatMap(\.devices)
        let targets = connections.targets
        var result: [Self] = []
        for id in setup.registeredPeerFingerprints {
            guard let registration = setup.mcpRegistration(for: id) else { continue }
            let incoming = setup.incomingRegisteredSession(for: id) ?? setup
            let live = (incoming.registeredScreenPeer == id ? incoming.peerDisplayName : nil) ?? connections.link(for: id)?.model.peerDisplayName
            let saved = setup.rememberedDisplayName(for: id) ?? people.first(where: { $0.id == id })?.displayName
            let fallback = targets.first(where: { $0.id == id })?.name ?? String(id.suffix(8))
            result.append(Self(id: id, registration: registration, name: live ?? saved ?? fallback))
        }
        return result.sorted { $0.label.localizedStandardCompare($1.label) == .orderedAscending }
    }
}
