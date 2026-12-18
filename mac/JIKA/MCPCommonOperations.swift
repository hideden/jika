import AppKit

/// Common MCP actions use the same workspace, exchanges and preferences as the main JIKA window.
@MainActor
final class MCPCommonOperations {
    enum Presentation {
        case pairing(UUID), host(GuestExchangeMethod), join(OutgoingGuest)
    }

    private let setup: SessionModel
    private let workspace: TerminalWorkspace
    private let reception: MacGuestReception
    private let guests: OutgoingGuests
    private let present: (Presentation) -> Void

    init(setup: SessionModel, workspace: TerminalWorkspace, reception: MacGuestReception,
         guests: OutgoingGuests, present: @escaping (Presentation) -> Void) {
        self.setup = setup
        self.workspace = workspace
        self.reception = reception
        self.guests = guests
        self.present = present
    }

    func perform(_ tool: MCPTool, _ args: [String: Any]) async throws -> [[String: Any]] {
        switch tool {
        case .pairingQR, .pairingCode, .joinPairing: return try await pairing(tool, code: args["code"] as? String)
        case .guestGet, .guestInput: return try await guestExchange(tool, args)
        case .powerGet, .powerSet: return try power(tool, args)
        case .localCreate, .localList, .localRead, .localInput, .localNotifications: return try await terminal(tool, args)
        default: throw MCPFailure("Unknown local operation.")
        }
    }

    private func terminal(_ tool: MCPTool, _ args: [String: Any]) async throws -> [[String: Any]] {
        if tool == .localCreate {
            guard let id = workspace.createLocalTerminalForPeer() else { throw MCPFailure("Unable to open another local shell.") }
            return try MacMCPService.json(["tab_id": id.uuidString])
        }
        let shells = workspace.activeLocalTerminals
        if tool == .localList {
            return try MacMCPService.json(shells.map {
                ["tab_id": $0.id.uuidString, "title": $0.title, "notifications_enabled": $0.notificationsEnabled] as [String: Any]
            })
        }
        guard let raw = args["tab_id"] as? String, let id = UUID(uuidString: raw),
              let shell = shells.first(where: { $0.id == id }) else { throw MCPFailure("Unknown local shell.") }
        if tool == .localNotifications {
            guard shell.canNotify, let enabled = args["enabled"] as? Bool else {
                throw MCPFailure("Invalid local terminal notification setting.")
            }
            shell.notificationsEnabled = enabled
            return try MacMCPService.json(["tab_id": id.uuidString, "notifications_enabled": enabled] as [String: Any])
        }
        if tool == .localRead {
            let bytes = try await shell.display.snapshot()
            guard workspace.activeLocalTerminals.contains(where: { $0 === shell }) else { throw MCPFailure("The local shell closed.") }
            return [["type":"text", "text":String(decoding: bytes.suffix(64000), as: UTF8.self)]]
        }
        guard let text = args["text"] as? String else { throw MCPFailure("Missing text.") }
        let data = Data((text + (args["submit"] as? Bool == true ? "\r" : "")).utf8)
        guard !data.isEmpty, data.count <= TerminalFrame.maxChunk else { throw MCPFailure("Invalid input size.") }
        shell.sendInput(data)
        guard shell.state == .active else { throw MCPFailure("The local shell closed.") }
        return try MacMCPService.json(["state":"queued"])
    }

    private func power(_ tool: MCPTool, _ args: [String: Any]) throws -> [[String: Any]] {
        typealias Prefs = MacScreenSharingPreferences
        let defaults = setup.cloudPreferences
        if tool == .powerSet {
            guard !args.isEmpty else { throw MCPFailure("Supply at least one sleep-prevention setting.") }
            let enabled = args["enabled"] as? Bool
            let mode = (args["mode"] as? String).flatMap(MacDisplayAwakeMode.init(rawValue:))
            let lid = args["keep_awake_with_lid_closed"] as? Bool
            if lid != nil {
                guard MacDisplayAwakeController.hasLid, lid == false || (enabled ?? defaults.bool(forKey: Prefs.displayAwakeEnabledKey)) else {
                    throw MCPFailure("Closed-lid prevention requires a Mac with a lid and sleep prevention enabled.")
                }
            }
            if let mode { Prefs.saveDisplayAwakeMode(mode, in: defaults) }
            if let lid { Prefs.setKeepAwakeWithLidClosed(lid, in: defaults) }
            if let enabled { Prefs.setDisplayAwakeEnabled(enabled, in: defaults) }
        }
        return try MacMCPService.json(["enabled":defaults.bool(forKey: Prefs.displayAwakeEnabledKey),
                                       "mode":Prefs.displayAwakeMode(in: defaults).rawValue,
                                       "has_lid":MacDisplayAwakeController.hasLid,
                                       "keep_awake_with_lid_closed":defaults.bool(forKey: Prefs.keepAwakeWithLidClosedKey)] as [String:Any])
    }

