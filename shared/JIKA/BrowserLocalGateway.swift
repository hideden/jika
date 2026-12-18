import Combine
import Foundation
import Network
import WebKit

/// Browser views on the same connection share the data store's authenticated proxy.
/// A forwarded localhost listener survives until its last tab releases it.
@MainActor
final class BrowserLocalGateway {
    private(set) var store: WKWebsiteDataStore
    private let registration: UUID?
    let trustChanged = PassthroughSubject<Void, Never>()
    private static let openGateways = NSMapTable<NSUUID, BrowserLocalGateway>.strongToWeakObjects()
    private let tunnel: BrowserTunnelSession
    private var username = UUID().uuidString
    private let password = UUID().uuidString
    private var proxyListener: BrowserLoopbackListener?
    private var proxyStartup: Task<Void, Error>?
    private var browsers: [UUID: (Error) -> Void] = [:]

    @MainActor
    private final class Forward {
        let grant: BrowserLoopbackGrant
        var tabs: Set<UUID> = []
        var startup: Task<Void, Error>?

        init(origin: BrowserLoopbackOrigin) {
            grant = BrowserLoopbackGrant(origin: origin)
        }
    }
    @MainActor
    private final class Binding {
        let listener: BrowserLoopbackListener
        let tls: BrowserLoopbackTLS?
        var grants: [BrowserLoopbackOrigin: BrowserLoopbackGrant] = [:]
        var startup: Task<Void, Error>?

        init(port: NWEndpoint.Port, secure: Bool) throws {
            tls = secure ? try BrowserLoopbackTLS() : nil
            listener = try BrowserLoopbackListener(host: nil, port: port, tls: tls)
        }

        func authorize(_ header: Data, reader: BrowserHTTPReader) throws -> (BrowserLoopbackGrant, BrowserForwardedRequest) {
            for grant in grants.values {
                if let request = grant.authenticatedRequest(header, reader: reader) { return (grant, request) }
            }
            throw URLError(.userAuthenticationRequired)
        }
    }
    private var bindings: [UInt16: Binding] = [:]
    private var forwards: [BrowserLoopbackOrigin: Forward] = [:]
    private var origins: [UUID: BrowserLoopbackOrigin] = [:]

    @MainActor
    private final class Client {
        let socket: BrowserSocket
        let binding: Binding?
        var grant: BrowserLoopbackGrant?
        var task: Task<Void, Never>?
        var stream: BrowserTunnelStream?

        init(_ connection: NWConnection, binding: Binding?) {
            socket = BrowserSocket(connection)
            self.binding = binding
        }

        func stop() {
            task?.cancel()
            socket.close()
            stream?.close()
        }
    }

    private var active: [UUID: Client] = [:]
    private var stopped = false

    private var authorityObserver: AnyCancellable?
    private(set) var authorities: BrowserAuthorities?

    private func observeAuthorities() {
        guard let scope = tunnel.tabStore, scope.registration == registration else { return }
        let registration = scope.registration
        let authorities = BrowserAuthorities(registration: registration, defaults: scope.defaults) { [weak self] in
            guard let self else { return false }
            return !stopped && tunnel.allowed && tunnel.browserDataStoreIdentifier == registration
        }
        self.authorities = authorities
        authorities.onTrustChange = { [weak self] enabled in
            guard let self, !stopped else { return }
            let profile = BrowserWebsiteStore.profile(for: scope, enabled: enabled)
            guard store.identifier != profile else { return }
            closeConnections()
            store = BrowserWebsiteStore.dataStore(for: profile)
            trustChanged.send()
        }
        authorityObserver = tunnel.$offeredAuthorities.sink { [weak authorities] in authorities?.update($0) }
    }

    private init(tunnel: BrowserTunnelSession, identifier: UUID?) {
        self.tunnel = tunnel
        registration = identifier
        store = BrowserWebsiteStore.dataStore(for: identifier)
        observeAuthorities()
    }

    static func shared(for tunnel: BrowserTunnelSession) -> BrowserLocalGateway {
        guard let identifier = tunnel.browserDataStoreIdentifier else {
            return BrowserLocalGateway(tunnel: tunnel, identifier: nil)
        }
        let key = identifier as NSUUID
        if let gateway = openGateways.object(forKey: key) {
            if gateway.tunnel === tunnel { return gateway }
            // A reconnect can replace a session before its browser window finishes closing.
            // Retire its views before pointing this store's proxy at the new connection.
            gateway.stop(error: URLError(.networkConnectionLost))
        }
        let gateway = BrowserLocalGateway(tunnel: tunnel, identifier: identifier)
        openGateways.setObject(gateway, forKey: key)
        return gateway
    }

