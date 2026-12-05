import AppKit
import ImageIO
import UniformTypeIdentifiers

@MainActor
final class MacMCPService {
    let settings: MCPSettings
    let local: MCPCommonOperations?
    let connections: OutgoingConnections
    let confirm: @MainActor (CommandApprovalRequest) async throws -> Bool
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
         confirm: @escaping @MainActor (CommandApprovalRequest) async throws -> Bool = { try await CommandApprovalPanel.shared.ask($0) }) {
        self.local = local
        self.confirm = confirm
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
                let details = String(format: L("mcp.session.client.label"), clientName) + "\n\n" + L("mcp.session.approve.details")
                return try await confirm(CommandApprovalRequest(title: L("mcp.session.approve"), details: details))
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
            guard tool == .peers || local != nil else { throw MCPFailure("The local JIKA workspace is unavailable.") }
            try await authorize()
            try check()
            if tool == .peers { return try listPeers() }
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
            return ["paired_mac":destinations.contains(peer.id),
                    "state": connected || host != nil ? "connected" : connecting ? "connecting" : "disconnected",
                    "upload_roots":roots, "peer_id":peer.id, "name":peer.name, "incoming":host != nil,
                    "outgoing":connected, "viewer_presentation_supported":viewer,
                    "enabled_tools":MCPTool.allCases.filter { tool in
                        if tool == .connect { return destinations.contains(peer.id) && settings.config.common.contains(.connect) }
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

    func sendOnce(file: FileHandle, target: String, folder: String?) async throws -> String {
        let matches = peers.filter { $0.id == target }
        let candidates = matches.isEmpty ? peers.filter { $0.name.localizedCaseInsensitiveCompare(target) == .orderedSame } : matches
        guard candidates.count == 1, let peer = candidates.first else {
            throw MCPFailure("Choose one paired Mac by exact name or full peer ID.")
        }
        var info = stat()
        var bytes = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fstat(file.fileDescriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              fcntl(file.fileDescriptor, F_GETPATH, &bytes) == 0 else { throw MCPFailure("Choose a regular file.") }
        let source = String(cString: bytes)
        let name = URL(fileURLWithPath: source).lastPathComponent
        guard FileTransferSession.validComponent(name) else { throw MCPFailure("Invalid file name.") }
        let label = CommandApprovalRequest.display(peer.label)
        func checkPairing() throws {
            try Task.checkCancellation()
            guard connections.setup.mcpRegistration(for: peer.id) == peer.registration else { throw MCPFailure(L("command.revoked")) }
        }
        try checkPairing()
        if outgoing(peer.id) == nil {
            guard try await confirm(CommandApprovalRequest(title: L("command.connect"), details: label)) else {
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
        let size = ByteCountFormatter.string(fromByteCount: info.st_size, countStyle: .file)
        let details = CommandApprovalRequest.display(source) + " (" + size + ")\n→ " + destination
        guard try await confirm(CommandApprovalRequest(title: L("command.sendonce"), details: details)) else {
            throw MCPFailure(L("command.declined"))
        }
        try checkConnection()
        guard model.files.hasFolder(root.grant) else { throw MCPFailure("The shared folder changed.") }
        try await model.files.upload(file, to: [name], folder: root.grant)
        return destination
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