    private func pairing(_ tool: MCPTool, code: String?) async throws -> [[String: Any]] {
        guard setup.canSetUpPush else { throw MCPFailure("Pairing is busy or the push route is disabled.") }
        if setup.registrationDeadline.map({ $0 <= Date() }) == true { setup.cancelKeyRegistration() }
        let pending = !setup.registrationComplete && (setup.registrationCode != nil || setup.pushPairingQR != nil)
        if tool == .joinPairing {
            guard !pending, let code, !code.isEmpty else { throw MCPFailure("Finish the current pairing or enter a code.") }
            var attempt: UUID?
            defer {
                if Task.isCancelled, attempt == setup.registrationGeneration { setup.cancelKeyRegistration() }
            }
            let joined = await withTaskCancellationHandler {
                await setup.joinMacRegistrationCode(code) { id in
                    attempt = id
                    self.present(.pairing(id))
                }
            } onCancel: {
                Task { @MainActor [weak setup] in
                    if let setup, let attempt, attempt == setup.registrationGeneration { setup.cancelKeyRegistration() }
                }
            }
            guard joined else { throw MCPFailure(setup.registrationError ?? "Pairing did not complete.") }
            return try MacMCPService.json(["state":"paired"])
        }
        if !pending {
            if tool == .pairingQR { setup.issueMacRegistrationQR() } else { setup.issueMacRegistrationCode() }
        }
        guard let token = tool == .pairingQR ? setup.pushPairingQR : setup.registrationCode,
              let deadline = setup.registrationDeadline, deadline > Date() else {
            throw MCPFailure(setup.registrationError ?? "Another pairing method is in use or push registration is unavailable.")
        }
        // Existing invitations already have a UI owner.
        if !pending { present(.pairing(setup.registrationGeneration)) }
        return try invitation(token, qr: tool == .pairingQR ? .keyRegistration : nil, deadline: deadline)
    }

    private func invitation(_ token: String, qr: SignalQR.Kind?, deadline: Date, session: String? = nil) throws -> [[String: Any]] {
        var info = ["expires_at":ISO8601DateFormatter().string(from: deadline)]
        info["session_id"] = session
        guard let qr else {
            info["code"] = token
            return try MacMCPService.json(info)
        }
        if qr == .keyGuest { info["qr_payload"] = token }
        let frames = try SignalQR.frames(for: token, kind: qr)
        return try MacMCPService.json(info) + frames.map { frame in
            guard let image = SignalQRImage.make(frame: frame) else { throw MCPFailure("Invalid QR frame.") }
            let scale = max(1, Int(SignalQRDisplay.maximumSide) / image.width)
            let side = image.width * scale
            guard let bitmap = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                         space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else {
                throw MCPFailure("Unable to render the QR image.")
            }
            bitmap.interpolationQuality = .none
            bitmap.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            guard let scaled = bitmap.makeImage(),
                  let png = NSBitmapImageRep(cgImage: scaled).representation(using: .png, properties: [:]) else {
                throw MCPFailure("Unable to encode the QR image.")
            }
            return ["type":"image", "mimeType":"image/png", "data":png.base64EncodedString()]
        }
    }