    static func retire(_ identifier: UUID) {
        openGateways.object(forKey: identifier as NSUUID)?.stop(error: URLError(.userCancelledAuthentication))
    }

    func attach(_ browser: UUID, onFailure: @escaping (Error) -> Void) {
        browsers[browser] = onFailure
    }

    func detach(_ browser: UUID) {
        browsers.removeValue(forKey: browser)
        if browsers.isEmpty { stop() }
    }

    func clearWebsiteData(_ data: BrowserWebsiteData) async {
        if let scope = tunnel.tabStore, scope.registration == registration {
            for id in BrowserWebsiteStore.profiles(for: scope.registration, defaults: scope.defaults) {
                await data.clear(from: BrowserWebsiteStore.dataStore(for: id))
            }
        } else {
            await data.clear(from: store)
        }
        guard case .all = data else { return }
        // A reconnect may have installed a new gateway for this store during the erase.
        let current = registration.flatMap { Self.openGateways.object(forKey: $0 as NSUUID) } ?? self
        for grant in current.forwards.values.map(\.grant) { await grant.restoreCookie() }
    }

    func startProxy() async throws {
        guard !stopped else { throw CancellationError() }
        if let proxyStartup { return try await proxyStartup.value }
        let listener = try BrowserLoopbackListener(host: "127.0.0.1", port: .any)
        proxyListener = listener
        watch(listener)
        let startup = Task { [self] in
            do {
                try Task.checkCancellation()
                try await listener.start { [weak self] connection in
                    guard let self else { connection.cancel(); return }
                    self.accept(connection, binding: nil)
                }
                try Task.checkCancellation()
                guard let port = listener.port, port != .any else { throw URLError(.cannotConnectToHost) }
                let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: port)
                var proxy = ProxyConfiguration(socksv5Proxy: endpoint)
                proxy.applyCredential(username: username, password: password)
                proxy.allowFailover = false
                store.proxyConfigurations = [proxy]
            } catch {
                listener.close()
                if proxyListener === listener {
                    proxyListener = nil
                    proxyStartup = nil
                }
                throw error
            }
        }
        proxyStartup = startup
        try await startup.value
    }

    /// WebKit bypasses a data-store proxy for literal loopback. Bind exactly
    /// the user-selected origin and authenticate its HTTP requests separately.
    func prepareLoopback(_ origin: BrowserLoopbackOrigin?, for tab: UUID) async throws {
        guard !stopped else { throw CancellationError() }
        if origins[tab] != origin { releaseLoopback(for: tab) }
        guard let origin else { return }
        guard !origin.secure || tunnel.supportsSecureLoopback else { throw URLError(.unsupportedURL) }
        if let forward = forwards[origin] {
            forward.tabs.insert(tab)
            origins[tab] = origin
            try await forward.startup?.value
        } else {
            let forward = Forward(origin: origin)
            forwards[origin] = forward
            forward.tabs.insert(tab)
            origins[tab] = origin
            forward.startup = Task {
                try Task.checkCancellation()
                try await bind(forward.grant)
                try Task.checkCancellation()
                try await forward.grant.installCookie(in: store.httpCookieStore)
            }
            do {
                try await forward.startup?.value
            } catch {
                if forwards[origin] === forward { closeForward(forward) }
                throw error
            }
        }
        guard !stopped, origins[tab] == origin else { throw CancellationError() }
    }

    /// One loopback-interface listener covers both IP families. The request's
    /// Host and credential decide the precise origin to forward to the peer.
    private func bind(_ grant: BrowserLoopbackGrant) async throws {
        let port = grant.origin.port
        if let binding = bindings[port] {
            guard (binding.tls != nil) == grant.origin.secure else { throw NWError.posix(.EADDRINUSE) }
            binding.grants[grant.origin] = grant
            try await binding.startup?.value
            return
        }
        let binding = try Binding(port: NWEndpoint.Port(rawValue: port)!, secure: grant.origin.secure)
        bindings[port] = binding
        binding.grants[grant.origin] = grant
        watch(binding.listener)
        binding.startup = Task { [weak self, binding] in
            try Task.checkCancellation()
            try await binding.listener.start { [weak self, weak binding] connection in
                guard let self, let binding else { connection.cancel(); return }
                self.accept(connection, binding: binding)
            }
        }
        try await binding.startup?.value
    }

    func pinnedLoopbackCertificate(for origin: BrowserLoopbackOrigin) -> SecCertificate? {
        guard origin.secure, let binding = bindings[origin.port], binding.grants[origin] != nil else { return nil }
        return binding.tls?.certificate
    }

    private func watch(_ listener: BrowserLoopbackListener) {
        listener.onFailure = { [weak self] error in
            guard let self, !stopped else { return }
            stop(error: error)
        }
    }

    private func closeConnections() {
        username = UUID().uuidString
        for forward in Array(forwards.values) { closeForward(forward) }
        proxyStartup?.cancel()
        proxyStartup = nil
        proxyListener?.close()
        proxyListener = nil
        active.values.forEach { $0.stop() }
        active.removeAll()
    }

    private func stop(error: Error? = nil) {
        guard !stopped else { return }
        stopped = true
        if let identifier = registration { Self.openGateways.removeObject(forKey: identifier as NSUUID) }
        closeConnections()
        if let error {
            let notify = Array(browsers.values)
            browsers.removeAll()
            for browser in notify { browser(error) }
        }
    }

    func register(_ ticket: BrowserPortTicket, for origin: BrowserLoopbackOrigin) {
        guard origins[ticket.holder] == origin else { return }
        forwards[origin]?.grant.register(ticket)
    }

    func releaseLoopback(for tab: UUID) {
        guard let origin = origins.removeValue(forKey: tab), let forward = forwards[origin] else { return }
        forward.grant.revokeTickets(for: tab)
        forward.tabs.remove(tab)
        if forward.tabs.isEmpty { closeForward(forward) }
    }

    private func closeForward(_ forward: Forward) {
        forwards.removeValue(forKey: forward.grant.origin)
        for tab in forward.tabs { origins.removeValue(forKey: tab) }
        forward.startup?.cancel()
        forward.grant.retire()
        for client in active.values where client.grant === forward.grant { client.stop() }
        let origin = forward.grant.origin
        guard let binding = bindings[origin.port] else { return }
        binding.grants.removeValue(forKey: origin)
        guard binding.grants.isEmpty else { return }
        bindings.removeValue(forKey: origin.port)
        binding.startup?.cancel()
        binding.listener.close()
        for client in active.values where client.binding === binding { client.stop() }
    }

    private func accept(_ connection: NWConnection, binding: Binding?) {
        guard !stopped, active.count < 64 else { connection.cancel(); return }
        let id = UUID()
        let client = Client(connection, binding: binding)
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
                if let binding {
                    let reader = BrowserHTTPReader()
                    let header = try await reader.through(Data("\r\n\r\n".utf8), maximum: 64 * 1024, from: socket)
                    try Task.checkCancellation()
                    // Script messages and network requests travel through different WebKit
                    // processes. A synchronous XHR can reach the listener just before its ticket.
                    if let route = BrowserPortTicket.route(in: header) {
                        let deadline = ContinuousClock.now + .seconds(1)
                        while !binding.grants.values.contains(where: { $0.hasTicket(route.id) }), ContinuousClock.now < deadline {
                            try await Task.sleep(for: .milliseconds(10))
                        }
                    }
                    let (grant, request) = try binding.authorize(header, reader: reader)
                    client.grant = grant
                    timeout.cancel()
                    errorStatus = "502 Bad Gateway"
                    let stream = try await tunnel.open(host: grant.origin.host, port: grant.origin.port, secureLoopback: grant.origin.secure)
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
                if binding != nil && !Task.isCancelled && client.stream == nil {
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

    init(host: NWEndpoint.Host?, port: NWEndpoint.Port, tls: BrowserLoopbackTLS? = nil) throws {
        let params = tls?.listenerParameters() ?? NWParameters.tcp
        params.requiredInterfaceType = .loopback
        params.acceptLocalOnly = true
        params.allowLocalEndpointReuse = false
        if let host {
            params.requiredLocalEndpoint = .hostPort(host: host, port: port)
            listener = try NWListener(using: params)
        } else {
            listener = try NWListener(using: params, on: port)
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
