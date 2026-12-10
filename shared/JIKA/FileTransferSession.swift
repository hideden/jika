import Combine
import Darwin
import Foundation

enum FileTransferAccess: String, Codable {
    case off, readOnly, readWrite
}

struct FileTransferProgress: Equatable {
    enum Direction { case download, upload }

    let direction: Direction
    let transferredBytes: Int64
    let totalBytes: Int64

    var fractionCompleted: Double {
        totalBytes == 0 ? 1 : Double(transferredBytes) / Double(totalBytes)
    }
}

struct FileTransferEntry: Codable, Hashable, Identifiable {
    let name: String
    let isDirectory: Bool
    let size: Int64
    /// Whole seconds. A host that predates this field leaves it out.
    var modified: Date? = nil
    var id: String { name }
}

struct SharedFolderLocation: Identifiable {
    let grant: UUID
    let path: [String]
    let id = UUID()
}

struct SharedFileRoot: Codable, Equatable, Identifiable {
    let grant: UUID
    let name: String
    let terminalPaths: [String]?
    var id: UUID { grant }
}

struct SharedFolderListing {
    let path: [String]
    let entries: [FileTransferEntry]
    let revealedFile: String?
}

enum FileTransferRequest: Codable {
    case list(path: [String], offset: Int)
    case openRead(path: [String])
    case read
    case openWrite(path: [String], size: Int64)
    case openTerminalImage(size: Int64)
    case write(Data)
    case finish
    case cancel
}

enum FileTransferResponse: Codable {
    case listing([FileTransferEntry], next: Int?)
    case opened(size: Int64)
    case chunk(Data)
    case savedTerminalImage(path: String)
    case ok
    case failure(String)
}

enum FileTransferFrame: Codable {
    // Below SCTP's default 64 KiB message limit, including JSON and base64 overhead.
    static let maximumBytes = 60 * 1024
    static let bridgeBatchSize = 16
    // Leave room for two PATH_MAX-length paths per folder, JSON escaping and the other permission fields.
    static let maximumSharedFolders = 12
    case presentationSupported(offeredFiles: Bool? = nil, secureLocalhost: Bool? = nil)
    case cancelPresentation(id: UUID)
    #if os(macOS)
    case fileReturn(MacFileReturnFrame)
    #endif
    case present(id: UUID, content: PeerPresentation)
    case presentationResult(id: UUID, state: PeerPresentationState)
    case permission(grant: UUID, access: FileTransferAccess, name: String, terminalImageGrant: UUID? = nil,
                    terminalPathRoots: [String]? = nil, additionalFolders: [SharedFileRoot]? = nil, terminalHome: String? = nil)
    case request(grant: UUID, operation: UUID, id: UUID, body: FileTransferRequest)
    case response(id: UUID, body: FileTransferResponse)
    case cancel(operation: UUID)
}

extension Notification.Name {
    static let fileTransferPermissionChanged = Notification.Name("JIKAFileTransferPermissionChanged")
}

enum FileTransferError: LocalizedError {
    case unavailable, busy, invalidResponse, timeout, tooManyEntries, imageTooLarge, terminalImagesUnsupported
    case previewTooLarge, linkUnavailable
    case remote(String)
    var errorDescription: String? {
        switch self {
        case .unavailable: return L("files.sharing.unavailable")
        case .busy: return L("files.operation.busy")
        case .invalidResponse: return L("files.transfer.data.invalid")
        case .timeout: return L("files.transfer.timeout")
        case .tooManyEntries: return L("files.folder.item.limit")
        case .imageTooLarge: return L("files.terminal.image.too.large")
        case .terminalImagesUnsupported: return L("files.terminal.image.unsupported")
        case .previewTooLarge: return L("files.preview.too.large")
        case .linkUnavailable: return L("files.link.target.unavailable")
        case .remote(let text): return text
        }
    }
}

@MainActor
final class FileTransferSession: ObservableObject {
    nonisolated static let chunkSize = 32 * 1024
    nonisolated static let maximumChunkWindow = 256  // 8 MiB of file data per acknowledgement window.
    nonisolated static let maximumTerminalImageBytes = 32 * 1024 * 1024
    nonisolated static let pngSignature = Data([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])

