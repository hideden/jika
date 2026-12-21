import CryptoKit
import Foundation

// JIKA Exchange Server transport. Endpoints verify the enrollment or session envelope.
// Create fresh routing keys per service and pair. Do not export the JIKA device keys.
@MainActor
final class SignalSocket {
    enum Failure: Error { case endpoint, frame, expired, denied, offline, limited, replaced }
    struct Incoming: Decodable {
        let op: String
        let nonce: String?
        let id: String?
        let key: String?
        let signal: String?
        let trickle: Bool?
    }

    /// A relay never sees the plaintext. One inbox per random exchange ID, even
    /// when several offers share a listening socket. The app verifies every item.
    @MainActor
    final class ICE {
        typealias Handler = @MainActor (ICE) async throws -> Void
        var run: Handler?
        private let socket: SignalSocket
        private let id: String
        let incoming: AsyncThrowingStream<String, Error>
        private let input: AsyncThrowingStream<String, Error>.Continuation
        private var sent = 0, received = 0, bytesOut = 0, bytesIn = 0
        private(set) var closed = false

        init(socket: SignalSocket, id: String) {
            self.socket = socket
            self.id = id
            (incoming, input) = AsyncThrowingStream.makeStream(bufferingPolicy: .bufferingOldest(16))
        }

        func send(_ signal: String) async throws {
            try Task.checkCancellation()
            guard !closed, signal.hasPrefix("PLI1."), signal.utf8.count <= 8192,
                  sent < 16, bytesOut + signal.utf8.count <= 65536 else { throw Failure.frame }
            sent += 1
            bytesOut += signal.utf8.count
            try await socket.send(["op": "ice", "id": id, "signal": signal])
        }

        func deliver(_ frame: Incoming) {
            guard !closed else { return }
            guard frame.op == "ice", frame.id == id, let signal = frame.signal,
                  signal.hasPrefix("PLI1."), signal.utf8.count <= 8192,
                  received < 16, bytesIn + signal.utf8.count <= 65536 else { finish(Failure.frame); return }
            received += 1
            bytesIn += signal.utf8.count
            input.yield(signal)
        }

        func finish(_ error: Error? = nil) {
            guard !closed else { return }
            closed = true
            input.finish(throwing: error)
            run = nil
        }
    }

    struct LegacyRequired: Error {}

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private let endpoint: URL
    private let room: String
    private let session: URLSession
    private let socket: URLSessionWebSocketTask
    private(set) var challenge: String?
    private var canTrickle = false
    private var consumed = false
    private var requestedTrickle = false
    private var closed = false
    private var remoteCode: Int?
    private var pendingPing: Ping?
    var httpStatus: Int? { (socket.response as? HTTPURLResponse)?.statusCode }
    var closeCode: Int { remoteCode ?? socket.closeCode.rawValue }

