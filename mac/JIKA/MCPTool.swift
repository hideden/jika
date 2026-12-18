import Foundation

enum MCPTool: String, CaseIterable {
    case peers = "list_peers", connect = "connect_peer", list = "list_files", upload = "upload_file"
    case screen = "screen_snapshot", click = "screen_click", key = "screen_key", text = "screen_text"
    case terminals = "list_terminals", newTerminal = "create_terminal", read = "read_terminal", input = "write_terminal"
    case presentURL = "show_browser", presentFile = "show_file", status = "presentation_status"

    case pairingQR = "get_pairing_qr", pairingCode = "get_invitation_code", joinPairing = "enter_invitation_code"
    case guestGet = "get_guest_exchange", guestInput = "enter_guest_exchange"
    case localCreate = "create_local_terminal", localList = "list_local_terminals"
    case localRead = "read_local_terminal", localInput = "write_local_terminal"
    case localNotifications = "set_local_terminal_notifications"
    case peerNotifications = "set_peer_notifications"
    case notify = "send_notification"
    case powerGet = "get_sleep_prevention", powerSet = "set_sleep_prevention"

    var common: MCPCommonAccess? {
        switch self {
        case .peers: .peers
        case .connect: .connect
        case .pairingQR: .pairingQR
        case .pairingCode: .pairingCode
        case .joinPairing: .joinPairing
        case .guestGet: .guestGet
        case .guestInput: .guestInput
        case .localCreate: .localCreate
        case .localList, .localRead: .localRead
        case .localInput: .localInput
        case .localNotifications: .localNotifications
        case .peerNotifications: .peerNotifications
        case .notify: .notify
        case .powerGet, .powerSet: .power
        default: nil
        }
    }

    var viewerRequest: Bool {
        self == .presentURL || self == .presentFile || self == .status
    }

    var permission: MCPAccess? {
        switch self {
        case .list: .fileList
        case .upload: .upload
        case .screen: .screenView
        case .click: .pointer
        case .key, .text: .keyboard
        case .terminals, .read: .terminalView
        case .newTerminal, .input: .terminalInput
        default: nil
        }
    }

    func permitted(_ grants: Set<MCPAccess>) -> Bool {
        switch self {
        case .click, .key, .text: return grants.contains(.screenView) && grants.contains(permission!)
        case .newTerminal, .input: return grants.contains(.terminalView) && grants.contains(.terminalInput)
        default: return permission.map(grants.contains) ?? false
        }
    }

    var description: String {
        switch self {
        case .peers: "List paired devices, IDs, connection directions, allowed tools, notifications_enabled, notification_delivery (push, live, waiting, blocked, off or unavailable) notification_preview_registered (active iPhone push with a preview key), and notification_actions (non-terminal tap targets supported)."
        case .connect: "Request a connection to a registered Mac."
        case .pairingQR: "Get a time-limited pairing QR for this Mac as ordered PNG frames. A recipient can pair using this invitation."
        case .pairingCode: "Get a time-limited pairing invitation code for this Mac."
        case .joinPairing: "Enter another Mac’s pairing invitation code. Complete fingerprint verification in JIKA."
        case .guestGet: "Get a guest invitation (qr or code), create or retrieve a manual offer, or retrieve a locally approved answer with its session_id."
        case .guestInput: "Enter a guest invitation (qr payload or code), a manual offer, or a manual answer for its session_id. Complete approvals in JIKA."
        case .localCreate: "Open a local JIKA shell on this Mac and return its tab_id."
        case .localList: "List active local JIKA shells, their tab IDs and notifications_enabled (per-tab bell)."
        case .localNotifications: "Set the automatic notification bell for one local JIKA tab. Does not change recipients."
        case .peerNotifications: "Set whether this Mac sends notifications to one Access Permissions device. This does not grant access to tools or enable notifications on the receiving device."
        case .notify: "Send one notification to an enabled peer ID. Optional message is one line up to 320 UTF-8 bytes. On tap open home (default), screen, files, or an HTTP(S) URL in the JIKA browser on this Mac. To open an existing local shell, supply tab_id with open omitted or set to terminal. No shell is created or written to. Queued does not mean delivered."
        case .localRead: "Read the snapshot of a local JIKA shell by tab_id."
        case .localInput: "Send text to a local JIKA shell by tab_id. Set submit to append Return."
        case .powerGet: "Get JIKA sleep-prevention preferences on this Mac."
        case .powerSet: "Change JIKA sleep-prevention preferences. Supply at least one field."
        case .list: "List remote shared roots, or entries in a relative directory when a folder ID is supplied."
        case .upload: "Upload a regular file from the configured local export folder into a writable remote shared folder. Supply relative source and destination paths. Existing files are preserved."
        case .screen: "Get a current image of the shared remote display and a screen reference. Click coordinates are normalized from top left (0 to 1)."
        case .click: "Send one click to the remote display identified by a recent snapshot."
        case .key: "Send one key, for example returnKey, escape, tab or a, with optional modifiers command, shift, option, control."
        case .text: "Type plain text into the remote display identified by a recent snapshot."
        case .terminals: "List the remote Mac's accessible terminal tabs and their IDs."
        case .newTerminal: "Create a new remote shell and return its tab ID."
        case .read: "Read the current terminal snapshot (including terminal escape sequences) for an explicit tab ID."
        case .input: "Send text to an explicit remote terminal tab. Use submit=true to append Return. Read the terminal afterwards to inspect output."
        case .presentURL: "Ask an incoming connected JIKA viewer to open an HTTP(S) URL in its own JIKA browser via this Mac. Returns a request ID."
        case .presentFile: "Ask an incoming viewer to preview an image or file from a folder this Mac already shares with it. Supply the absolute local file path. Returns a request ID."
        case .status: "Check whether the viewer opened or declined a presentation request in this connection."
        }
    }

