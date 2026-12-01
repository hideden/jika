import Combine
import Darwin
import Foundation

enum FileTransferAccess: String, Codable {
    case off, readOnly, readWrite
}

struct FileTransferEntry: Codable, Hashable, Identifiable {
    let name: String
    let isDirectory: Bool
    let size: Int64
    var id: String { name }
}

enum FileTransferRequest: Codable {
    case list(path: [String], offset: Int)
    case openRead(path: [String])
    case read
    case openWrite(path: [String], size: Int64)
    case write(Data)
    case finish
    case cancel
}

enum FileTransferResponse: Codable {
    case listing([FileTransferEntry], next: Int?)
    case opened(size: Int64)
    case chunk(Data)
    case ok
    case failure(String)
}

enum FileTransferFrame: Codable {
    // Below SCTP's default 64 KiB message limit, including JSON and base64 overhead.
    static let maximumBytes = 60 * 1024
    case permission(grant: UUID, access: FileTransferAccess, name: String)
    case request(grant: UUID, operation: UUID, id: UUID, body: FileTransferRequest)
    case response(id: UUID, body: FileTransferResponse)
    case cancel(operation: UUID)
}

extension Notification.Name {
    static let fileTransferPermissionChanged = Notification.Name("JIKAFileTransferPermissionChanged")
}

enum FileTransferError: LocalizedError {
    case unavailable, busy, invalidResponse, timeout, tooManyEntries
    case remote(String)
    var errorDescription: String? {
        switch self {
        case .unavailable: return L("files.sharing.unavailable")
        case .busy: return L("files.operation.busy")
        case .invalidResponse: return L("files.transfer.data.invalid")
        case .timeout: return L("files.transfer.timeout")
        case .tooManyEntries: return L("files.folder.item.limit")
        case .remote(let text): return text
        }
    }
}

@MainActor
final class FileTransferSession: ObservableObject {
    nonisolated static let chunkSize = 16 * 1024

    @Published private(set) var access = FileTransferAccess.off
    @Published private(set) var rootName = ""
    @Published private(set) var progress: Double?

    private weak var session: SessionModel?
    @Published private(set) var grant: UUID?
    private var operation: UUID?
    private var waiting: (id: UUID, continuation: CheckedContinuation<FileTransferResponse, Error>)?
    private var requestTask: Task<Void, Never>?
    #if os(macOS)
    private var host: MacFileTransferHost?
    private var hostGrant: UUID?
    private var hostOperation: UUID?
    private var handling: UUID?
    private var hostExpiry: Task<Void, Never>?
    private var permissionObserver: AnyCancellable?
    #endif

    init(session: SessionModel) { self.session = session }

    private var isViewer: Bool {
        guard let session, session.phase == .connected, !session.isGuestTerminal, session.isConnectingToPeer,
              let peer = session.peerPublicKeys?.fingerprint else { return false }
        return session.registeredPeerFingerprints.contains(peer)
    }

    func channelOpened() {
        #if os(macOS)
        guard let session, let peer = session.registeredScreenPeer else { return }
        host = MacFileTransferHost(session: session)
        permissionObserver = NotificationCenter.default.publisher(for: .fileTransferPermissionChanged)
            .sink { [weak self] notice in
                if let changed = notice.object as? String, changed != peer { return }
                self?.publishPermission()
            }
        publishPermission()
        #endif
    }

    func disconnected() {
        grant = nil
        cancel()
        rootName = ""
        access = .off
        #if os(macOS)
        hostGrant = nil
        permissionObserver = nil
        stopHostOperation()
        host = nil
        #endif
    }

