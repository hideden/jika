import Combine
import Darwin
import JIKACommandChannel
import Foundation

struct MCPFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

@MainActor
final class MCPClient {
    private let id: UUID
    private let socket: FileHandle
    private let writer = DispatchQueue(label: "JIKA.MCP.response")
    private let authorization = MCPAuthorization()
    private let service: MacMCPService
    private let disconnected: () -> Void
    private var calls: [String: Task<Void, Never>] = [:]
    private var callScopes: [String: (tool: MCPTool, registration: UUID?)] = [:]
    private var subscription: AnyCancellable?
    private var clientName = L("mcp.session.client")
    private var initialized = false
    private var closed = false

    init(id: UUID, fd: Int32, service: MacMCPService, disconnected: @escaping () -> Void) {
        self.id = id
        socket = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        self.service = service
        self.disconnected = disconnected
    }

    func start() {
        subscription = service.settings.changes.sink { [weak self] in self?.settingsChanged($0) }
        DispatchQueue.global().async { [weak self, socket] in
            var descriptor: Int32 = -1
            let mode = jika_receive_mode(socket.fileDescriptor, &descriptor)
            guard mode >= 0 else {
                DispatchQueue.main.async { self?.closeClient() }
                return
            }
            let file = descriptor >= 0 ? FileHandle(fileDescriptor: descriptor, closeOnDealloc: true) : nil
            var receivedCommand = false
            var pending = Data()
            var buffer = [UInt8](repeating: 0, count: 8192)
            readLoop: while true {
                let count = Darwin.read(socket.fileDescriptor, &buffer, buffer.count)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { break }
                pending.append(contentsOf: buffer.prefix(count))
                while let end = pending.firstIndex(of: 10) {
                    let line = pending.prefix(upTo: end)
                    guard line.count <= 64 * 1024 else { break readLoop }
                    if !line.isEmpty {
                        let data = Data(line)
                        if mode == JikaMCP {
                            DispatchQueue.main.sync { self?.receive(data) }
                        } else {
                            guard !receivedCommand else { break readLoop }
                            receivedCommand = true
                            DispatchQueue.main.sync {
                                guard let self else { return }
                                if mode == JikaList { self.send(["devices": self.service.sendDeviceList()]) }
                                else { self.receiveCommand(data, mode: mode, file: file) }
                            }
                        }
                    }
                    pending.removeSubrange(...end)
                }
                if pending.count > 64 * 1024 { break }
            }
            DispatchQueue.main.async { self?.closeClient() }
        }
    }

    func closeClient() {
        guard !closed else { return }
        closed = true
        authorization.revoke()
        subscription = nil
        for task in calls.values { task.cancel() }
        calls.removeAll()
        service.settings.removeSession(id)
        shutdown(socket.fileDescriptor, SHUT_RDWR)
        disconnected()
    }

    private func settingsChanged(_ change: MCPSettings.Change) {
        switch change {
        case .revokeSession(let target):
            guard id == target else { return }
            authorization.revoke()
            service.settings.removeSession(id)
            for key in callScopes.keys { calls[key]?.cancel() }
            return
        case .availability:
            if !service.settings.config.enabled {
                authorization.reset()
                service.settings.removeSession(id)
                for key in callScopes.keys { calls[key]?.cancel() }
            }
        default:
            for (key, scope) in callScopes where change.affects(scope.tool, registration: scope.registration) {
                calls[key]?.cancel()
            }
            cancelPendingApprovalIfIdle()
        }
        if initialized { send(["jsonrpc":"2.0", "method":"notifications/tools/list_changed"]) }
    }

    private func cancelPendingApprovalIfIdle() {
        if callScopes.keys.allSatisfy({ calls[$0]?.isCancelled != false }) {
            authorization.cancelPendingApproval()
        }
    }

    private func send(_ object: [String: Any]) {
        guard !closed, var bytes = try? JSONSerialization.data(withJSONObject: object) else { return }
        bytes.append(10)
        writer.async { [socket, bytes] in
            if !MCPSocket.writeAll(bytes, to: socket.fileDescriptor) { shutdown(socket.fileDescriptor, SHUT_RDWR) }
        }
    }

