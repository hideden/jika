#if os(macOS)
import CryptoKit
import Foundation

/// Run in one cancellable task per configured Mac. On wake, route or ACL change,
/// cancel the task, wait for it to exit, then start a fresh one with current keys.
@MainActor
enum MacSignalListener {
    enum State: Equatable { case connecting, listening, retrying, stopped }
    typealias Acknowledge = @MainActor () async throws -> Void
    typealias Handle = @MainActor (_ sender: String, _ signal: String,
                                    _ acknowledge: @escaping Acknowledge) async throws -> String?

    typealias Incremental = @MainActor (_ sender: String, _ signal: String,
                                         _ acknowledge: @escaping Acknowledge, _ ice: SignalSocket.ICE) async throws -> String?

    static func run(endpoint: URL, key: Curve25519.Signing.PrivateKey, peers: [String], pass: String? = nil,
                    invite: String? = nil, incremental: Incremental? = nil,
                    didAnswer: (@MainActor (String, String) -> Void)? = nil,
                    changed: @MainActor (State) -> Void, handle: @escaping Handle) async throws {
        defer { changed(.stopped) }
        let room = SignalSocket.encode(key.publicKey.rawRepresentation)
        var ceiling = 2
        while !Task.isCancelled {
            changed(.connecting)
            let socket = try SignalSocket(endpoint: endpoint, room: room, pass: pass, invite: invite)
            let started = ContinuousClock.now
            do {
                try await withTaskCancellationHandler {
                    try await serve(socket, key: key, peers: peers, changed: changed, incremental: incremental, didAnswer: didAnswer, handle: handle)
                } onCancel: {
                    Task { @MainActor in socket.close() }
                }
            } catch {
                let status = socket.httpStatus, code = socket.closeCode
                socket.close()
                if Task.isCancelled { return }
                // Avoid two copies endlessly stealing the same subscription.
                if [4000, 4003, 4009].contains(code) || [400, 401, 403, 404, 426].contains(status ?? 0) {
                    throw error
                }
                if let failure = error as? SignalSocket.Failure, failure != .limited && failure != .expired { throw failure }
                if ContinuousClock.now - started > .seconds(90) { ceiling = 2 }
                let limited = status == 429 || code == 4029 || (error as? SignalSocket.Failure) == .limited
                let wait = limited ? 60...75 : max(1, ceiling / 2)...ceiling
                changed(.retrying)
                do { try await Task.sleep(for: .seconds(Int.random(in: wait))) }
                catch { return }
                ceiling = min(120, ceiling * 2)
            }
        }
    }

    private static func serve(_ socket: SignalSocket, key: Curve25519.Signing.PrivateKey, peers: [String],
                              changed: @MainActor (State) -> Void, incremental: Incremental?,
                              didAnswer: (@MainActor (String, String) -> Void)?, handle: @escaping Handle) async throws {
        let opening = deadline(socket, seconds: 15)
        defer { opening.cancel() }
        try await socket.listen(key: key, peers: peers, trickle: incremental != nil)
        opening.cancel()
        changed(.listening)
        let heartbeat = Task { @MainActor in
            do {
                while !Task.isCancelled {
                    try await Task.sleep(for: .seconds(Int.random(in: 50...70)))
                    let timer = deadline(socket, seconds: 10)
                    defer { timer.cancel() }
                    try await socket.ping()
                }
            } catch { if !Task.isCancelled { socket.close() } }
        }
        var requests: [String: Task<Void, Never>] = [:]
        var streams: [String: SignalSocket.ICE] = [:]
        defer {
            heartbeat.cancel()
            for stream in streams.values { stream.finish() }
            for task in requests.values { task.cancel() }
            socket.close()
        }
        while !Task.isCancelled {
            let frame = try await socket.nextHostFrame()
            guard let id = frame.id else { continue }
            if frame.op == "closed" { streams[id]?.finish(); continue }
            if frame.op == "ice" { streams[id]?.deliver(frame); continue }
            guard let sender = frame.key, let signal = frame.signal, peers.contains(sender),
                  requests.count < 16, requests[id] == nil else { continue }
            let stream = frame.trickle == true ? SignalSocket.ICE(socket: socket, id: id) : nil
            streams[id] = stream
            let end = ContinuousClock.now + .seconds(30)
            requests[id] = Task { @MainActor in
                let timeout = Task { @MainActor in
                    do { try await Task.sleep(until: end, clock: .continuous) } catch { return }
                    stream?.finish(SignalSocket.Failure.expired)
                }
                defer {
                    timeout.cancel()
                    stream?.finish()
                    streams[id] = nil
                    requests[id] = nil
                }
                do {
                    let acknowledge: Acknowledge = {
                        try Task.checkCancellation()
                        guard ContinuousClock.now < end, stream?.closed != true else { throw CancellationError() }
                        try await socket.acknowledge(id)
                    }
                    let result: String?
                    if let stream, let incremental {
                        result = try await incremental(sender, signal, acknowledge, stream)
                    } else {
                        result = try await handle(sender, signal, acknowledge)
                    }
                    guard let result, !Task.isCancelled, ContinuousClock.now < end, stream?.closed != true else { return }
                    try await socket.answer(result, for: id)
                    didAnswer?(sender, result)
                    if let stream, let run = stream.run { try await run(stream) }
                } catch {
                    // A bad offer or update is isolated to this exchange.
                }
            }
        }
    }

    private static func deadline(_ socket: SignalSocket, seconds: Int) -> Task<Void, Never> {
        Task { @MainActor in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            socket.close()
        }
    }
}
#endif
