import Darwin
import Foundation

/// A grant belongs to a particular registered device. A replacement at the old path
/// must be explicitly selected before it can be shared.
struct MacSharedFolderGrant: Codable, Equatable {
    var access: FileTransferAccess
    let bookmark: Data
    let name: String
    let device: dev_t
    let inode: ino_t

    init(url: URL, access: FileTransferAccess) throws {
        let root = try SharedFileDescriptor(open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC))
        let info = try root.info()
        self.access = access
        bookmark = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        name = url.lastPathComponent.isEmpty ? "/" : url.lastPathComponent
        device = info.st_dev
        inode = info.st_ino
    }

    fileprivate func openRoot() throws -> SharedFileDescriptor {
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting],
                                 relativeTo: nil, bookmarkDataIsStale: &stale) else { throw FolderFailure.unavailable }
        let root = try SharedFileDescriptor(open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC))
        let info = try root.info()
        guard info.st_dev == device, info.st_ino == inode else { throw FolderFailure.unavailable }
        return root
    }
}

@MainActor
extension SessionModel {
    func sharedFolder(for peer: String) -> MacSharedFolderGrant? {
        terminalPerson(for: peer)?.devices.first(where: { $0.id == peer })?.fileShare
    }

    func setSharedFolder(_ url: URL, access: FileTransferAccess, for peer: String) throws {
        guard access != .off else { clearSharedFolder(for: peer); return }
        guard registeredPeerFingerprints.contains(peer) else { throw FolderFailure.unavailable }
        let grant = try MacSharedFolderGrant(url: url, access: access)
        updateReceiverDevice(peer) { $0.fileShare = grant }
        NotificationCenter.default.post(name: .fileTransferPermissionChanged, object: peer)
    }

    func changeSharedFolderAccess(_ access: FileTransferAccess, for peer: String) {
        guard access != .off else { clearSharedFolder(for: peer); return }
        guard var grant = sharedFolder(for: peer), grant.access != access else { return }
        grant.access = access
        updateReceiverDevice(peer) { $0.fileShare = grant }
        NotificationCenter.default.post(name: .fileTransferPermissionChanged, object: peer)
    }

    func clearSharedFolder(for peer: String) {
        updateReceiverDevice(peer) { $0.fileShare = nil }
        NotificationCenter.default.post(name: .fileTransferPermissionChanged, object: peer)
    }
}

@MainActor
final class MacFileTransferHost {
    private weak var session: SessionModel?
    private var worker: MacSharedFolderWorker?

    init(session: SessionModel) { self.session = session }

    func permission(for peer: String) -> (access: FileTransferAccess, rootName: String) {
        guard let session, session.registeredScreenPeer == peer, let grant = session.sharedFolder(for: peer) else {
            return (.off, "")
        }
        return (grant.access, grant.name)
    }

    func handle(_ request: FileTransferRequest, peer: String) async throws -> FileTransferResponse {
        guard let session, session.registeredScreenPeer == peer, let grant = session.sharedFolder(for: peer),
              grant.access != .off else { cancel(); throw FolderFailure.unavailable }
        if worker?.grant != grant { cancel(); worker = MacSharedFolderWorker(grant: grant) }
        guard let worker else { throw FolderFailure.unavailable }
        return try await worker.handle(request)
    }

    func cancel() {
        worker?.invalidate()
        worker = nil
    }

    deinit { worker?.invalidate() }
}

private enum FolderFailure: LocalizedError {
    case unavailable, invalidRequest, changed, exists, io
    var errorDescription: String? {
        switch self {
        case .unavailable: L("共有フォルダを開けません。Macでフォルダと許可を確認してください。")
        case .invalidRequest: L("ファイル転送の要求が無効です。")
        case .changed: L("転送中にファイルのサイズが変わりました。")
        case .exists: L("同じ名前のファイルまたはフォルダがあります。")
        case .io: L("ファイルを読み書きできません。アクセス権と空き容量を確認してください。")
        }
    }
}

private final class SharedFileDescriptor {
    let fd: Int32
    init(_ fd: Int32) throws {
        guard fd >= 0 else { throw FolderFailure.io }
        self.fd = fd
    }
    deinit { Darwin.close(fd) }