    @Published private(set) var access = FileTransferAccess.off
    @Published private(set) var terminalImageGrant: UUID?
    @Published private(set) var sharedFolders: [SharedFileRoot] = []
    @Published private(set) var terminalHome: String?
    var rootName: String { sharedFolders.first?.name ?? "" }
    var terminalPathRoots: [String] { sharedFolders.flatMap { $0.terminalPaths ?? [] } }
    var supportsTerminalImages: Bool { terminalImageGrant != nil }
    @Published private(set) var progress: FileTransferProgress?

    private weak var session: SessionModel?
    @Published private(set) var grant: UUID?
    private var operation: UUID?
    private var operationGrant: UUID?
    private final class PendingBatch {
        var indices: [UUID: Int]
        var responses: [FileTransferResponse?]
        let requests: [FileTransferRequest]
        let startingProgress: FileTransferProgress?
        var acknowledged: Int64 = 0
        var lastActivity = ContinuousClock.now
        var lastProgressUpdate = ContinuousClock.now
        let continuation: CheckedContinuation<[FileTransferResponse], Error>

        init(ids: [UUID], requests: [FileTransferRequest], progress: FileTransferProgress?,
             continuation: CheckedContinuation<[FileTransferResponse], Error>) {
            self.indices = Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($0.element, $0.offset) })
            self.responses = Array(repeating: nil, count: ids.count)
            self.requests = requests
            self.startingProgress = progress
            self.continuation = continuation
        }

        func partialProgress(for index: Int, response: FileTransferResponse) -> FileTransferProgress? {
            guard let start = startingProgress else { return nil }
            let count: Int
            switch (requests[index], response) {
            case (.read, .chunk(let data)), (.write(let data), .ok): count = data.count
            default: return nil
            }
            guard count <= FileTransferSession.chunkSize,
                  Int64(count) <= start.totalBytes - start.transferredBytes - acknowledged else { return nil }
            acknowledged += Int64(count)
            guard lastActivity - lastProgressUpdate >= .milliseconds(120) else { return nil }
            lastProgressUpdate = lastActivity
            return FileTransferProgress(direction: start.direction, transferredBytes: start.transferredBytes + acknowledged,
                                        totalBytes: start.totalBytes)
        }
    }
    private var waiting: PendingBatch?
    private var requestTask: Task<Void, Never>?
    #if os(macOS)
    private(set) lazy var fileReturns = MacFileReturns(session: session)
    private var host: MacFileTransferHost?
    private var hostGrant: UUID?
    private var hostFolders: [(token: UUID, folder: MacSharedFolderGrant)] = []
    private var hostImageGrant: UUID?
    private var announcedTerminalAccess = false
    private var hostOperation: UUID?
    private var hostOperationGrant: UUID?
    private var hostIsUploadingTerminalImage: Bool { hostOperationGrant != nil && hostOperationGrant == hostImageGrant }
    private var hostTask: Task<Void, Never>?
    private var queuedRequests: [(id: UUID, request: FileTransferRequest)] = []
    private var pendingRejections = 0
    private var hostExpiry: Task<Void, Never>?
    private var permissionObserver: AnyCancellable?
    #endif

    private(set) var canRequestPresentation = false
    private(set) var supportsOfferedPreviews = false
    private(set) var viewerSupportsSecureLocalhost = false
    /// Requests on screen. A Mac shows each in its own window, so several can wait for the channel in turn.
    private var viewerPresentations: [UUID: ShownPresentation] = [:]
    private struct ShownPresentation { weak var request: PeerPresentationRequest? }
    private var previewDownload: UUID?
    /// How long a presentation waits for another window's transfer, or the file browser's, to finish.
    static let presentationQueueTimeout: Duration = .seconds(60)
    private(set) var presentations: [UUID: PeerPresentationState] = [:]
    private var presentationOrder: [UUID] = []

    #if os(macOS)
    func presentationForFile(_ path: String) throws -> PeerPresentation {
        guard let host else { throw FileTransferError.unavailable }
        let matches = hostFolders.flatMap { item in
            host.terminalPaths(for: item.folder).compactMap { root -> (UUID, [String])? in
                guard let components = Self.relativeTerminalPath(path, in: root), !components.isEmpty else { return nil }
                return (item.token, components)
            }
        }
        guard let match = matches.min(by: { $0.1.count < $1.1.count }) else { throw FileTransferError.linkUnavailable }
        return .preview(folder: match.0, path: match.1)
    }

    func requestPresentation(_ content: PeerPresentation, id: UUID = UUID()) async throws -> UUID {
        guard let session, session.registeredScreenPeer != nil, canRequestPresentation else { throw FileTransferError.unavailable }
        if presentationOrder.count >= 32 { presentations[presentationOrder.removeFirst()] = nil }
        presentations[id] = .requested
        presentationOrder.append(id)
        do { try await session.transport.sendFileFrame(.present(id: id, content: content)) }
        catch { presentations[id] = .unavailable; throw error }
        return id
    }
    #endif

    init(session: SessionModel) { self.session = session }

    #if os(macOS)
    /// Whether a file taken from the connected device gets Gatekeeper's check, like an upload from it does.
    var checksDownloadsWithGatekeeper: Bool { session?.checksPeerFilesWithGatekeeper ?? true }
    #endif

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
        #if os(macOS)
        fileReturns.disconnect()
        #endif
        canRequestPresentation = false
        supportsOfferedPreviews = false
        viewerSupportsSecureLocalhost = false
        for shown in viewerPresentations.values { shown.request?.cancelled = true }
        viewerPresentations.removeAll()
        previewDownload = nil
        presentationOrder.removeAll()
        presentations.removeAll()
        grant = nil
        cancel()
        access = .off
        terminalImageGrant = nil
        sharedFolders = []
        terminalHome = nil
        #if os(macOS)
        hostGrant = nil
        hostFolders = []
        hostImageGrant = nil
        permissionObserver = nil
        stopHostOperation()
        host = nil
        pendingRejections = 0
        #endif
    }

    func receive(_ frame: FileTransferFrame) {
        switch frame {
        #if os(macOS)
        case .fileReturn(let message):
            fileReturns.receive(message, isViewer: isViewer)
        #endif
        case .presentationSupported(let offeredFiles, let secureLocalhost):
            #if os(macOS)
            if session?.registeredScreenPeer != nil {
                canRequestPresentation = true
                supportsOfferedPreviews = offeredFiles == true
                viewerSupportsSecureLocalhost = secureLocalhost == true
            }
            #endif
        case .cancelPresentation(let id):
            if isViewer { viewerPresentations[id]?.request?.cancelled = true }
        case let .present(id, content):
            guard isViewer, let session else { return }
            let request = PeerPresentationRequest(id: id, content: content, model: session)
            guard content.allowed(in: session) else { request.report(.unavailable); return }
            guard request.policy != .deny else { request.report(.declined); return }
            viewerPresentations = viewerPresentations.filter { $0.value.request != nil }
            // A window that opens automatically starts its download while it is being shown, before the post returns.
            viewerPresentations[id] = ShownPresentation(request: request)
            NotificationCenter.default.post(name: PeerPresentationRequest.received, object: request)
            if !request.claimed {
                if viewerPresentations[id]?.request === request { viewerPresentations[id] = nil }
                request.report(.unavailable)
            }
        case let .presentationResult(id, state):
            if presentations[id] == .requested, state != .requested { presentations[id] = state }
        case let .permission(newGrant, level, name, imageGrant, pathRoots, additional, home):
            guard isViewer else { return }
            // A permission frame proves the host has authorized and opened this data channel.
            // Earlier traffic can reach the WebRTC peer before its file channel is ready.
            if grant == nil, let session {
                Task { [weak self] in
                    guard self?.isViewer == true else { return }
                    try? await session.transport.sendFileFrame(.presentationSupported(offeredFiles: true, secureLocalhost: true))
                    #if os(macOS)
                    if self?.isViewer == true, session.role == .mac {
                        try? await session.transport.sendFileFrame(.fileReturn(.supported))
                    }
                    #endif
                }
            }
            var seen = Set<UUID>()
            let first = SharedFileRoot(grant: newGrant, name: name, terminalPaths: pathRoots)
            let advertised = level == .off ? [] : [first] + Array((additional ?? []).prefix(FileTransferFrame.maximumSharedFolders - 1))
            let folders = advertised.compactMap { folder -> SharedFileRoot? in
                guard folder.grant != imageGrant, seen.insert(folder.grant).inserted else { return nil }
                let paths = (folder.terminalPaths ?? []).prefix(4).filter { Self.absolutePathComponents($0) != nil }
                return SharedFileRoot(grant: folder.grant, name: String(folder.name.prefix(255)), terminalPaths: paths)
            }
            if let operationGrant, operationGrant != imageGrant, !isReturnDownload(operationGrant),
               !folders.contains(where: { $0.grant == operationGrant }) { cancel() }
            grant = newGrant
            access = folders.isEmpty ? .off : level
            terminalImageGrant = imageGrant
            sharedFolders = folders
            terminalHome = folders.isEmpty ? nil : home.flatMap { Self.absolutePathComponents($0) == nil ? nil : $0 }
        case let .response(id, response):
            guard isViewer, let waiting, let index = waiting.indices.removeValue(forKey: id) else { return }
            if case let .failure(reason) = response {
                resolve(.failure(FileTransferError.remote(Self.remoteReason(reason))))
            } else {
                waiting.responses[index] = response
                waiting.lastActivity = .now
                if waiting.indices.isEmpty { resolve(.success(waiting.responses.compactMap { $0 })) }
                else if let update = waiting.partialProgress(for: index, response: response) { progress = update }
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
        hostTask?.cancel()
        hostTask = nil
        queuedRequests.removeAll()
        hostOperation = nil
        hostOperationGrant = nil
        hostExpiry?.cancel()
        hostExpiry = nil
        host?.cancel()
    }

    func hostAuthorizationRevoked() {
        if host != nil { publishPermission() }
    }

    func hostTerminalPermissionChanged() {
        guard hostGrant != nil, let host else { return }
        let imageAllowed = host.terminalImageAllowed
        if imageAllowed != (hostImageGrant != nil) {
            if hostIsUploadingTerminalImage { stopHostOperation() }
            hostImageGrant = imageAllowed ? UUID() : nil
        } else if session?.allowRemoteTerminal == announcedTerminalAccess {
            return
        }
        sendPermissions()
    }

    private func rejectHostRequest(_ id: UUID) {
        // A peer that stops reading must not pile up replies. One full request window still gets every answer.
        guard let session, pendingRejections < Self.maximumChunkWindow else { return }
        pendingRejections += 1
        Task { [weak self] in
            try? await session.transport.sendFileFrame(.response(id: id, body: .failure(FileTransferError.unavailable.localizedDescription)))
            if let self { self.pendingRejections = max(0, self.pendingRejections - 1) }
        }
    }

    private func publishPermission() {
        guard let host, let session else { return }
        let returning = hostOperationGrant != nil && hostOperationGrant == fileReturns.sending?.id
        if !returning && (!hostIsUploadingTerminalImage || !host.terminalImageAllowed) { stopHostOperation() }
        let token = UUID()
        hostGrant = token
        let folders = session.registeredScreenPeer.map { host.sharedFolders(for: $0) } ?? []
        hostFolders = folders.prefix(FileTransferFrame.maximumSharedFolders).enumerated().map { index, folder in
            (token: index == 0 ? token : UUID(), folder: folder)
        }
        if !host.terminalImageAllowed { hostImageGrant = nil }
        else if hostImageGrant == nil { hostImageGrant = UUID() }
        sendPermissions()
    }

    private func sendPermissions() {
        guard let token = hostGrant, let session, let host else { return }
        let imageGrant = hostImageGrant
        let terminalAccess = session.allowRemoteTerminal
        let access = hostFolders.first?.folder.access ?? .off
        let folders = hostFolders.map { item in
            let name = item.folder.name.components(separatedBy: .controlCharacters).joined(separator: "?")
            let paths = terminalAccess ? host.terminalPaths(for: item.folder).filter { Self.absolutePathComponents($0) != nil } : nil
            return SharedFileRoot(grant: item.token, name: name, terminalPaths: paths)
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath().path
        let sharesHomePath = folders.flatMap { $0.terminalPaths ?? [] }.contains { path in
            Self.relativeTerminalPath(path, in: home) != nil || Self.relativeTerminalPath(home, in: path) != nil
        }
        announcedTerminalAccess = terminalAccess
        Task { [weak self] in
            guard self?.hostGrant == token, self?.hostImageGrant == imageGrant,
                  self?.announcedTerminalAccess == terminalAccess else { return }
            try? await session.transport.sendFileFrame(.permission(grant: token, access: access, name: folders.first?.name ?? "",
                terminalImageGrant: imageGrant, terminalPathRoots: folders.first?.terminalPaths,
                additionalFolders: folders.count > 1 ? Array(folders.dropFirst()) : nil, terminalHome: sharesHomePath ? home : nil))
        }
    }

    private func serve(token: UUID, operation op: UUID, id: UUID, request: FileTransferRequest) {
        guard let session, let peer = session.registeredScreenPeer, let host else { return }
        let image = token == hostImageGrant
        let returned = fileReturns.sending?.id == token
        let folder = hostFolders.first { $0.token == token }?.folder
        guard returned || image || folder != nil || token == hostGrant else { return }
        let level = folder?.access ?? .off
        let permitted: Bool
        switch request {
        case .openTerminalImage: permitted = image && host.terminalImageAllowed
        case .openWrite: permitted = !image && level == .readWrite
        case .list: permitted = !image && level != .off
        case .openRead, .read: permitted = returned || (!image && level != .off)
        case .write: permitted = image ? host.terminalImageAllowed : level == .readWrite
        case .finish, .cancel: permitted = returned || (image ? host.terminalImageAllowed : level != .off)
        }
        guard permitted else {
            rejectHostRequest(id)
            return
        }
        if case let .write(data) = request, data.isEmpty || data.count > Self.chunkSize {
            rejectHostRequest(id)
            return
        }
        if hostTask != nil {
            guard hostOperation == op, hostOperationGrant == token else { rejectHostRequest(id); return }
        } else {
            switch request {
            case .list, .openRead, .openWrite, .openTerminalImage:
                if hostOperation != op || hostOperationGrant != token { stopHostOperation() }
                hostOperation = op
                hostOperationGrant = token
            default:
                guard hostOperation == op, hostOperationGrant == token else { rejectHostRequest(id); return }
            }
        }
        guard queuedRequests.count < Self.maximumChunkWindow else {
            stopHostOperation()
            rejectHostRequest(id)
            return
        }
        queuedRequests.append((id, request))
        guard hostTask == nil else { return }
        hostExpiry?.cancel()
        hostTask = Task { [weak self] in
            await self?.drainHostRequests(host: host, session: session, peer: peer, folder: folder, operation: op, token: token)
        }
    }

    private func drainHostRequests(host: MacFileTransferHost, session: SessionModel, peer: String,
                                   folder: MacSharedFolderGrant?, operation: UUID, token: UUID) async {
        while !Task.isCancelled, !queuedRequests.isEmpty {
            // Keep file I/O in channel order and return several responses in one WebKit call.
            var frames: [FileTransferFrame] = []
            var ended = false
            while !ended, !queuedRequests.isEmpty, frames.count < FileTransferFrame.bridgeBatchSize {
                let next = queuedRequests.removeFirst()
                var response: FileTransferResponse
                do {
                    if let offered = fileReturns.sending, offered.id == token {
                        response = try offered.read(next.request, operation: operation)
                    } else if token == hostImageGrant || folder != nil {
                        response = try await host.handle(next.request, peer: peer, folder: folder)
                    } else {
                        throw FileTransferError.unavailable
                    }
                }
                catch { response = .failure(error.localizedDescription) }
                guard !Task.isCancelled, hostOperation == operation, hostOperationGrant == token,
                      session.registeredScreenPeer == peer else { return }
                if token == hostImageGrant, !host.terminalImageAllowed {
                    response = .failure(FileTransferError.unavailable.localizedDescription)
                }
                frames.append(.response(id: next.id, body: response))
                switch (next.request, response) {
                case (_, .failure), (.finish, _), (.cancel, _), (.list, .listing(_, next: nil)):
                    ended = true
                    hostTask = nil
                    stopHostOperation()
                default: break
                }
            }
            do {
                try await session.transport.sendFileFrames(frames)
            } catch {
                guard !Task.isCancelled else { return }
                if !ended { hostTask = nil; stopHostOperation() }
                if case let .response(id, _)? = frames.last { rejectHostRequest(id) }
                return
            }
            if ended { return }
        }
        guard !Task.isCancelled else { return }
        hostTask = nil
        // Release open descriptors and incomplete uploads if a peer disappears.
        hostExpiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(60))
            if !Task.isCancelled, self?.hostOperation == operation { self?.stopHostOperation() }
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
        operationGrant = nil
        progress = nil
        resolve(.failure(CancellationError()))
        guard grant != nil, let session, isViewer else { return }
        Task { try? await session.transport.sendFileFrame(.cancel(operation: id)) }
    }

    private func resolve(_ result: Result<[FileTransferResponse], Error>) {
        let waiter = waiting
        waiting = nil
        requestTask?.cancel()
        requestTask = nil
        waiter?.continuation.resume(with: result)
    }

    private enum OperationAccess { case read, write, terminalImage }

    private func isReturnDownload(_ token: UUID) -> Bool {
        if previewDownload == token { return true }
        #if os(macOS)
        return fileReturns.receivingID == token
        #else
        return false
        #endif
    }

    /// Whether this request is the one on screen for its ID.
    func isShowing(_ request: PeerPresentationRequest) -> Bool {
        viewerPresentations[request.id]?.request === request
    }

    func downloadPreview(_ request: PeerPresentationRequest, to destination: URL) async throws {
        guard case let .offeredFile(name, size) = request.content else { throw FileTransferError.invalidResponse }
        let deadline = ContinuousClock.now + Self.presentationQueueTimeout
        while operation != nil || previewDownload != nil {
            guard ContinuousClock.now < deadline else { throw FileTransferError.busy }
            try await Task.sleep(for: .milliseconds(20))
        }
        guard isShowing(request), request.current else { throw FileTransferError.unavailable }
        let id = request.id
        previewDownload = id
        defer { if previewDownload == id { previewDownload = nil } }
        try await download([name], to: destination, maximumSize: size, folder: id)
        guard let length = try destination.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              Int64(length) == size else { throw FileTransferError.invalidResponse }
    }

    private func start(_ purpose: OperationAccess = .read, folder: UUID? = nil) throws -> UUID {
        try Task.checkCancellation()
        guard operation == nil else { throw FileTransferError.busy }
        guard isViewer else { throw FileTransferError.unavailable }
        switch purpose {
        case .read, .write:
            guard let token = folder ?? sharedFolders.first?.grant, hasFolder(token) || (purpose == .read && isReturnDownload(token)),
                  purpose != .write || access == .readWrite else { throw FileTransferError.unavailable }
            operationGrant = token
        case .terminalImage:
            guard let terminalImageGrant, session?.remoteTerminalInputAllowed == true else { throw FileTransferError.terminalImagesUnsupported }
            operationGrant = terminalImageGrant
        }
        let id = UUID()
        operation = id
        return id
    }

    private func complete(_ id: UUID) {
        if operation == id {
            operation = nil
            operationGrant = nil
            progress = nil
        }
    }

    private func request(_ body: FileTransferRequest, for op: UUID) async throws -> FileTransferResponse {
        let responses = try await requestBatch([body], for: op)
        guard let response = responses.first else { throw FileTransferError.invalidResponse }
        return response
    }

    private func requestBatch(_ bodies: [FileTransferRequest], for op: UUID) async throws -> [FileTransferResponse] {
        try Task.checkCancellation()
        guard operation == op, waiting == nil, let grant = operationGrant, let transport = session?.transport else {
            throw CancellationError()
        }
        let ids = bodies.map { _ in UUID() }
        let responses: [FileTransferResponse] = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let batch = PendingBatch(ids: ids, requests: bodies, progress: progress, continuation: continuation)
                waiting = batch
                requestTask = Task { [weak self] in
                    guard self?.waiting === batch else { return }
                    do {
                        let frames = zip(ids, bodies).map { FileTransferFrame.request(grant: grant, operation: op, id: $0, body: $1) }
                        try await transport.sendFileFrames(frames)
                        batch.lastActivity = .now
                        while self?.waiting === batch {
                            try await Task.sleep(until: batch.lastActivity + .seconds(45), clock: .continuous)
                            if ContinuousClock.now - batch.lastActivity >= .seconds(45) { throw FileTransferError.timeout }
                        }
                    } catch {
                        if self?.waiting === batch { self?.resolve(.failure(error)) }
                    }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.abort(op) }
        }
        try Task.checkCancellation()
        guard operation == op else { throw CancellationError() }
        return responses
    }

    func hasFolder(_ token: UUID) -> Bool { sharedFolders.contains { $0.grant == token } }

    /// A cancelled request releases the channel on the next main-actor turn. A new request waits for that, briefly.
    func waitUntilIdle(timeout: Duration = .seconds(2)) async throws {
        let deadline = ContinuousClock.now + timeout
        while operation != nil {
            guard ContinuousClock.now < deadline else { throw FileTransferError.busy }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    func list(_ path: [String], folder: UUID? = nil) async throws -> [FileTransferEntry] {
        let op = try start(folder: folder)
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

    /// Failure text from the other device is untrusted. It can reach a terminal through the `jika` command.
    nonisolated static func remoteReason(_ reason: String) -> String {
        String(String.UnicodeScalarView(reason.prefix(512).unicodeScalars.map { scalar -> Unicode.Scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: return "\u{FFFD}"
            default: return scalar
            }
        }))
    }

    nonisolated static func validComponent(_ value: String) -> Bool {
        // POSIX interprets separators as bytes, even when Swift groups them with a combining mark.
        !value.isEmpty && value != "." && value != ".." && !value.utf8.contains(UInt8(ascii: "/")) &&
        !value.utf8.contains(0) && value.utf8.count <= 1024
    }

    func terminalLocation(for literalPath: String) -> SharedFolderLocation? {
        guard isViewer, access != .off, session?.remoteTerminalAllowed == true else { return nil }
        let path: String
        if literalPath.utf8.starts(with: [UInt8(ascii: "~"), UInt8(ascii: "/")]) {
            guard let terminalHome else { return nil }
            let home = terminalHome == "/" ? "" : terminalHome
            path = home + String(decoding: literalPath.utf8.dropFirst(), as: UTF8.self)
        } else { path = literalPath }
        return sharedFolders.flatMap { folder in
            (folder.terminalPaths ?? []).compactMap { root in
                Self.relativeTerminalPath(path, in: root).map { SharedFolderLocation(grant: folder.grant, path: $0) }
            }
        }.min { $0.path.count < $1.path.count }
    }

    func list(opening location: SharedFolderLocation) async throws -> SharedFolderListing {
        guard hasFolder(location.grant) else { throw CancellationError() }
        let parent = Array(location.path.dropLast())
        let siblings = try await list(parent, folder: location.grant)
        guard hasFolder(location.grant) else { throw CancellationError() }
        guard let name = location.path.last else {
            return SharedFolderListing(path: [], entries: siblings, revealedFile: nil)
        }
        let exact = siblings.first { $0.name.utf8.elementsEqual(name.utf8) }
        let equivalent = exact == nil ? siblings.filter { $0.name == name } : []
        guard let target = exact ?? (equivalent.count == 1 ? equivalent.first : nil) else { throw FileTransferError.linkUnavailable }
        if target.isDirectory {
            let path = parent + [target.name]
            let children = try await list(path, folder: location.grant)
            guard hasFolder(location.grant) else { throw CancellationError() }
            return SharedFolderListing(path: path, entries: children, revealedFile: nil)
        }
        return SharedFolderListing(path: parent, entries: siblings, revealedFile: target.name)
    }

    nonisolated static func relativeTerminalPath(_ path: String, in root: String) -> [String]? {
        guard let target = absolutePathComponents(path), let root = absolutePathComponents(root),
              target.starts(with: root, by: { $0.utf8.elementsEqual($1.utf8) }) else { return nil }
        let relative = target.dropFirst(root.count)
        guard relative.count <= 128 else { return nil }
        return Array(relative)
    }

    private nonisolated static func absolutePathComponents(_ path: String) -> [String]? {
        let separator = UInt8(ascii: "/")
        guard path.utf8.first == separator, path.utf8.count < Int(PATH_MAX),
              path.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else { return nil }
        if path == "/" { return [] }
        let end = path.utf8.last == separator ? path.utf8.index(before: path.utf8.endIndex) : path.utf8.endIndex
        let components = path.utf8[..<end].dropFirst().split(separator: separator, omittingEmptySubsequences: false)
            .map { String(decoding: $0, as: UTF8.self) }
        return !components.isEmpty && components.allSatisfy(validComponent) ? components : nil
    }

    func download(_ path: [String], to destination: URL, maximumSize: Int64? = nil, folder: UUID? = nil) async throws {
        let op = try start(folder: folder)
        var created = false
        do {
            guard case let .opened(size) = try await request(.openRead(path: path), for: op), size >= 0 else {
                throw FileTransferError.invalidResponse
            }
            if let maximumSize, size > maximumSize { throw FileTransferError.previewTooLarge }
            let descriptor = Darwin.open(destination.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
            guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            created = true
            let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            defer { try? file.close() }
            var received: Int64 = 0
            progress = FileTransferProgress(direction: .download, transferredBytes: received, totalBytes: size)
            while received < size {
                let count = min(Int64(Self.maximumChunkWindow), 1 + (size - received - 1) / Int64(Self.chunkSize))
                let responses = try await requestBatch(Array(repeating: .read, count: Int(count)), for: op)
                for response in responses {
                    guard case let .chunk(data) = response, !data.isEmpty,
                          data.count <= Self.chunkSize, Int64(data.count) <= size - received else {
                        throw FileTransferError.invalidResponse
                    }
                    try file.write(contentsOf: data)
                    received += Int64(data.count)
                }
                progress = FileTransferProgress(direction: .download, transferredBytes: received, totalBytes: size)
            }
            guard case .ok = try await request(.finish, for: op) else { throw FileTransferError.invalidResponse }
            try file.close()
            #if os(macOS)
            if checksDownloadsWithGatekeeper { GatekeeperCheck.mark(destination) }
            #endif
            complete(op)
        } catch {
            if created { try? FileManager.default.removeItem(at: destination) }
            abort(op)
            throw error
        }
    }

    func upload(_ source: URL, to path: [String], folder: UUID? = nil) async throws {
        let file = try FileHandle(forReadingFrom: source)
        defer { try? file.close() }
        try await upload(file, to: path, folder: folder)
    }

    func upload(_ file: FileHandle, to path: [String], folder: UUID?) async throws {
        let length = try file.seekToEnd()
        guard let size = Int64(exactly: length) else { throw FileTransferError.invalidResponse }
        try file.seek(toOffset: 0)
        guard case .ok = try await streamUpload(size: size, opening: .openWrite(path: path, size: size), folder: folder, read: { _, count in
            try file.read(upToCount: count)
        }) else { throw FileTransferError.invalidResponse }
    }

    func uploadTerminalImage(_ png: Data) async throws -> String {
        guard png.count <= Self.maximumTerminalImageBytes else { throw FileTransferError.imageTooLarge }
        guard png.starts(with: Self.pngSignature) else { throw FileTransferError.invalidResponse }
        let size = Int64(png.count)
        let response = try await streamUpload(size: size, opening: .openTerminalImage(size: size)) { offset, count in
            let start = png.startIndex + Int(offset)
            return png.subdata(in: start..<(start + count))
        }
        guard case let .savedTerminalImage(path) = response, Self.validTerminalImagePath(path) else { throw FileTransferError.invalidResponse }
        return path
    }

    nonisolated static func validTerminalImagePath(_ path: String) -> Bool {
        let separator = UInt8(ascii: "/")
        guard path.utf8.first == separator, path.utf8.count < Int(PATH_MAX),
              path.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else { return false }
        let components = path.utf8.dropFirst().split(separator: separator, omittingEmptySubsequences: false)
            .map { String(decoding: $0, as: UTF8.self) }
        guard components.allSatisfy(validComponent), let name = components.last,
              name.hasPrefix("JIKA-"), name.hasSuffix(".png") else { return false }
        return UUID(uuidString: String(name.dropFirst(5).dropLast(4))) != nil
    }

    private func streamUpload(size: Int64, opening: FileTransferRequest, folder: UUID? = nil,
                              read: (Int64, Int) throws -> Data?) async throws -> FileTransferResponse {
        let op: UUID
        if case .openTerminalImage = opening { op = try start(.terminalImage) }
        else { op = try start(.write, folder: folder) }
        do {
            guard case .ok = try await request(opening, for: op) else {
                throw FileTransferError.invalidResponse
            }
            var sent: Int64 = 0
            progress = FileTransferProgress(direction: .upload, transferredBytes: sent, totalBytes: size)
            while sent < size {
                var chunks: [FileTransferRequest] = []
                var offset = sent
                while chunks.count < Self.maximumChunkWindow && offset < size {
                    let count = Int(min(Int64(Self.chunkSize), size - offset))
                    guard let data = try read(offset, count), !data.isEmpty, data.count <= count else {
                        throw FileTransferError.invalidResponse
                    }
                    chunks.append(.write(data))
                    offset += Int64(data.count)
                }
                for response in try await requestBatch(chunks, for: op) {
                    guard case .ok = response else { throw FileTransferError.invalidResponse }
                }
                sent = offset
                progress = FileTransferProgress(direction: .upload, transferredBytes: sent, totalBytes: size)
            }
            let response = try await request(.finish, for: op)
            complete(op)
            return response
        } catch {
            abort(op)
            throw error
        }
    }
}
