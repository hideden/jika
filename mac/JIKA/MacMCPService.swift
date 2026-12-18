import AppKit
import ImageIO
import UniformTypeIdentifiers

@MainActor
final class MacMCPService {
    let settings: MCPSettings
    let local: MCPCommonOperations?
    let connections: OutgoingConnections
    let confirm: @MainActor (CommandApprovalRequest) async throws -> Bool
    let terminals: TrustedTerminals
    private var terminalBusy: Set<String> = []
    private var pendingConnection: Set<String> = []
    private struct Snapshot {
        let token = UUID()
        let screen: UUID
        let width: Int
        let height: Int
        let taken = ContinuousClock.now
    }
    private var snapshots: [String: Snapshot] = [:]

    init(connections: OutgoingConnections, settings: MCPSettings? = nil, local: MCPCommonOperations? = nil,
         terminals: TrustedTerminals? = nil,
         confirm: @escaping @MainActor (CommandApprovalRequest) async throws -> Bool = { try await CommandApprovalPanel.shared.ask($0) }) {
        self.local = local
        self.confirm = confirm
        self.terminals = terminals ?? .shared
        self.connections = connections
        self.settings = settings ?? .shared
    }

    private var peers: [MCPPeer] { MCPPeer.all(in: connections) }
    var tools: [[String: Any]] {
        guard settings.config.enabled else { return [] }
        let macs = MCPPeer.pairedMacs(in: connections)
        return MCPTool.allCases.filter { tool in
            if let access = tool.common { return settings.config.common.contains(access) }
            return settings.config.permitsViewer(tool) || macs.contains { settings.config.permits(tool, on: $0.registration) }
        }.map(\.schema)
    }

    private func incoming(_ id: String) -> SessionModel? {
        let setup = connections.setup
        return [setup, setup.incomingRegisteredSession(for: id)].compactMap { $0 }.first { $0.registeredScreenPeer == id }
    }

    private func outgoing(_ id: String) -> SessionModel? {
        guard let model = connections.link(for: id)?.model, model.isConnectingToPeer, model.phase == .connected,
              model.peerPublicKeys?.fingerprint == id else { return nil }
        return model
    }