    func info() throws -> stat {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw FolderFailure.io }
        return info
    }

    func directory(_ name: String) throws -> SharedFileDescriptor {
        try SharedFileDescriptor(openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC))
    }
}

private final class DirectoryListing {
    let dir: UnsafeMutablePointer<DIR>
    let path: [String]
    var offset = 0

    init(_ directory: SharedFileDescriptor, path: [String]) throws {
        // fdopendir takes ownership. Open "." to get an independent directory cursor.
        let fd = openat(directory.fd, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw FolderFailure.io }
        guard let dir = fdopendir(fd) else { Darwin.close(fd); throw FolderFailure.io }
        self.dir = dir
        self.path = path
    }

    deinit { closedir(dir) }

    func nextPage() throws -> FileTransferResponse {
        var entries: [FileTransferEntry] = []
        var encodedUpperBound = 0
        // Inspect a bounded number of directory records even if most aren't shareable.
        for _ in 0..<192 {
            errno = 0
            guard let record = readdir(dir) else {
                guard errno == 0 else { throw FolderFailure.io }
                return .listing(entries, next: nil)
            }
            offset += 1
            let name = withUnsafePointer(to: &record.pointee.d_name) {
                String(validatingUTF8: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self))
            }
            guard let name, MacSharedFolderWorker.validName(name) else { continue }
            var info = stat()
            guard fstatat(dirfd(dir), name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            let type = info.st_mode & S_IFMT
            guard type == S_IFDIR || type == S_IFREG else { continue }
            entries.append(.init(name: name, isDirectory: type == S_IFDIR, size: type == S_IFDIR ? 0 : info.st_size))
            // JSON can encode each control byte in a filename as six ASCII bytes.
            encodedUpperBound += 96 + name.utf8.count * 6
            if entries.count == 60 || encodedUpperBound >= 48 * 1024 { break }
        }
        return .listing(entries, next: offset)
    }
}

private final class UploadFile {
    let parent: SharedFileDescriptor
    let target: String
    let temporary = MacSharedFolderWorker.temporaryPrefix + UUID().uuidString
    let file: SharedFileDescriptor
    let size: Int64
    var written: Int64 = 0
    var committed = false

    init(parent: SharedFileDescriptor, name: String, size: Int64) throws {
        self.parent = parent
        target = name
        self.size = size
        var info = stat()
        if fstatat(parent.fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 { throw FolderFailure.exists }
        guard errno == ENOENT else { throw FolderFailure.io }
        file = try SharedFileDescriptor(openat(parent.fd, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600))
    }

    deinit { if !committed { unlinkat(parent.fd, temporary, 0) } }
}

final class MacSharedFolderWorker: @unchecked Sendable {
    static let temporaryPrefix = ".jika-upload-"
    let grant: MacSharedFolderGrant
    private let queue = DispatchQueue(label: "JIKA.FileTransfer.Folder", qos: .utility)
    // Serialize revocation with the single atomic publish of a completed upload.
    private let lock = NSLock()
    private var invalidated = false
    private var root: SharedFileDescriptor?
    private var listing: DirectoryListing?
    private var download: SharedFileDescriptor?
    private var downloadSize: Int64 = 0
    private var bytesRemaining: Int64 = 0
    private var upload: UploadFile?

    init(grant: MacSharedFolderGrant) { self.grant = grant }

    func invalidate() {
        lock.withLock { invalidated = true }
        queue.async { self.reset(); self.root = nil }
    }

    private func reset() { listing = nil; download = nil; upload = nil; bytesRemaining = 0 }

    func handle(_ request: FileTransferRequest) async throws -> FileTransferResponse {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    guard !self.lock.withLock({ self.invalidated }), self.grant.access != .off else { throw FolderFailure.unavailable }
                    let response = try self.process(request)
                    guard !self.lock.withLock({ self.invalidated }) else { throw FolderFailure.unavailable }
                    continuation.resume(returning: response)
                } catch {
                    self.reset()
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    fileprivate static func validName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.utf8.contains(0) &&
            name.utf8.count <= 1024 && !name.lowercased().hasPrefix(temporaryPrefix)
    }

