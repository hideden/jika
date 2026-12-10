import AppKit
import Darwin

enum MacFileReturnFrame: Codable {
    case supported
    case offer(id: UUID, name: String, size: Int64)
    case cancel(id: UUID)
    case result(id: UUID, error: String?)
}

/// A one-use read grant for the descriptor opened by the CLI. It exposes no directory.
@MainActor
final class MacOfferedFile {
    let id = UUID()
    let name: String
    let size: Int64
    private let file: FileHandle
    private var operation: UUID?
    private var remaining: Int64
    private(set) var finished = false
    private(set) var lastActivity = ContinuousClock.now
    var receipt: Result<Void, Error>?

    init(file: FileHandle, name: String, size: Int64) {
        self.file = file
        self.name = name
        self.size = size
        remaining = size
    }

    func read(_ request: FileTransferRequest, operation op: UUID) throws -> FileTransferResponse {
        guard !finished, receipt == nil else { throw FileTransferError.unavailable }
        lastActivity = .now
        switch request {
        case .openRead(let path) where operation == nil && path == [name]:
            try file.seek(toOffset: 0)
            operation = op
            return .opened(size: size)
        case .read where operation == op && remaining > 0:
            let count = Int(min(remaining, Int64(FileTransferSession.chunkSize)))
            guard let bytes = try file.read(upToCount: count), !bytes.isEmpty else { throw FileTransferError.invalidResponse }
            remaining -= Int64(bytes.count)
            return .chunk(bytes)
        case .finish where operation == op && remaining == 0:
            finished = true
            return .ok
        default:
            throw FileTransferError.invalidResponse
        }
    }
}

@MainActor
final class MacFileReturns {
    private weak var session: SessionModel?
    private(set) var supported = false
    private(set) var sending: MacOfferedFile?
    private(set) var receivingID: UUID?
    private var receiver: Task<Void, Never>?
    var chooseDestination: @MainActor (_ name: String, _ size: Int64, _ peer: String) async -> URL? = chooseSaveLocation

    init(session: SessionModel?) { self.session = session }

    func disconnect() {
        supported = false
        sending = nil
        receivingID = nil
        receiver?.cancel()
        receiver = nil
    }

    func send(_ file: FileHandle, name: String, size: Int64, check: () throws -> Void) async throws {
        try check()
        guard supported, let session, let peer = session.registeredScreenPeer else { throw FileTransferError.unavailable }
        guard sending == nil else { throw FileTransferError.busy }
        let connection = session.connectedAt
        let offer = MacOfferedFile(file: file, name: name, size: size)
        sending = offer
        defer { if sending === offer { sending = nil } }
        do {
            try await session.transport.sendFileFrame(.fileReturn(.offer(id: offer.id, name: name, size: size)))
            while true {
                try check()
                guard sending === offer, session.registeredScreenPeer == peer else { throw FileTransferError.unavailable }
                if let receipt = offer.receipt { return try receipt.get() }
                guard ContinuousClock.now - offer.lastActivity < .seconds(120) else { throw FileTransferError.timeout }
                try await Task.sleep(for: .milliseconds(100))
            }
        } catch {
            if sending === offer, session.registeredScreenPeer == peer {
                sending = nil
                // The CLI can disappear while the other Mac's save panel is open.
                // A cancelled task cannot write to the transport itself.
                await Task { @MainActor in
                    guard session.connectedAt == connection, session.registeredScreenPeer == peer else { return }
                    try? await session.transport.sendFileFrame(.fileReturn(.cancel(id: offer.id)))
                }.value
            }
            throw error
        }
    }

    func offerPreview(_ file: FileHandle, name: String, size: Int64, present: (MacOfferedFile) async throws -> Void) async throws {
        guard sending == nil else { throw FileTransferError.busy }
        let offer = MacOfferedFile(file: file, name: name, size: size)
        sending = offer
        defer { if sending === offer { sending = nil } }
        try await present(offer)
        guard offer.finished else { throw FileTransferError.invalidResponse }
    }

    func receive(_ frame: MacFileReturnFrame, isViewer: Bool) {
        guard let session else { return }
        switch frame {
        case .supported:
            if session.registeredScreenPeer != nil { supported = true }
        case let .result(id, error):
            guard session.registeredScreenPeer != nil, let offer = sending, offer.id == id, offer.receipt == nil else { return }
            if let error { offer.receipt = .failure(FileTransferError.remote(CommandApprovalRequest.display(String(error.prefix(256))))) }
            else { offer.receipt = offer.finished ? .success(()) : .failure(FileTransferError.invalidResponse) }
        case .cancel(let id):
            if receivingID == id { receiver?.cancel() }
        case let .offer(id, name, size):
            guard isViewer, session.role == .mac, let peer = session.peerPublicKeys?.fingerprint else { return }
            guard receivingID != id else { return }
            guard receivingID == nil, size >= 0, FileTransferSession.validComponent(name) else {
                let error = receivingID == nil ? FileTransferError.invalidResponse : .busy
                Task { try? await session.transport.sendFileFrame(.fileReturn(.result(id: id, error: error.localizedDescription))) }
                return
            }
            receivingID = id
            receiver = Task {
                var failure: String?
                do { try await save(id: id, name: name, size: size, peer: peer, session: session) }
                catch { failure = error.localizedDescription }
                guard receivingID == id else { return }
                receivingID = nil
                receiver = nil
                try? await session.transport.sendFileFrame(.fileReturn(.result(id: id, error: failure)))
            }
        }
    }

    private func save(id: UUID, name: String, size: Int64, peer: String, session: SessionModel) async throws {
        let connection = session.connectedAt
        func check() throws {
            try Task.checkCancellation()
            guard receivingID == id, session.phase == .connected, session.connectedAt == connection,
                  session.peerPublicKeys?.fingerprint == peer, session.registeredPeerFingerprints.contains(peer) else {
                throw FileTransferError.unavailable
            }
        }
        try check()
        let peerName = session.peerDisplayName ?? session.rememberedDisplayName(for: peer) ?? peer
        guard let destination = await chooseDestination(name, size, peerName) else { throw MCPFailure(L("command.declined")) }
        try check()
        let fm = FileManager.default
        let replacing = fm.fileExists(atPath: destination.path)
        let staging = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination, create: true)
        defer { try? fm.removeItem(at: staging) }
        let temp = staging.appendingPathComponent("contents")
        try await session.files.download([name], to: temp, maximumSize: size, folder: id)
        try check()
        let length = try temp.resourceValues(forKeys: [.fileSizeKey]).fileSize
        guard length.map(Int64.init) == size else { throw FileTransferError.invalidResponse }
        let code = replacing ? (renamex_np(temp.path, destination.path, 0) == 0 ? 0 : errno)
            : ExclusiveRename.move(AT_FDCWD, temp.path, AT_FDCWD, destination.path)
        guard code == 0 else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
    }

    private static func chooseSaveLocation(_ name: String, _ size: Int64, _ peer: String) async -> URL? {
        guard !Task.isCancelled else { return nil }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = CommandApprovalRequest.display(name)
        let bytes = ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
        panel.message = String(format: L("command.receive.file"), CommandApprovalRequest.display(peer), bytes)
        NSApp.activate()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                panel.begin { response in continuation.resume(returning: response == .OK ? panel.url : nil) }
            }
        } onCancel: {
            Task { @MainActor in panel.cancel(nil) }
        }
    }
}