    private func receiveCommand(_ data: Data, mode: Int32, file: FileHandle?) {
        // The CLI waits for this reply, so its process ID stays its own while the parent chain is read.
        let terminal = MCPSocket.peerProcessID(socket.fileDescriptor).flatMap { service.terminals.terminal(running: $0) }
        calls["command"] = Task {
            defer { calls["command"] = nil }
            do {
                let request = try JSONDecoder().decode([String: String].self, from: data)
                if mode == JikaNotification {
                    send(["notification": try await service.notificationCommand(request, terminal: terminal)])
                } else if mode == JikaNotify {
                    send(["notified": try await service.notifyOnce(tab: request["tab"], message: request["message"],
                                                                  open: request["open"],
                                                                  target: request["target"], terminal: terminal)])
                } else if mode == JikaSend, let file {
                    send(["saved": try await service.sendOnce(file: file, target: request["target"], folder: request["folder"],
                                                              terminal: terminal)])
                } else if mode == JikaOpen, let file {
                    send(["opened": try await service.presentOnce(.file(file), target: request["target"], terminal: terminal)])
                } else if mode == JikaBrowser, let url = request["url"] {
                    send(["opened": try await service.presentOnce(.browser(url), target: request["target"], terminal: terminal)])
                } else { throw MCPFailure("Invalid command.") }
            } catch {
                send(["error": error.localizedDescription])
            }
        }
    }

    private func receive(_ data: Data) {
        let object = try? JSONSerialization.jsonObject(with: data)
        let request = object as? [String: Any]
        let id = request?["id"]
        func fail(_ code: Int, _ message: String) {
            send(["jsonrpc":"2.0", "id":id ?? NSNull(), "error":["code":code, "message":message]])
        }
        guard let request, request["jsonrpc"] as? String == "2.0", let method = request["method"] as? String else {
            fail(object == nil ? -32700 : -32600, "Invalid JSON-RPC request"); return
        }
        let params = request["params"] as? [String: Any] ?? [:]
        guard let id, id is String || id is NSNumber else {
            if method == "notifications/cancelled", let target = params["requestId"] {
                calls[Self.key(target)]?.cancel()
                cancelPendingApprovalIfIdle()
            }
            return
        }
        func reply(_ result: [String: Any]) { send(["jsonrpc":"2.0", "id":id, "result":result]) }
        if method == "initialize" {
            if !initialized, let client = params["clientInfo"] as? [String: Any], let name = client["name"] as? String {
                let displayName = CommandApprovalRequest.display(String(name.prefix(100))).trimmingCharacters(in: .whitespaces)
                if !displayName.isEmpty { clientName = displayName }
            }
            initialized = true
            let version = params["protocolVersion"] as? String ?? ""
            reply(["protocolVersion":["2024-11-05","2025-03-26","2025-06-18","2025-11-25"].contains(version) ? version : "2025-11-25",
                   "capabilities":["tools":["listChanged":true]], "serverInfo":["name":"JIKA", "version":JIKABrand.version],
                   "instructions":"The first permitted tool call needs local approval for this MCP session. Use list_peers to resolve a registered device. Use the explicit peer ID for each action. An incoming connection can receive presentation requests."])
            return
        }
        if method == "ping" { reply([:]); return }
        guard initialized else { fail(-32600, "Initialize first"); return }
        if method == "tools/list" { reply(["tools":service.tools]); return }
        guard method == "tools/call" else { fail(-32601, "Unknown method"); return }
        guard let name = params["name"] as? String, let tool = MCPTool(rawValue: name) else {
            fail(-32602, "Unknown tool"); return
        }
        let key = Self.key(id)
        guard calls[key] == nil, calls.count < 12 else { fail(-32600, "Duplicate request or too many calls"); return }
        let args = params["arguments"] as? [String: Any] ?? [:]
        guard (params["arguments"] == nil || params["arguments"] is [String: Any]), tool.accepts(args) else {
            fail(-32602, "Arguments do not match the tool schema"); return
        }
        let registration = (args["peer_id"] as? String).flatMap { service.connections.setup.mcpRegistration(for: $0) }
        callScopes[key] = (tool, registration)
        calls[key] = Task { [weak self] in
            guard let self else { return }
            defer { self.calls[key] = nil; self.callScopes[key] = nil }
            do {
                try Task.checkCancellation()
                let content = try await service.call(tool, args, session: authorization, clientName: clientName) { [service, id = self.id, clientName, socket] in
                    service.settings.addSession(id, clientName: clientName, processID: MCPSocket.peerProcessID(socket.fileDescriptor))
                }
                reply(["content":content])
            } catch {
                reply(["isError":true, "content":[["type":"text","text":error.localizedDescription]]])
            }
        }
    }

    private static func key(_ id: Any) -> String {
        if let string = id as? String { return "s:" + string }
        return "n:" + String(describing: id)
    }
}