    func receive(_ frame: FileTransferFrame) {
        switch frame {
        case let .permission(newGrant, level, name):
            guard isViewer else { return }
            if grant != newGrant { cancel() }
            grant = newGrant
            rootName = String(name.prefix(255))
            access = level
        case let .response(id, response):
            guard isViewer, waiting?.id == id else { return }
            if case let .failure(reason) = response {
                resolve(.failure(FileTransferError.remote(String(reason.prefix(512)))))
            } else {
                resolve(.success(response))
            }
        case let .request(token, op, id, request):
            #if os(macOS)
            serve(token: token, operation: op, id: id, request: request)
            #endif
        case .cancel(let op):
            #if os(macOS)
            if op == hostOperation { stopHostOperation() }
            #endif
        }
    }

    #if os(macOS)
    private func stopHostOperation() {
        handling = nil
        hostOperation = nil
        hostExpiry?.cancel()
        hostExpiry = nil
        host?.cancel()
    }

    func hostAuthorizationRevoked() {
        if host != nil { publishPermission() }
    }

    private func publishPermission() {
        guard let host, let session else { return }
        stopHostOperation()
        let token = UUID()
        hostGrant = token
        let permission = session.registeredScreenPeer.map { host.permission(for: $0) } ?? (.off, "")
        Task { [weak self] in
            guard self?.hostGrant == token else { return }
            try? await session.transport.sendFileFrame(.permission(grant: token, access: permission.0, name: permission.1))
        }
    }