    func call(_ tool: MCPTool, _ args: [String: Any], session: MCPAuthorization, clientName: String = L("mcp.session.client"),
              onApproval: @escaping @MainActor () -> Void = {}) async throws -> [[String: Any]] {
        guard settings.config.enabled else { throw MCPFailure("MCP is disabled in JIKA settings.") }
        guard tool.accepts(args) else { throw MCPFailure("Invalid tool arguments.") }
        func authorize() async throws {
            try await session.authorize(confirm: { [confirm] in
                // The client chooses this name itself, and the value says so.
                let requester = CommandApprovalRequest.Row(label: L("command.field.requester"),
                                                           value: String(format: L("command.requester.mcp"), clientName))
                return try await confirm(CommandApprovalRequest(title: L("mcp.session.approve"), rows: [requester],
                                                                note: L("mcp.session.approve.details")))
            }, onApproval: onApproval)
        }
        if let access = tool.common, tool != .connect {
            func check() throws {
                try Task.checkCancellation()
                guard settings.config.enabled, settings.config.common.contains(access) else {
                    throw MCPFailure(L("command.revoked"))
                }
            }
            try check()
            let targetsPeer = tool == .peerNotifications || tool == .notify
            guard tool == .peers || targetsPeer || local != nil else {
                throw MCPFailure("The local JIKA workspace is unavailable.")
            }
            let recipient = targetsPeer ? peers.first { $0.id == args["peer_id"] as? String } : nil
            if targetsPeer && recipient == nil { throw MCPFailure("Unknown device.") }
            let notice = tool == .notify ? try Self.manualNotice(message: args["message"] as? String,
                                                                open: args["open"] as? String,
                                                                tab: args["tab_id"] as? String) : nil
            try await authorize()
            try check()
            if tool == .peers { return try listPeers() }
            if let recipient, let notice {
                let setup = connections.setup
                guard setup.mcpRegistration(for: recipient.id) == recipient.registration else {
                    throw MCPFailure(L("command.revoked"))
                }
                let count = try await setup.notifyTerminalOnce(notice, target: recipient.id) { [settings] in
                    guard settings.config.enabled, settings.config.common.contains(.notify),
                          setup.mcpRegistration(for: recipient.id) == recipient.registration else {
                        throw MCPFailure(L("command.revoked"))
                    }
                }
                return try Self.json(["state":"queued", "peer_id":recipient.id, "count":count] as [String:Any])
            }
            if let recipient, let enabled = args["enabled"] as? Bool {
                let preference = try updateNotificationRecipient(recipient, enabled: enabled)
                return try Self.json(["peer_id":recipient.id, "notifications_enabled":preference.enabled,
                                      "notification_delivery":preference.delivery.rawValue,
                                      "notification_actions":preference.supportsActions,
                                      "notification_preview_registered":preference.previewRegistered] as [String:Any])
            }
            guard let local else { throw MCPFailure("The local JIKA workspace is unavailable.") }
            let result = try await local.perform(tool, args)
            try check()
            return result
        }
        guard let id = args["peer_id"] as? String, let peer = peers.first(where: { $0.id == id }) else {
            throw MCPFailure(L("command.revoked"))
        }
        func remote() -> SessionModel? { tool.viewerRequest ? incoming(id) : outgoing(id) }
        let linked = remote()
        let connectedAt = linked?.connectedAt
        func checkPermission() throws {
            try Task.checkCancellation()
            guard settings.config.enabled, connections.setup.mcpRegistration(for: id) == peer.registration else {
                throw MCPFailure(L("command.revoked"))
            }
            if tool.viewerRequest {
                guard settings.config.permitsViewer(tool) else { throw MCPFailure(L("command.revoked")) }
                guard linked?.files.canRequestPresentation == true else {
                    throw MCPFailure("This action needs a connected incoming JIKA viewer with presentation support.")
                }
            } else {
                guard connections.pairedMacs.contains(where: { $0.id == id }),
                      (tool == .connect ? settings.config.common.contains(.connect) : settings.config.permits(tool, on: peer.registration)) else { throw MCPFailure(L("command.revoked")) }
            }
            if tool != .connect {
                let current = remote()
                guard current === linked, current?.connectedAt == connectedAt else { throw MCPFailure("The connection changed.") }
            }
        }
        try checkPermission()
        if tool != .connect && linked == nil { throw MCPFailure("A connection to the selected device is required.") }
        try await authorize()
        try checkPermission()
        let result = try await perform(tool, args, peer: peer, check: checkPermission)
        try checkPermission()
        return result
    }

    private func listPeers() throws -> [[String: Any]] {
        let destinations = Set(connections.pairedMacs.map(\.id))
        let rows = peers.map { peer -> [String: Any] in
            let exposed = destinations.contains(peer.id) && settings.config.enabledDevices.contains(peer.registration.uuidString)
            let host = incoming(peer.id)
            let viewer = host?.files.canRequestPresentation == true
            let grants = exposed ? settings.permissions(peer.registration) : []
            let roots = grants.contains(.upload) ? outgoing(peer.id)?.files.sharedFolders.map { ["folder_id":$0.grant.uuidString, "name":$0.name] } ?? [] : []
            let connected = outgoing(peer.id) != nil
            let phase = connections.link(for: peer.id)?.model.phase
            let connecting = phase.map { ![.idle, .ended, .resetting, .connected].contains($0) } ?? false
            let alerts = TerminalNotificationPreference(model: connections.setup, peer: peer.id)
            return ["paired_mac":destinations.contains(peer.id),
                    "notifications_enabled":alerts.enabled, "notification_delivery":alerts.delivery.rawValue,
                    "notification_preview_registered":alerts.previewRegistered, "notification_actions":alerts.supportsActions,
                    "state": connected || host != nil ? "connected" : connecting ? "connecting" : "disconnected",
                    "upload_roots":roots, "peer_id":peer.id, "name":peer.name, "incoming":host != nil,
                    "outgoing":connected, "viewer_presentation_supported":viewer,
                    "enabled_tools":MCPTool.allCases.filter { tool in
                        if tool == .connect { return destinations.contains(peer.id) && settings.config.common.contains(.connect) }
                        if tool == .notify { return alerts.enabled && (alerts.delivery == .live || alerts.delivery == .push) && settings.config.common.contains(.notify) }
                        if tool == .peerNotifications { return alerts.delivery != .unavailable && settings.config.common.contains(.peerNotifications) }
                        return tool.viewerRequest ? viewer && settings.config.permitsViewer(tool) : tool.permitted(grants)
                    }.map(\.rawValue)]
        }
        return try Self.json(rows)
    }