    private func guestExchange(_ tool: MCPTool, _ args: [String: Any]) async throws -> [[String: Any]] {
        let kind = args["kind"] as? String
        let session = args["session_id"] as? String
        let value = args["value"] as? String
        let method: GuestExchangeMethod = kind == "code" ? .code : kind == "qr" ? .qr : .manual
        guard method.isEnabled(in: setup.cloudPreferences) else { throw GuestExchangeMethod.Disabled() }
        guard (kind == "answer") == (session != nil) else { throw MCPFailure("Supply session_id only for a manual answer.") }
        if tool == .guestGet {
            if kind == "offer" {
                let guest = try guests.open(.manual, stunURL: setup.configuredSTUN)
                present(.join(guest))
                if guest.phase == .idle {
                    try await startGuest(guest.model) { await guest.model.startManualOffer(stunURL: guest.stunURL) }
                }
                return try manualCode(guest.model, phase: .viewerOffer, session: guest.id.uuidString)
            }
            if kind == "answer" {
                guard let entry = reception.entries.first(where: { $0.exchangeID.uuidString == session && $0.method == .manual }) else {
                    throw MCPFailure("Unknown incoming manual guest session.")
                }
                return try manualCode(entry.model, phase: .hostAnswer, session: entry.exchangeID.uuidString)
            }
            let entry = try reception.open(method, stunURL: setup.configuredSTUN)
            if entry.model.phase == .idle {
                try entry.model.issueGuestKeyInvitation { try setup.makeGuestKeyInvite(guestCode: $0, method: method == .qr ? .qr : .code) }
            }
            guard entry.model.phase == .hostInvitation, let invite = entry.model.keyInvitation, invite.expires > Date() else {
                throw MCPFailure("The guest invitation is already in use or expired.")
            }
            present(.host(method))
            return try invitation(invite.qr, qr: method == .qr ? .keyGuest : nil, deadline: invite.expires, session: entry.exchangeID.uuidString)
        }
        guard let value, !value.isEmpty else { throw MCPFailure("Missing guest exchange value.") }
        if kind == "offer" {
            let entry = try reception.open(.manual, stunURL: setup.configuredSTUN)
            guard entry.model.phase == .idle else { throw MCPFailure("A manual guest exchange is already in progress.") }
            present(.host(.manual))
            try await startGuest(entry.model) { await entry.model.receiveManualOffer(value, stunURL: entry.stunURL) }
            guard entry.model.phase == .hostApproval else { throw MCPFailure(entry.model.errorMessage ?? "Invalid guest offer.") }
            return try MacMCPService.json(["session_id":entry.exchangeID.uuidString, "state":"awaiting_approval"])
        }
        if kind == "answer" {
            guard let guest = guests.sessions.first(where: { $0.id.uuidString == session && $0.method == .manual }),
                  guest.phase == .viewerOffer else { throw MCPFailure("Unknown or expired outgoing offer.") }
            guest.model.receiveManualAnswer(value)
            guard guest.phase == .viewerApproval else { throw MCPFailure(guest.model.errorMessage ?? "Invalid guest answer.") }
            present(.join(guest))
            return try MacMCPService.json(["session_id":guest.id.uuidString, "state":"awaiting_approval"])
        }
        let keyMethod: KeyRegistrationMethod = method == .code ? .code : .qr
        _ = try KeyExchangeBridge.readInvite(value.trimmingCharacters(in: .whitespacesAndNewlines), mode: .guest, method: keyMethod)
        let guest = try guests.open(method, stunURL: setup.configuredSTUN)
        guard guest.phase == .idle else { throw MCPFailure("A guest exchange is already in progress.") }
        present(.join(guest))
        try await startGuest(guest.model) {
            await guest.model.joinGuestKeyInvitation(value, source: .transferred, stunURL: guest.stunURL, method: keyMethod)
        }
        if let error = guest.model.errorMessage { throw MCPFailure(error) }
        guard guest.phase != .idle, guest.phase != .ended else { throw MCPFailure("The guest exchange ended.") }
        return try MacMCPService.json(["session_id":guest.id.uuidString, "state":String(describing: guest.phase)])
    }

    /// Stop only the new exchange owned by this call when its caller disconnects or loses permission.
    private func startGuest(_ model: GuestConnectionModel, operation: () async -> Void) async throws {
        let attempt = model.generation + 1
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            await operation()
            try Task.checkCancellation()
        } onCancel: {
            Task { @MainActor in
                if model.generation == attempt, model.phase != .connected { model.stop() }
            }
        }
    }

    private func manualCode(_ model: GuestConnectionModel, phase: GuestConnectionModel.Phase, session: String) throws -> [[String: Any]] {
        guard model.phase == phase, !model.outboundCode.isEmpty, let deadline = model.exchangeDeadline, deadline > Date() else {
            throw MCPFailure(model.errorMessage ?? "The manual guest code is not ready. Complete any comparison in JIKA.")
        }
        return try invitation(model.outboundCode, qr: nil, deadline: deadline, session: session)
    }
}