    private func serve(token: UUID, operation op: UUID, id: UUID, request: FileTransferRequest) {
        guard let session, let peer = session.registeredScreenPeer, token == hostGrant, let host else { return }
        let level = host.permission(for: peer).access
        var permitted = level != .off
        switch request {
        case .openWrite, .write: permitted = level == .readWrite
        default: break
        }
        guard permitted else {
            if hostOperation != nil { stopHostOperation() }
            return
        }
        guard handling == nil else { return }
        switch request {
        case .list, .openRead, .openWrite:
            if hostOperation != op { stopHostOperation() }
            hostOperation = op
        default:
            guard hostOperation == op else { return }
        }
        hostExpiry?.cancel()
        handling = id
        Task { [weak self] in
            guard let self, handling == id else { return }
            let response: FileTransferResponse
            do {
                response = try await host.handle(request, peer: peer)
            } catch {
                response = .failure(error.localizedDescription)
            }
            guard handling == id, token == hostGrant, session.registeredScreenPeer == peer else { return }
            handling = nil
            switch (request, response) {
            case (_, .failure), (.finish, _), (.cancel, _), (.list, .listing(_, next: nil)):
                stopHostOperation()
            default:
                // Release open descriptors and incomplete uploads if a peer disappears.
                hostExpiry = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(60))
                    if !Task.isCancelled, self?.hostOperation == op { self?.stopHostOperation() }
                }
            }
            do {
                try await session.transport.sendFileFrame(.response(id: id, body: response))
            } catch {
                if hostOperation == op { stopHostOperation() }
                try? await session.transport.sendFileFrame(.response(id: id, body: .failure(FileTransferError.invalidResponse.localizedDescription)))
            }
        }
    }
    #endif

    func cancel() {
        guard let id = operation else { return }
        abort(id)
    }

    private func abort(_ id: UUID) {
        guard operation == id else { return }
        operation = nil
        progress = nil
        resolve(.failure(CancellationError()))
        guard grant != nil, let session, isViewer else { return }
        Task { try? await session.transport.sendFileFrame(.cancel(operation: id)) }
    }

    private func resolve(_ result: Result<FileTransferResponse, Error>) {
        let waiter = waiting
        waiting = nil
        requestTask?.cancel()
        requestTask = nil
        waiter?.continuation.resume(with: result)
    }

    private func start(requiresWrite: Bool = false) throws -> UUID {
        try Task.checkCancellation()
        guard operation == nil else { throw FileTransferError.busy }
        guard isViewer, grant != nil, access != .off, !requiresWrite || access == .readWrite else {
            throw FileTransferError.unavailable
        }
        let id = UUID()
        operation = id
        return id
    }

    private func complete(_ id: UUID) {
        if operation == id {
            operation = nil
            progress = nil
        }
    }

    private func request(_ body: FileTransferRequest, for op: UUID) async throws -> FileTransferResponse {
        try Task.checkCancellation()
        guard operation == op, waiting == nil, let grant, let transport = session?.transport else {
            throw CancellationError()
        }
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiting = (id, continuation)
                requestTask = Task { [weak self] in
                    guard self?.waiting?.id == id else { return }
                    do {
                        try await transport.sendFileFrame(.request(grant: grant, operation: op, id: id, body: body))
                        try await Task.sleep(for: .seconds(45))
                        throw FileTransferError.timeout
                    } catch {
                        if self?.waiting?.id == id { self?.resolve(.failure(error)) }
                    }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.abort(op) }
        }
    }

    func list(_ path: [String]) async throws -> [FileTransferEntry] {
        let op = try start()
        do {
            var entries: [FileTransferEntry] = []
            var offset = 0
            repeat {
                guard case let .listing(page, next) = try await request(.list(path: path, offset: offset), for: op),
                      page.allSatisfy({ Self.validComponent($0.name) && $0.size >= 0 }) else {
                    throw FileTransferError.invalidResponse
                }
                entries.append(contentsOf: page)
                if entries.count > 100_000 { throw FileTransferError.tooManyEntries }
                guard let next else { break }
                guard next > offset, next <= 1_000_000 else { throw FileTransferError.tooManyEntries }
                offset = next
            } while true
            complete(op)
            return entries
        } catch {
            abort(op)
            throw error
        }
    }

    nonisolated static func validComponent(_ value: String) -> Bool {
        !value.isEmpty && value != "." && value != ".." && !value.contains("/") &&
        !value.utf8.contains(0) && value.utf8.count <= 1024
    }

    func download(_ path: [String], to destination: URL) async throws {
        let op = try start()
        var created = false
        do {
            guard case let .opened(size) = try await request(.openRead(path: path), for: op), size >= 0 else {
                throw FileTransferError.invalidResponse
            }
            let descriptor = Darwin.open(destination.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
            guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            created = true
            let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            defer { try? file.close() }
            progress = 0
            var received: Int64 = 0
            while received < size {
                guard case let .chunk(data) = try await request(.read, for: op), !data.isEmpty,
                      data.count <= Self.chunkSize, Int64(data.count) <= size - received else {
                    throw FileTransferError.invalidResponse
                }
                try file.write(contentsOf: data)
                received += Int64(data.count)
                progress = Double(received) / Double(size)
            }
            guard case .ok = try await request(.finish, for: op) else { throw FileTransferError.invalidResponse }
            try file.close()
            complete(op)
        } catch {
            if created { try? FileManager.default.removeItem(at: destination) }
            abort(op)
            throw error
        }
    }

    func upload(_ source: URL, to path: [String]) async throws {
        let op = try start(requiresWrite: true)
        do {
            let file = try FileHandle(forReadingFrom: source)
            defer { try? file.close() }
            let length = try file.seekToEnd()
            guard let size = Int64(exactly: length) else { throw FileTransferError.invalidResponse }
            try file.seek(toOffset: 0)
            guard case .ok = try await request(.openWrite(path: path, size: size), for: op) else {
                throw FileTransferError.invalidResponse
            }
            progress = 0
            var sent: Int64 = 0
            while sent < size {
                guard let data = try file.read(upToCount: Int(min(Int64(Self.chunkSize), size - sent))), !data.isEmpty else {
                    throw FileTransferError.invalidResponse
                }
                guard case .ok = try await request(.write(data), for: op) else { throw FileTransferError.invalidResponse }
                sent += Int64(data.count)
                progress = Double(sent) / Double(size)
            }
            guard case .ok = try await request(.finish, for: op) else { throw FileTransferError.invalidResponse }
            complete(op)
        } catch {
            abort(op)
            throw error
        }
    }
}