    private func perform(_ tool: MCPTool, _ args: [String: Any], peer: MCPPeer,
                         check: @escaping () throws -> Void) async throws -> [[String: Any]] {
        try check()
        func string(_ key: String) throws -> String {
            guard let value = args[key] as? String, !value.isEmpty else { throw MCPFailure("Missing \(key).") }
            return value
        }
        func uuid(_ key: String) throws -> UUID {
            guard let value = UUID(uuidString: try string(key)) else { throw MCPFailure("Invalid \(key).") }
            return value
        }
        if tool == .connect { return try await connect(peer, check: check) }
        if tool.viewerRequest {
            guard let model = incoming(peer.id), model.files.canRequestPresentation else {
                throw MCPFailure("This action needs a connected incoming JIKA viewer with presentation support.")
            }
            if tool == .status {
                guard let state = model.files.presentations[try uuid("request_id")] else { throw MCPFailure("Unknown or expired request.") }
                return try Self.json(["state":state.rawValue])
            }
            let content: PeerPresentation
            if tool == .presentURL {
                content = .browser(try string("url"))
                guard content.webURL != nil, model.browserAllowed(for: peer.id) else {
                    throw MCPFailure("Enable browser access for this device and supply an HTTP(S) URL.")
                }
            } else { content = try model.files.presentationForFile(try string("path")) }
            let token = try await model.files.requestPresentation(content)
            return try Self.json(["request_id":token.uuidString, "state":"requested"])
        }
        guard let model = outgoing(peer.id) else { throw MCPFailure("Connect to the target Mac first.") }
        let source = model.connectedAt
        let current = { [self] in
            try check()
            guard outgoing(peer.id) === model, model.connectedAt == source else { throw MCPFailure("The connection changed.") }
        }
        switch tool {
        case .list:
            if args["folder_id"] == nil {
                return try Self.json(model.files.sharedFolders.map { ["folder_id":$0.grant.uuidString, "name":$0.name] })
            }
            let folder = try uuid("folder_id")
            let path = try Self.components(args["path"] as? String ?? "", allowRoot: true)
            let entries = try await model.files.list(path, folder: folder)
            return try Self.json(entries.map { ["name":$0.name, "directory":$0.isDirectory, "size":$0.size] as [String:Any] })
        case .upload:
            guard let root = settings.config.exportFolder else { throw MCPFailure("Choose a local export folder in JIKA MCP settings.") }
            let file = try root.openExportFile(Self.components(try string("source")))
            defer { try? file.close() }
            try await model.files.upload(file, to: Self.components(try string("path")), folder: try uuid("folder_id"))
            return try Self.json(["state":"saved"])
        case .screen:
            let screen = try await model.openRegisteredScreen()
            try await Self.wait(check: current) { screen.receivedImage != nil }
            guard let image = screen.receivedImage, let screenID = screen.registeredScreenID,
                  model.registeredScreen === screen, !screen.isRemoteDisplayAsleep else { throw MCPFailure("No current display.") }
            let snapshot = Snapshot(screen: screenID, width: image.width, height: image.height)
            let jpeg = try Self.jpeg(image)
            snapshots[peer.id] = snapshot
            return try Self.json(["screen_id":snapshot.token.uuidString, "coordinates":"normalized, top-left origin"]) +
                [["type":"image","mimeType":"image/jpeg","data":jpeg.base64EncodedString()]]
        case .click, .text, .key:
            guard let snapshot = snapshots[peer.id], snapshot.token == (try uuid("screen_id")),
                  snapshot.taken.duration(to: .now) < .seconds(90),
                  let screen = model.registeredScreen, screen.registeredScreenID == snapshot.screen,
                  let grant = screen.draftInputGrant, let image = screen.receivedImage,
                  image.width == snapshot.width, image.height == snapshot.height else {
                throw MCPFailure("Request a fresh snapshot and check the remote screen input permission.")
            }
            let frame: GuestInputFrame
            if tool == .click, let x = args["x"] as? Double, let y = args["y"] as? Double {
                frame = .click(x: x, y: y)
            } else if tool == .text { frame = .text(try string("text")) }
            else if tool == .key, let key = GuestInputFrame.Key(rawValue: try string("key")) {
                let names = args["modifiers"] as? [String] ?? []
                let mods = names.compactMap(GuestInputFrame.Modifier.init(rawValue:))
                guard mods.count == names.count else { throw MCPFailure("Invalid modifiers.") }
                frame = .key(key, modifiers: mods)
            } else { throw MCPFailure("Invalid screen input.") }
            guard try await model.transport.guestInputDelivery(frame, grant: grant, screenID: snapshot.screen) == .sent else {
                throw MCPFailure("Input was not sent. Check the display again.")
            }
            return try Self.json(["state":"sent"])
        case .terminals, .newTerminal, .read, .input:
            guard !terminalBusy.contains(peer.id), model.remoteTerminalAllowed else { throw MCPFailure("Terminal is unavailable or busy.") }
            terminalBusy.insert(peer.id)
            defer { terminalBusy.remove(peer.id) }
            model.requestWorkspaceCatalogIfNeeded()
            try await Self.wait(check: current) { model.remoteTerminalTabsAvailable }
            if tool == .terminals { return try Self.json(model.remoteTerminalTabs.map { ["tab_id":$0.id.uuidString, "title":$0.title] }) }
            if tool == .newTerminal {
                guard model.canCreateRemoteTerminalTab else { throw MCPFailure("Remote shell creation is unavailable.") }
                var created: UUID?
                model.createRemoteTerminalTab { created = $0 }
                try await Self.wait(check: current) { created != nil }
                return try Self.json(["tab_id":created!.uuidString])
            }
            let tab = try uuid("tab_id")
            guard model.remoteTerminalTabs.contains(where: { $0.id == tab }) else { throw MCPFailure("Unknown shell.") }
            let existing = model.activeTerminalAttachment(for: tab)
            guard let attachment = existing ?? model.newWindowTerminal() else { throw MCPFailure("No free terminal attachment.") }
            defer { if existing == nil { model.releaseWindowTerminal(attachment) } }
            if existing == nil { attachment.open(tab) }
            try await Self.wait(check: current) { attachment.state == .active }
            guard attachment.tabID == tab, model.remoteTerminalAllowed else { throw MCPFailure("Shell changed.") }
            if tool == .read {
                let bytes = try await attachment.display.snapshot()
                try current()
                guard attachment.tabID == tab, model.remoteTerminalAllowed else { throw MCPFailure("Shell changed.") }
                return [["type":"text","text":String(decoding: bytes.suffix(64000), as: UTF8.self)]]
            }
            let data = Data((try string("text") + ((args["submit"] as? Bool == true) ? "\r" : "")).utf8)
            guard data.count <= TerminalFrame.maxChunk, model.remoteTerminalInputAllowed else { throw MCPFailure("Terminal input is unavailable or too large.") }
            model.sendTerminalInput(data, to: attachment)
            return try Self.json(["state":"queued"])
        default: throw MCPFailure("Unsupported operation.")
        }
    }

