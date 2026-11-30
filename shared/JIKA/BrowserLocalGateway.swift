import Foundation
import Network
import WebKit

/// All listeners are restricted to a numeric loopback interface. Each WebView
/// has its own credentials, connection cap and listeners, removed on dismissal.
@MainActor
final class BrowserLocalGateway {
    private let tunnel: BrowserTunnelSession
    private let username = UUID().uuidString
    private let password = UUID().uuidString
    private var proxyListener: BrowserLoopbackListener?
    private var localListener: BrowserLoopbackListener?
    private var localReady = false
    var onFailure: ((Error) -> Void)?
    private var grant: BrowserLoopbackGrant?
    @MainActor
    private final class Client {
        let socket: BrowserSocket
        let loopback: Bool
        var task: Task<Void, Never>?
        var stream: BrowserTunnelStream?

        init(_ connection: NWConnection, loopback: Bool) {
            socket = BrowserSocket(connection)
            self.loopback = loopback
        }

        func stop() {
            task?.cancel()
            socket.close()
            stream?.close()
        }
    }

    private var active: [UUID: Client] = [:]
    private var stopped = false

    init(tunnel: BrowserTunnelSession) {
        self.tunnel = tunnel
    }

    func startProxy() async throws -> ProxyConfiguration {
        guard !stopped else { throw CancellationError() }
        if proxyListener == nil {
            let listener = try BrowserLoopbackListener(host: "127.0.0.1", port: .any)
            proxyListener = listener
            watch(listener)
            do {
                try await listener.start { [weak self] connection in
                    guard let self else { connection.cancel(); return }
                    self.accept(connection, grant: nil)
                }
            } catch {
                listener.close()
                proxyListener = nil
                throw error
            }
        }
        guard let port = proxyListener?.port, port != .any else { throw URLError(.cannotConnectToHost) }
        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: port)
        var proxy = ProxyConfiguration(socksv5Proxy: endpoint)
        proxy.applyCredential(username: username, password: password)
        proxy.allowFailover = false
        return proxy
    }

    /// WebKit bypasses a data-store proxy for literal loopback. Bind exactly
    /// the user-selected origin and authenticate its HTTP requests separately.
    func prepareLoopback(for url: URL, cookieStore: WKHTTPCookieStore) async throws {
        guard !stopped else { throw CancellationError() }
        let origin = try BrowserLoopbackOrigin(url)
        if grant?.origin == origin {
            guard origin == nil || localReady else { throw URLError(.resourceUnavailable) }
            return
        }
        closeLoopback()
        guard let origin else { return }

        let grant = BrowserLoopbackGrant(origin: origin)
        self.grant = grant
        do {
            let host: NWEndpoint.Host? = origin.host == "localhost" ? nil : NWEndpoint.Host(origin.host)
            let listener = try BrowserLoopbackListener(host: host, port: NWEndpoint.Port(rawValue: origin.port)!)
            localListener = listener
            watch(listener)
            try await listener.start { [weak self] connection in
                guard let self, self.grant === grant else { connection.cancel(); return }
                self.accept(connection, grant: grant)
            }
            guard !stopped, self.grant === grant else { throw CancellationError() }
            try await grant.installCookie(in: cookieStore)
            guard !stopped, self.grant === grant else { throw CancellationError() }
            localReady = true
        } catch {
            if self.grant === grant { closeLoopback() }
            throw error
        }
    }

    private func watch(_ listener: BrowserLoopbackListener) {
        listener.onFailure = { [weak self] error in
            guard let self, !stopped else { return }
            stop()
            onFailure?(error)
        }
    }

    func stop() {
        stopped = true
        closeLoopback()
        proxyListener?.close()
        proxyListener = nil
        active.values.forEach { $0.stop() }
        active.removeAll()
    }

    private func closeLoopback() {
        grant?.retire()
        grant = nil
        localReady = false
        localListener?.close()
        localListener = nil
        for client in active.values where client.loopback { client.stop() }
    }

    private func accept(_ connection: NWConnection, grant: BrowserLoopbackGrant?) {
        guard !stopped, active.count < 64 else { connection.cancel(); return }
        let id = UUID()
        let client = Client(connection, loopback: grant != nil)
        active[id] = client
        let socket = client.socket
        client.task = Task { [weak self] in
            guard let self else { socket.close(); return }
            defer {
                client.stream?.close()
                client.task = nil
                active.removeValue(forKey: id)
                socket.close()
            }
            // An uncredentialed local process cannot hold a handshake slot indefinitely.
            let timeout = Task {
                try await Task.sleep(for: .seconds(10))
                socket.close()
            }
            defer { timeout.cancel() }
            var errorStatus = "403 Forbidden"
            do {
                try await socket.start()
                if let grant {
                    let request = try await grant.readRequest(from: socket)
                    try Task.checkCancellation()
                    timeout.cancel()
                    errorStatus = "502 Bad Gateway"
                    let stream = try await tunnel.open(host: grant.origin.host, port: grant.origin.port)
                    client.stream = stream
                    try Task.checkCancellation()
                    try await stream.write(request.headers)
                    await BrowserSocketBridge.run(socket, stream, finishAfterUpload: request.isWebSocket) {
                        try await request.sendBody(from: socket, to: stream)
                    }
                } else {
                    let target = try await BrowserSOCKS.target(socket, username: username, password: password)
                    try Task.checkCancellation()
                    timeout.cancel()
                    let stream: BrowserTunnelStream
                    do {
                        stream = try await tunnel.open(host: target.0, port: target.1)
                    } catch {
                        try? await BrowserSOCKS.reply(socket, status: 5)
                        throw error
                    }
                    client.stream = stream
                    try Task.checkCancellation()
                    try await BrowserSOCKS.reply(socket, status: 0)
                    await BrowserSocketBridge.run(socket, stream)
                }
            } catch {
                // The client sees a failed SOCKS connection or an HTTP failure.
                if grant != nil && !Task.isCancelled && client.stream == nil {
                    let message = "HTTP/1.1 " + errorStatus + "\r\nConnection: close\r\nContent-Type: text/plain\r\nContent-Length: " +
                        String(errorStatus.utf8.count) + "\r\n\r\n" + errorStatus
                    try? await socket.write(Data(message.utf8))
                }
            }
        }
    }
}