    func accepts(_ arguments: [String: Any]) -> Bool {
        let (fields, required) = parameters
        guard required.allSatisfy({ arguments[$0] != nil }) else { return false }
        return arguments.allSatisfy { name, value in
            switch fields[name]?["type"] as? String {
            case "string":
                guard let string = value as? String else { return false }
                return (fields[name]?["enum"] as? [String])?.contains(string) ?? true
            case "array": return value is [String]
            case "boolean": return (value as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() } == true
            case "number":
                guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return false }
                return (0...1).contains(number.doubleValue)
            default: return false
            }
        }
    }

    private var parameters: ([String: [String: Any]], [String]) {
        var fields: [String: [String: Any]] = [:]
        var required: [String] = []
        func add(_ name: String, _ type: String = "string", optional: Bool = false) {
            fields[name] = ["type":type]
            if !optional { required.append(name) }
        }
        if common == nil || self == .connect { add("peer_id") }
        switch self {
        case .list: add("folder_id", optional: true); add("path", optional: true)
        case .upload: add("folder_id"); add("source"); add("path")
        case .click:
            add("screen_id")
            for axis in ["x", "y"] {
                add(axis, "number")
                fields[axis] = ["type":"number", "minimum":0, "maximum":1]
            }
        case .key:
            add("screen_id"); add("key"); add("modifiers", "array", optional: true)
            fields["modifiers"]?["items"] = ["type":"string"]
        case .text: add("screen_id"); add("text")
        case .read, .localRead: add("tab_id")
        case .input, .localInput: add("tab_id"); add("text"); add("submit", "boolean", optional: true)
        case .joinPairing: add("code")
        case .guestGet, .guestInput:
            add("kind")
            fields["kind"]?["enum"] = ["qr", "code", "offer", "answer"]
            add("session_id", optional: true)
            if self == .guestInput { add("value") }
        case .localNotifications: add("tab_id"); add("enabled", "boolean")
        case .peerNotifications: add("peer_id"); add("enabled", "boolean")
        case .notify:
            add("peer_id"); add("message", optional: true); add("open", optional: true); add("tab_id", optional: true)
            fields["open"]?["description"] = "home, terminal, screen, files, or a complete HTTP(S) URL. localhost means the sending Mac."
            fields["tab_id"]?["description"] = "An existing local JIKA terminal tab ID. Only for terminal notifications."
        case .powerSet:
            add("enabled", "boolean", optional: true)
            add("mode", optional: true)
            fields["mode"]?["enum"] = MacDisplayAwakeMode.allCases.map(\.rawValue)
            add("keep_awake_with_lid_closed", "boolean", optional: true)
        case .presentURL: add("url")
        case .presentFile: add("path")
        case .status: add("request_id")
        default: break
        }
        return (fields, required)
    }

    var schema: [String: Any] {
        let (fields, required) = parameters
        return ["name":rawValue, "description":description,
                "inputSchema":["type":"object","properties":fields,"required":required,"additionalProperties":false],
                "annotations":["readOnlyHint":[Self.peers, .localRead, .localList, .powerGet, .list, .read, .terminals, .status, .screen].contains(self)]]
    }
}
