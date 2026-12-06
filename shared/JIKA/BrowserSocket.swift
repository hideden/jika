import Foundation
import Network

/// Carries TCP bytes. WebKit negotiates TLS directly with the origin over this stream.
@MainActor
final class BrowserSocket {
    nonisolated static let chunk = 16 * 1024
    private let connection: NWConnection
    var currentPath: NWPath? { connection.currentPath }
    private var eof = false
    private var readError: Error?
    private var opening: CheckedContinuation<Void, Error>?
    private var stopped = false

    init(_ connection: NWConnection) {
        self.connection = connection
    }

    func start(onWaiting: ((NWError) -> Void)? = nil) async throws {
        try Task.checkCancellation()
        guard !stopped else { throw CancellationError() }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            opening = continuation
            connection.stateUpdateHandler = { [weak self] state in
                MainActor.assumeIsolated {
                    // A bounded Bonjour lookup can wait for its scoped path to
                    // become usable. Other socket users retain their fail-fast behavior.
                    if case .waiting(let error) = state, let onWaiting {
                        onWaiting(error)
                        return
                    }
                    self?.didChange(state)
                }
            }
            connection.start(queue: .main)
        }
    }

    private func didChange(_ state: NWConnection.State) {
        switch state {
        case .ready: self.complete(.success(()))
        case .waiting(let error), .failed(let error):
            // Network.framework may change state before receive delivers its buffered
            // bytes and EOF. Once connected, let the actual read/write completions
            // drive termination instead of discarding the tail of the response.
            if opening != nil {
                complete(.failure(error))
                close()
            }
        case .cancelled: self.complete(.failure(CancellationError()))
        default: break
        }
    }

    private func complete(_ result: Result<Void, Error>) {
        let continuation = opening
        opening = nil
        continuation?.resume(with: result)
    }

    func read(maximum: Int = chunk) async throws -> Data? {
        guard !stopped else { throw CancellationError() }
        if eof { return nil }
        if let readError { throw readError }
        return try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: maximum) { data, _, finished, error in
                MainActor.assumeIsolated {
                    self.eof = finished
                    self.readError = error
                }
                if let data, !data.isEmpty { continuation.resume(returning: data) }
                else if let error { continuation.resume(throwing: error) }
                else { continuation.resume(returning: nil) }
            }
        }
    }

    func write(_ data: Data) async throws {
        try await send(data, context: .defaultMessage)
    }

    func finishWriting() async throws {
        try await send(nil, context: .finalMessage)
    }

    private func send(_ data: Data?, context: NWConnection.ContentContext) async throws {
        guard !stopped else { throw CancellationError() }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, contentContext: context, isComplete: true,
                            completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            })
        }
    }

    func close() {
        guard !stopped else { return }
        stopped = true
        complete(.failure(CancellationError()))
        connection.cancel()
    }
}

/// Copies one chunk at a time in each direction. TCP FIN is directional: the
/// HTTP server can still return a response after the request side sends FIN.
@MainActor
enum BrowserSocketBridge {
    static func run(_ socket: BrowserSocket, _ stream: BrowserTunnelStream,
                    finishAfterUpload: Bool = true,
                    upload: (@MainActor () async throws -> Void)? = nil) async {
        stream.onClose = { socket.close() }
        await withTaskGroup(of: Bool.self) { group in
            group.addTask { @MainActor in
                do {
                    if let upload {
                        try await upload()
                    } else {
                        while let data = try await socket.read() { try await stream.write(data) }
                    }
                    if finishAfterUpload { try await stream.finishWriting() }
                    return true
                } catch { return false }
            }
            group.addTask { @MainActor in
                do {
                    while let data = try await stream.read() { try await socket.write(data) }
                    try await socket.finishWriting()
                    return true
                } catch { return false }
            }
            for await success in group where !success {
                socket.close()
                stream.close()
                group.cancelAll()
            }
        }
        if !finishAfterUpload { try? await stream.finishWriting() }
        socket.close()
        stream.close()
    }
}

#if os(macOS)
@MainActor
enum BrowserHostConnection {
    static func connect(host: String, port: UInt16, stream: BrowserTunnelStream, tls: NWProtocolTLS.Options? = nil) async throws {
        guard !host.isEmpty, let port = NWEndpoint.Port(rawValue: port), port != .any else {
            throw URLError(.badURL)
        }
        let options = NWProtocolTCP.Options()
        options.connectionTimeout = 15
        if let tls {
            sec_protocol_options_set_tls_server_name(tls.securityProtocolOptions, host)
            sec_protocol_options_add_tls_application_protocol(tls.securityProtocolOptions, "http/1.1")
        }
        let params = NWParameters(tls: tls, tcp: options)
        let socket = BrowserSocket(NWConnection(host: NWEndpoint.Host(host), port: port, using: params))
        stream.onClose = { socket.close() }
        do {
            try await withTaskCancellationHandler {
                try await socket.start()
                try Task.checkCancellation()
            } onCancel: {
                Task { @MainActor in socket.close() }
            }
        } catch {
            socket.close()
            throw error
        }
        Task { await BrowserSocketBridge.run(socket, stream) }
    }
}
#endif