@MainActor
private final class BrowserLoopbackListener {
    private let listener: NWListener
    var onFailure: ((Error) -> Void)?
    private var ready = false
    private var startup: CheckedContinuation<Void, Error>?
    var port: NWEndpoint.Port? { listener.port }

    init(host: NWEndpoint.Host?, port: NWEndpoint.Port) throws {
        let params = NWParameters.tcp
        params.requiredInterfaceType = .loopback
        params.acceptLocalOnly = true
        if let host { params.requiredLocalEndpoint = .hostPort(host: host, port: port) }
        params.allowLocalEndpointReuse = false
        if host == nil {
            listener = try NWListener(using: params, on: port)
        } else {
            listener = try NWListener(using: params)
        }
    }

    func start(accept: @escaping @MainActor (NWConnection) -> Void) async throws {
        try await withCheckedThrowingContinuation { continuation in
            startup = continuation
            listener.newConnectionHandler = { connection in
                MainActor.assumeIsolated { accept(connection) }
            }
            listener.stateUpdateHandler = { [weak self] state in
                MainActor.assumeIsolated {
                    switch state {
                    case .ready:
                        self?.ready = true
                        self?.finish(.success(()))
                    case .failed(let error), .waiting(let error):
                        if self?.ready == true { self?.onFailure?(error) }
                        self?.finish(.failure(error))
                    case .cancelled:
                        if self?.ready == true { self?.onFailure?(URLError(.networkConnectionLost)) }
                        self?.finish(.failure(CancellationError()))
                    default: break
                    }
                }
            }
            listener.start(queue: .main)
        }
    }

    private func finish(_ result: Result<Void, Error>) {
        let continuation = startup
        startup = nil
        continuation?.resume(with: result)
    }

    func close() {
        onFailure = nil
        listener.cancel()
        finish(.failure(CancellationError()))
    }
}

/// Only RFC 1929 authenticated TCP CONNECT is offered. Domain names are sent
/// through the tunnel and resolved on the host Mac.
@MainActor
private enum BrowserSOCKS {
    static func target(_ socket: BrowserSocket, username: String, password: String) async throws -> (String, UInt16) {
        let greeting = try await bytes(2, socket)
        guard greeting[0] == 5, greeting[1] > 0, try await bytes(Int(greeting[1]), socket).contains(2) else {
            try await socket.write(Data([5, 255]))
            throw URLError(.userAuthenticationRequired)
        }
        try await socket.write(Data([5, 2]))
        let auth = try await bytes(2, socket)
        guard auth[0] == 1 else { throw URLError(.userAuthenticationRequired) }
        let user = try await bytes(Int(auth[1]), socket)
        let length = try await bytes(1, socket)[0]
        let pass = try await bytes(Int(length), socket)
        let allowed = user == Data(username.utf8) && pass == Data(password.utf8)
        try await socket.write(Data([1, allowed ? 0 : 1]))
        guard allowed else { throw URLError(.userAuthenticationRequired) }

        let command = try await bytes(4, socket)
        guard command[0] == 5, command[1] == 1, command[2] == 0 else {
            try await reply(socket, status: 7)
            throw URLError(.unsupportedURL)
        }
        let host: String?
        switch command[3] {
        case 1: host = IPv4Address(try await bytes(4, socket))?.debugDescription
        case 3:
            let count = try await bytes(1, socket)[0]
            host = String(data: try await bytes(Int(count), socket), encoding: .utf8)
        case 4: host = IPv6Address(try await bytes(16, socket))?.debugDescription
        default:
            try await reply(socket, status: 8)
            throw URLError(.badURL)
        }
        let portBytes = try await bytes(2, socket)
        let port = UInt16(portBytes[0]) << 8 | UInt16(portBytes[1])
        guard let host, !host.isEmpty, port > 0 else { throw URLError(.badURL) }
        return (host, port)
    }

    static func reply(_ socket: BrowserSocket, status: UInt8) async throws {
        try await socket.write(Data([5, status, 0, 1, 0, 0, 0, 0, 0, 0]))
    }

    private static func bytes(_ count: Int, _ socket: BrowserSocket) async throws -> Data {
        var data = Data()
        while data.count < count {
            guard let next = try await socket.read(maximum: count - data.count) else { throw URLError(.networkConnectionLost) }
            data.append(next)
        }
        return data
    }
}