    init(endpoint: URL, room: String, pass: String? = nil, invite: String? = nil) throws {
        let local: Bool
        #if DEBUG
        local = endpoint.scheme == "ws" && endpoint.host == "127.0.0.1"
        #else
        local = false
        #endif
        guard endpoint.scheme == "wss" || local,
              let host = endpoint.host, !host.isEmpty, endpoint.user == nil, endpoint.password == nil,
              endpoint.query == nil, endpoint.fragment == nil, endpoint.path == "/v1/signal",
              endpoint.absoluteString.hasSuffix("/v1/signal"), endpoint.port != 443,
              Self.isKey(room) else { throw Failure.endpoint }
        self.endpoint = endpoint
        self.room = room
        if let pass {
            guard pass.utf8.count == 97, pass.range(of: #"^[0-9]{10}\.[A-Za-z0-9_-]{86}$"#,
                  options: .regularExpression) != nil else { throw Failure.frame }
        }
        if let invite {
            guard invite.utf8.count == 86,
                  invite.range(of: #"^[A-Za-z0-9_-]{86}$"#, options: .regularExpression) != nil
            else { throw Failure.frame }
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 15
        session = URLSession(configuration: configuration, delegate: NoRedirect(), delegateQueue: nil)
        var request = URLRequest(url: endpoint)
        request.setValue(room, forHTTPHeaderField: "X-JIKA-Room")
        request.setValue("1", forHTTPHeaderField: "X-JIKA-Trickle")
        request.setValue(pass, forHTTPHeaderField: "X-JIKA-Pass")
        request.setValue(invite, forHTTPHeaderField: "X-JIKA-Invite")
        socket = session.webSocketTask(with: request)
        socket.maximumMessageSize = 17 * 1024
        socket.resume()
    }

    static func encode(_ value: Data) -> String {
        value.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    static func isKey(_ value: String) -> Bool {
        let base64 = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        guard value.utf8.count == 43, let bytes = Data(base64Encoded: base64 + "=") else { return false }
        return bytes.count == 32 && encode(bytes) == value
    }

    private func send(_ object: [String: Any]) async throws {
        let bytes = try JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])
        guard bytes.count <= 17 * 1024 else { throw Failure.frame }
        try await socket.send(.string(String(decoding: bytes, as: UTF8.self)))
    }

    private func receive() async throws -> Incoming {
        let message: URLSessionWebSocketTask.Message
        do {
            message = try await socket.receive()
        } catch {
            switch closeCode {
            case 4000: throw Failure.frame
            case 4003: throw Failure.denied
            case 4004: throw Failure.offline
            case 4008: throw Failure.expired
            case 4009: throw Failure.replaced
            case 4029: throw Failure.limited
            default: break
            }
            switch httpStatus {
            case 400, 401, 403, 404, 426: throw Failure.denied
            case 429: throw Failure.limited
            default: throw error
            }
        }
        guard case .string(let text) = message else { throw Failure.frame }
        let frame = try JSONDecoder().decode(Incoming.self, from: Data(text.utf8))
        if frame.op == "expired" { throw Failure.expired }
        return frame
    }

    // May be awaited while WebKit prepares the local description. An old
    // server ignores the header and issues the original challenge.
    func negotiate() async throws -> Bool {
        if challenge != nil { return canTrickle }
        let hello = try await receive()
        guard challenge == nil, hello.op == "challenge", let nonce = hello.nonce,
              Self.isKey(nonce), socket.currentRequest?.url == endpoint else { throw Failure.frame }
        challenge = nonce
        canTrickle = hello.trickle == true
        return canTrickle
    }

    private func signature(_ key: Curve25519.Signing.PrivateKey, _ fields: [String],
                           trickle: Bool) throws -> String {
        guard !consumed, let nonce = challenge, !trickle || canTrickle else { throw Failure.frame }
        consumed = true
        requestedTrickle = trickle
        let lines = ["jika.signal.v1", endpoint.absoluteString, room, nonce] + fields + (trickle ? ["trickle"] : [])
        return try Self.encode(key.signature(for: Data(lines.joined(separator: "\n").utf8)))
    }

    func listen(key: Curve25519.Signing.PrivateKey, peers: [String], trickle: Bool = false) async throws {
        guard Self.encode(key.publicKey.rawRepresentation) == room, peers.count <= 64,
              Set(peers).count == peers.count, !peers.contains(room), peers.allSatisfy(Self.isKey)
        else { throw Failure.frame }
        let enabled = try await negotiate() && trickle
        let proof = try signature(key, ["listen", peers.joined(separator: ",")], trickle: enabled)
        var frame: [String: Any] = ["op": "listen", "peers": peers, "signature": proof]
        if enabled { frame["trickle"] = true }
        try await send(frame)
        guard try await receive().op == "ready" else { throw Failure.frame }
    }

    func nextHostFrame() async throws -> Incoming {
        let frame = try await receive()
        guard let id = frame.id, Self.isKey(id) else { throw Failure.frame }
        if requestedTrickle && (frame.op == "ice" || frame.op == "closed") { return frame }
        guard frame.op == "offer", let key = frame.key, Self.isKey(key),
              frame.trickle != true || requestedTrickle,
              let signal = frame.signal, Self.isSignal(signal) else { throw Failure.frame }
        return frame
    }

    func nextOffer() async throws -> (id: String, key: String, signal: String) {
        let frame = try await receive()
        guard frame.op == "offer", let id = frame.id, Self.isKey(id),
              let key = frame.key, Self.isKey(key), let signal = frame.signal,
              Self.isSignal(signal) else { throw Failure.frame }
        return (id, key, signal)
    }

    // Only call after PairingIdentity.readOffer(from:) verified the matching peer.
    func acknowledge(_ id: String) async throws {
        guard Self.isKey(id) else { throw Failure.frame }
        try await send(["op": "ack", "id": id])
    }

    func answer(_ signal: String, for id: String) async throws {
        guard Self.isKey(id), Self.isSignal(signal) else { throw Failure.frame }
        try await send(["op": "answer", "id": id, "signal": signal])
    }

    private static func isSignal(_ signal: String) -> Bool {
        signal.hasPrefix("PLS1.") && signal.utf8.count <= 16 * 1024
    }

    func offer(_ signal: String, key: Curve25519.Signing.PrivateKey, trickle: Bool = false) async throws {
        guard Self.isSignal(signal) else { throw Failure.frame }
        _ = try await negotiate()
        let sender = Self.encode(key.publicKey.rawRepresentation)
        let proof = try signature(key, ["offer", sender, signal], trickle: trickle)
        var frame: [String: Any] = ["op": "offer", "key": sender, "signal": signal, "signature": proof]
        if trickle { frame["trickle"] = true }
        try await send(frame)
    }

    func readCandidates(into flow: ICE) async {
        do {
            while !flow.closed && !Task.isCancelled {
                flow.deliver(try await receive())
            }
        } catch { flow.finish(error) }
    }

    func nextAnswer(onAck: () -> Void) async throws -> String {
        var frame = try await receive()
        if frame.op == "legacy", requestedTrickle, frame.id == challenge, let new = frame.nonce,
           new != challenge, Self.isKey(new) {
            challenge = new
            consumed = false
            canTrickle = false
            requestedTrickle = false
            throw LegacyRequired()
        }
        if frame.op == "ack", frame.id == challenge {
            onAck()
            frame = try await receive()
        }
        guard frame.op == "answer", let id = frame.id, id == challenge,
              let signal = frame.signal, Self.isSignal(signal) else { throw Failure.frame }
        return signal // Call PairingIdentity.readAnswer(for:) with the original offer UUID.
    }

    /// One outbound exchange. Bound it locally even if a network outage hides the server's expiry.
    static func exchange(endpoint: URL, room: String, pass: String? = nil, invite: String? = nil,
                         signal: String, key: Curve25519.Signing.PrivateKey,
                         onSent: () -> Void = {}, onAck: () -> Void) async throws -> String {
        try Task.checkCancellation()
        let connection = try SignalSocket(endpoint: endpoint, room: room, pass: pass, invite: invite)
        let deadline = ContinuousClock.now + .seconds(30)
        let timer = Task { @MainActor in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            connection.close()
        }
        defer { timer.cancel(); connection.close() }
        return try await withTaskCancellationHandler {
            do {
                try await connection.offer(signal, key: key)
                try Task.checkCancellation()
                onSent()
                let answer = try await connection.nextAnswer(onAck: onAck)
                try Task.checkCancellation()
                guard ContinuousClock.now < deadline else { throw Failure.expired }
                return answer
            } catch {
                try Task.checkCancellation()
                if ContinuousClock.now >= deadline || connection.closeCode == 4008 { throw Failure.expired }
                throw error
            }
        } onCancel: {
            Task { @MainActor in connection.close() }
        }
    }

    // A disconnect can call the same pong handler twice or leave it silent.
    // Each ping owns a separate stream. Only its first finish takes effect.
    struct Ping: Sendable {
        private let events: AsyncThrowingStream<Never, Error>
        private let result: AsyncThrowingStream<Never, Error>.Continuation

        init() { (events, result) = AsyncThrowingStream.makeStream() }

        func finish(_ error: Error?) { result.finish(throwing: error) }

        func wait() async throws {
            var iterator = events.makeAsyncIterator()
            _ = try await iterator.next()
            try Task.checkCancellation()
        }
    }

    func ping() async throws {
        try Task.checkCancellation()
        guard !closed, pendingPing == nil else { throw CancellationError() }
        let ping = Ping()
        pendingPing = ping
        defer { pendingPing = nil }
        socket.sendPing { error in ping.finish(error) }
        try await ping.wait()
    }

    func close() {
        guard !closed else { return }
        closed = true
        pendingPing?.finish(CancellationError())
        remoteCode = socket.closeCode.rawValue
        socket.cancel(with: .normalClosure, reason: nil)
        session.invalidateAndCancel()
    }
}