    private func connect(_ peer: MCPPeer, check: () throws -> Void) async throws -> [[String: Any]] {
        if outgoing(peer.id) != nil { return try Self.json(["state":"connected"]) }
        guard connections.pairedMacs.contains(where: { $0.id == peer.id }),
              !connections.setup.hasIncomingOnlyRegistration(for: peer.id),
              pendingConnection.insert(peer.id).inserted else { throw MCPFailure("Unable to start an outgoing connection to this device.") }
        defer { pendingConnection.remove(peer.id) }
        try check()
        guard let link = connections.connect(to: peer.id) else { throw MCPFailure("No connection route.") }
        try await Self.wait(seconds: 45, check: check) {
            if link.model.phase == .ended { throw MCPFailure(link.model.error ?? "Connection ended.") }
            return self.outgoing(peer.id) === link.model
        }
        return try Self.json(["state":"connected"])
    }

    private struct SendDevice {
        let peer: MCPPeer
        let viewer: SessionModel?
        let outgoing: Bool
        let canConnect: Bool

        @MainActor var canSendNow: Bool { outgoing || viewer?.files.fileReturns.supported == true }
    }

    private var sendDevices: [SendDevice] { devicesForCLI(includeRecipients: false) }

    private func devicesForCLI(includeRecipients: Bool) -> [SendDevice] {
        let paired = Set(connections.pairedMacs.map(\.id))
        return peers.compactMap { peer in
            let viewer = incoming(peer.id)
            let outgoing = outgoing(peer.id) != nil
            let canConnect = paired.contains(peer.id) && !connections.setup.hasIncomingOnlyRegistration(for: peer.id)
            let listed = includeRecipients && connections.setup.terminalPerson(for: peer.id)?.devices.contains {
                $0.id == peer.id && $0.isListed == true
            } == true
            guard outgoing || viewer != nil || canConnect || listed else { return nil }
            return SendDevice(peer: peer, viewer: viewer, outgoing: outgoing, canConnect: canConnect)
        }
    }