    private func directory(_ path: [String]) throws -> SharedFileDescriptor {
        guard path.count <= 128, path.allSatisfy(Self.validName) else { throw FolderFailure.invalidRequest }
        if root == nil { root = try grant.openRoot() }
        guard let root else { throw FolderFailure.unavailable }
        return try path.reduce(root) { try $0.directory($1) }
    }

    private func parent(_ path: [String]) throws -> (SharedFileDescriptor, String) {
        guard let name = path.last, Self.validName(name) else { throw FolderFailure.invalidRequest }
        return (try directory(Array(path.dropLast())), name)
    }

    private func process(_ request: FileTransferRequest) throws -> FileTransferResponse {
        switch request {
        case let .list(path, offset):
            guard upload == nil, download == nil else { throw FolderFailure.invalidRequest }
            if offset == 0 { listing = try DirectoryListing(directory(path), path: path) }
            guard let listing, listing.path == path, offset == listing.offset else { throw FolderFailure.invalidRequest }
            let response = try listing.nextPage()
            if case .listing(_, next: nil) = response { self.listing = nil }
            return response
        case let .openRead(path):
            guard download == nil, upload == nil else { throw FolderFailure.invalidRequest }
            listing = nil
            let (parent, name) = try parent(path)
            var candidate = stat()
            guard fstatat(parent.fd, name, &candidate, AT_SYMLINK_NOFOLLOW) == 0,
                  candidate.st_mode & S_IFMT == S_IFREG else { throw FolderFailure.io }
            let file = try SharedFileDescriptor(openat(parent.fd, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC))
            let info = try file.info()
            guard info.st_mode & S_IFMT == S_IFREG else { throw FolderFailure.io }
            download = file
            downloadSize = info.st_size
            bytesRemaining = info.st_size
            return .opened(size: bytesRemaining)
        case .read:
            guard let download else { throw FolderFailure.invalidRequest }
            let length = Int(min(Int64(FileTransferSession.chunkSize), bytesRemaining))
            if length == 0 { return .chunk(Data()) }
            var data = Data(count: length)
            var count: Int
            repeat {
                count = data.withUnsafeMutableBytes { Darwin.read(download.fd, $0.baseAddress, length) }
            } while count < 0 && errno == EINTR
            guard count > 0 else { throw count == 0 ? FolderFailure.changed : FolderFailure.io }
            bytesRemaining -= Int64(count)
            data.count = count
            return .chunk(data)
        case let .openWrite(path, size):
            guard grant.access == .readWrite, size >= 0, download == nil, upload == nil else { throw FolderFailure.invalidRequest }
            listing = nil
            let (parent, name) = try parent(path)
            upload = try UploadFile(parent: parent, name: name, size: size)
            return .ok
        case let .write(data):
            guard let upload, !data.isEmpty, data.count <= FileTransferSession.chunkSize,
                  Int64(data.count) <= upload.size - upload.written else { throw FolderFailure.invalidRequest }
            try data.withUnsafeBytes { buffer in
                guard let start = buffer.baseAddress else { throw FolderFailure.invalidRequest }
                var offset = 0
                while offset < buffer.count {
                    let count = Darwin.write(upload.file.fd, start.advanced(by: offset), buffer.count - offset)
                    if count < 0, errno == EINTR { continue }
                    guard count > 0 else { throw FolderFailure.io }
                    offset += count
                }
            }
            upload.written += Int64(data.count)
            return .ok
        case .finish:
            defer { reset() }
            if let upload {
                guard upload.written == upload.size else { throw FolderFailure.changed }
                try lock.withLock {
                    guard !invalidated else { throw FolderFailure.unavailable }
                    guard renameatx_np(upload.parent.fd, upload.temporary, upload.parent.fd, upload.target, UInt32(RENAME_EXCL)) == 0
                    else { throw errno == EEXIST ? FolderFailure.exists : FolderFailure.io }
                    upload.committed = true
                }
            } else {
                guard let download, bytesRemaining == 0 else { throw FolderFailure.invalidRequest }
                guard try download.info().st_size == downloadSize else { throw FolderFailure.changed }
            }
            return .ok
        case .cancel:
            reset()
            return .ok
        }
    }
}