    private func formatDevices(_ devices: [SendDevice]) -> String {
        guard !devices.isEmpty else { return "No paired devices available." }
        let rows = [["STATUS", "LINK", "SEND", "NOTIFY", "DELIVERY", "PEER ID", "NAME"]] + devices.map { device in
            let incoming = device.viewer != nil
            let link = device.outgoing ? (incoming ? "both" : "outgoing") : (incoming ? "incoming" : "-")
            let send = device.outgoing ? "upload" : device.canSendNow ? "return" : device.canConnect ? "--to" : "-"
            let alerts = TerminalNotificationPreference(model: connections.setup, peer: device.peer.id)
            return [device.outgoing || incoming ? "connected" : "disconnected", link, send, alerts.flag,
                    alerts.delivery.rawValue, device.peer.id, CommandApprovalRequest.display(device.peer.name)]
        }
        // All aligned columns are ASCII. Device names can contain wide characters and go last.
        let widths = (0..<(rows[0].count - 1)).map { index in rows.map { $0[index].count }.max() ?? 0 }
        return rows.map { row in
            (widths.indices.map { row[$0].padding(toLength: widths[$0], withPad: " ", startingAt: 0) } + [row[widths.count]])
                .joined(separator: "  ")
        }.joined(separator: "\n")
    }

    func sendDeviceList() -> String { formatDevices(devicesForCLI(includeRecipients: true)) }

    private func namedDevice(_ target: String, in devices: [SendDevice]) throws -> SendDevice {
        if let exact = devices.first(where: { $0.peer.id == target }) { return exact }
        let matches = devices.filter { $0.peer.name.localizedCaseInsensitiveCompare(target) == .orderedSame }
        guard matches.count == 1, let match = matches.first else {
            throw MCPFailure("Choose one device by exact name or full peer ID.\n" + formatDevices(devices))
        }
        return match
    }

    /// A positional value is always the message, including "screen" and "files".
    /// The tap destination is parsed in exactly one place for both entry points.
    private static func manualNotice(message: String?, open: String?, tab: String?) throws -> TerminalNotice {
        let notice: TerminalNotice
        if let tab {
            guard open == nil || open == "terminal", let id = UUID(uuidString: tab) else {
                throw MCPFailure("Use a valid tab_id only with a terminal notification.")
            }
            notice = TerminalNotice(tab: id, status: .done, message: message)
        } else {
            guard let action = NotificationDestination(argument: open ?? "home") else {
                throw MCPFailure("Choose home, screen, files, an HTTP(S) URL, or terminal with an existing JIKA tab.")
            }
            notice = TerminalNotice(action: action, message: message)
        }
        guard notice.isValid else { throw MCPFailure("Use a nonempty, single-line message of at most 320 UTF-8 bytes.") }
        return notice
    }

    func notifyOnce(tab: String?, message: String?, open: String? = nil, target: String?, terminal: UUID?) async throws -> String {
        // A stale or forged environment must not turn into an outside-JIKA request.
        let source = (tab != nil || terminal != nil) ? try commandTerminal(tab: tab, terminal: terminal).id : nil
        let notice = try Self.manualNotice(message: message, open: open,
                                           tab: (open == nil || open == "terminal") ? source?.uuidString : nil)
        let recipient = try target.map { try notificationPeer(named: $0) }
        let setup = connections.setup
        if source == nil, let action = notice.action {
            let label = recipient?.label ?? L(action == .home ? "command.notify.all" : "command.notify.remote")
            let destination: String
            if case .browser(let url) = action { destination = url }
            else { destination = action.defaultMessage }
            let rows: [CommandApprovalRequest.Row] = [
                Self.destination(CommandApprovalRequest.display(label)),
                .init(label: L("command.field.message"), value: CommandApprovalRequest.display(message ?? action.defaultMessage)),
                .init(label: L("command.field.open"), value: CommandApprovalRequest.display(destination)),
                Self.requester("jika notify")
            ]
            guard try await approve(.init(title: L("command.notify"), rows: rows), terminal: nil) else {
                throw MCPFailure(L("command.declined"))
            }
        }
        try Task.checkCancellation()
        let count = try await setup.notifyTerminalOnce(notice, target: recipient?.id) { [terminals] in
            if let source, !terminals.isTrusted(source) { throw MCPFailure(L("command.revoked")) }
            if let recipient, setup.mcpRegistration(for: recipient.id) != recipient.registration {
                throw MCPFailure(L("command.revoked"))
            }
        }
        return "Queued \(count) notification\(count == 1 ? "" : "s")."
    }

    private func sendDestination(_ target: String?) throws -> SendDevice {
        let devices = sendDevices
        if let target { return try namedDevice(target, in: devices) }
        let connected = devices.filter(\.canSendNow)
        guard let first = connected.first else {
            if devices.contains(where: { $0.viewer != nil }) {
                throw MCPFailure("The incoming connection cannot receive files. File return requires an updated controlling Mac.\n" + formatDevices(devices))
            }
            throw MCPFailure("No destination is connected. Connect a Mac or specify one with --to.\n" + formatDevices(devices))
        }
        guard connected.count == 1 else {
            throw MCPFailure("Multiple destinations are connected. Specify one with --to.\n" + formatDevices(connected))
        }
        return first
    }

    private func fileDetails(_ file: FileHandle) throws -> (path: String, name: String, size: Int64) {
        var info = stat()
        var bytes = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fstat(file.fileDescriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              fcntl(file.fileDescriptor, F_GETPATH, &bytes) == 0 else { throw MCPFailure("Choose a regular file.") }
        let source = String(cString: bytes)
        let name = URL(fileURLWithPath: source).lastPathComponent
        guard FileTransferSession.validComponent(name) else { throw MCPFailure("Invalid file name.") }
        return (source, name, info.st_size)
    }

    enum DisplayCommand { case file(FileHandle), browser(String) }

    /// `terminal` is the approved JIKA terminal the command came from, if any.
    func presentOnce(_ command: DisplayCommand, target: String?, terminal: UUID? = nil) async throws -> String {
        let viewers = sendDevices.filter { $0.viewer != nil }
        let device: SendDevice
        if let target { device = try namedDevice(target, in: viewers) }
        else {
            guard let only = viewers.first else { throw MCPFailure("No controlling device is connected.") }
            guard viewers.count == 1 else { throw MCPFailure("Multiple controlling devices are connected. Specify one with --to.\n" + formatDevices(viewers)) }
            device = only
        }
        guard let viewer = device.viewer, viewer.files.canRequestPresentation else { throw MCPFailure("This viewer does not support presentation requests.") }
        let connection = viewer.connectedAt
        func check() throws {
            try Task.checkCancellation()
            guard incoming(device.peer.id) === viewer, viewer.connectedAt == connection,
                  connections.setup.mcpRegistration(for: device.peer.id) == device.peer.registration else { throw MCPFailure(L("command.revoked")) }
        }
        let label = CommandApprovalRequest.display(device.peer.label)
        func present(_ content: PeerPresentation, offer: MacOfferedFile? = nil) async throws {
            try check()
            let id = offer?.id ?? UUID()
            let start = ContinuousClock.now
            do {
                _ = try await viewer.files.requestPresentation(content, id: id)
                while true {
                    try check()
                    switch viewer.files.presentations[id] {
                    case .opened: return
                    case .declined: throw MCPFailure(L("command.declined"))
                    case .unavailable, nil: throw FileTransferError.unavailable
                    case .requested: break
                    }
                    guard ContinuousClock.now - (offer?.lastActivity ?? start) < .seconds(120) else { throw FileTransferError.timeout }
                    try await Task.sleep(for: .milliseconds(100))
                }
            } catch {
                if viewer.files.presentations[id] == .requested {
                    await Task { @MainActor in
                        guard viewer.connectedAt == connection, self.incoming(device.peer.id) === viewer else { return }
                        try? await viewer.transport.sendFileFrame(.cancelPresentation(id: id))
                    }.value
                }
                throw error
            }
        }
        switch command {
        case .browser(let address):
            let content = PeerPresentation.browser(address)
            guard let url = content.webURL, viewer.browserAllowed(for: device.peer.id) else {
                throw MCPFailure("Enable browser access for this device and supply an HTTP(S) URL.")
            }
            if try BrowserLoopbackOrigin(url)?.secure == true, !viewer.files.viewerSupportsSecureLocalhost {
                throw MCPFailure("Update JIKA on the controlling device to open an HTTPS localhost URL.")
            }
            let rows: [CommandApprovalRequest.Row] = [
                Self.destination(label),
                .init(label: L("command.field.url"), value: CommandApprovalRequest.display(address)),
                Self.requester("jika browser")
            ]
            guard try await approve(CommandApprovalRequest(title: L("command.open.browser"), rows: rows), terminal: terminal) else {
                throw MCPFailure(L("command.declined"))
            }
            guard viewer.browserAllowed(for: device.peer.id) else { throw MCPFailure(L("command.revoked")) }
            try await present(content)
        case .file(let file):
            guard viewer.files.supportsOfferedPreviews else { throw MCPFailure("Update JIKA on the controlling device to preview a file from the CLI.") }
            let (path, name, size) = try fileDetails(file)
            guard size <= PeerPresentation.maximumPreviewBytes else { throw FileTransferError.previewTooLarge }
            try await confirmSend(source: path, size: size, destination: label, command: "jika open", terminal: terminal)
            try check()
            try await viewer.files.fileReturns.offerPreview(file, name: name, size: size) { offer in
                try await present(.offeredFile(name: name, size: size), offer: offer)
            }
        }
        return "Opened on " + label
    }

    func sendOnce(file: FileHandle, target: String?, folder: String?, terminal: UUID? = nil) async throws -> String {
        let device = try sendDestination(target)
        let peer = device.peer
        let (source, name, size) = try fileDetails(file)
        let label = CommandApprovalRequest.display(peer.label)
        func checkPairing() throws {
            try Task.checkCancellation()
            guard connections.setup.mcpRegistration(for: peer.id) == peer.registration else { throw MCPFailure(L("command.revoked")) }
        }
        try checkPairing()
        if !device.outgoing, let viewer = device.viewer, viewer.files.fileReturns.supported {
            guard folder == nil else { throw MCPFailure("Omit --folder for a return transfer. Choose the save location on the controlling Mac.") }
            let connection = viewer.connectedAt
            func checkViewer() throws {
                try checkPairing()
                guard incoming(peer.id) === viewer, viewer.connectedAt == connection else { throw MCPFailure("The connection changed.") }
            }
            let destination = label + " / " + CommandApprovalRequest.display(name)
            try await confirmSend(source: source, size: size, destination: destination, command: "jika send", terminal: terminal)
            try await viewer.files.fileReturns.send(file, name: name, size: size, check: checkViewer)
            return destination
        }
        guard device.outgoing || device.canConnect else { throw MCPFailure("File return requires an updated controlling Mac.") }
        if outgoing(peer.id) == nil {
            let rows = [Self.destination(label), Self.requester("jika send")]
            guard try await approve(CommandApprovalRequest(title: L("command.connect"), rows: rows), terminal: terminal) else {
                throw MCPFailure(L("command.declined"))
            }
            _ = try await connect(peer, check: checkPairing)
        }
        guard let model = outgoing(peer.id) else { throw MCPFailure("The target Mac is disconnected.") }
        let connection = model.connectedAt
        func checkConnection() throws {
            try checkPairing()
            guard outgoing(peer.id) === model, model.connectedAt == connection else { throw MCPFailure("The connection changed.") }
        }
        try await Self.wait(check: checkConnection) { model.files.grant != nil }
        guard model.files.access == .readWrite else { throw MCPFailure("The remote Mac must share a writable folder.") }
        let roots = model.files.sharedFolders
        let selected = folder.map { choice in
            roots.filter { $0.grant.uuidString.caseInsensitiveCompare(choice) == .orderedSame || $0.name == choice }
        } ?? roots
        guard selected.count == 1, let root = selected.first else {
            throw MCPFailure("Choose one shared folder with --folder NAME_OR_ID.")
        }
        let destination = label + " / " + CommandApprovalRequest.display(root.name) + " / " + CommandApprovalRequest.display(name)
        try await confirmSend(source: source, size: size, destination: destination, command: "jika send", terminal: terminal)
        try checkConnection()
        guard model.files.hasFolder(root.grant) else { throw MCPFailure("The shared folder changed.") }
        try await model.files.upload(file, to: [name], folder: root.grant)
        return destination
    }

    // The destination is always the first row of a one-time request.
    static func destination(_ value: String) -> CommandApprovalRequest.Row {
        .init(label: L("command.field.destination"), value: value)
    }

    /// `command` is the `jika` subcommand that asked for the approval.
    static func requester(_ command: String) -> CommandApprovalRequest.Row {
        .init(label: L("command.field.requester"), value: String(format: L("command.requester.cli"), command))
    }

    /// A command from an approved JIKA terminal runs without asking. Whoever can type in that terminal can
    /// already run anything as this user. Every other caller is asked each time.
    func approve(_ request: CommandApprovalRequest, terminal: UUID?) async throws -> Bool {
        if let terminal, terminals.isTrusted(terminal) { return true }
        return try await confirm(request)
    }

    private func confirmSend(source: String, size: Int64, destination: String, command: String, terminal: UUID?) async throws {
        let bytes = ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
        let rows: [CommandApprovalRequest.Row] = [
            Self.destination(destination),
            .init(label: L("command.field.file"), value: CommandApprovalRequest.display(source)),
            .init(label: L("command.field.size"), value: bytes),
            Self.requester(command)
        ]
        guard try await approve(CommandApprovalRequest(title: L("command.sendonce"), rows: rows), terminal: terminal) else {
            throw MCPFailure(L("command.declined"))
        }
    }

    static func components(_ path: String, allowRoot: Bool = false) throws -> [String] {
        if allowRoot && path.isEmpty { return [] }
        let parts = path.components(separatedBy: "/")
        guard parts.count <= 128, parts.allSatisfy(FileTransferSession.validComponent) else { throw MCPFailure("Invalid relative path.") }
        return parts
    }

    private static func wait(seconds: Int = 12, check: () throws -> Void, until ready: () throws -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(seconds)
        while true {
            try check()
            if try ready() { return }
            guard ContinuousClock.now < end else { throw MCPFailure("Timed out waiting for the peer.") }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    static func json(_ value: Any) throws -> [[String: Any]] {
        let bytes = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])
        return [["type":"text","text":String(decoding: bytes, as: UTF8.self)]]
    }

    private static func jpeg(_ image: CGImage) throws -> Data {
        let scale = min(1, 1600 / CGFloat(max(image.width, image.height)))
        let width = max(1, Int(CGFloat(image.width) * scale)), height = max(1, Int(CGFloat(image.height) * scale))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw MCPFailure("Failed to resize display image.")
        }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let data = NSMutableData()
        guard let resized = context.makeImage(),
              let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw MCPFailure("Failed to encode display image.")
        }
        CGImageDestinationAddImage(dest, resized, [kCGImageDestinationLossyCompressionQuality:0.85] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw MCPFailure("Failed to encode display image.") }
        return data as Data
    }
}
