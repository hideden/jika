import CoreServices
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// A grant belongs to a particular registered device. A replacement at the old path
/// must be explicitly selected before it can be shared.
struct MacSharedFolderGrant: Codable, Equatable {
    var access: FileTransferAccess
    let bookmark: Data
    let name: String
    let selectedPath: String?
    let device: dev_t
    let inode: ino_t

    init(url: URL, access: FileTransferAccess) throws {
        // Resolve aliases such as /tmp only at explicit selection. Requests still walk from the pinned directory descriptor.
        guard url.isFileURL, let resolved = realpath(url.path, nil) else { throw FolderFailure.unavailable }
        defer { free(resolved) }
        let canonical = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
        let root = try SharedFileDescriptor(open(resolved, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC))
        let info = try root.info()
        self.access = access
        bookmark = try canonical.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        name = url.lastPathComponent.isEmpty ? "/" : url.lastPathComponent
        selectedPath = try? root.path()
        device = info.st_dev
        inode = info.st_ino
    }

    func openExportFile(_ components: [String]) throws -> FileHandle {
        guard let name = components.last, components.count <= 128,
              components.allSatisfy(MacSharedFolderWorker.validName) else { throw FolderFailure.invalidRequest }
        let parent = try components.dropLast().reduce(openRoot()) { try $0.directory($1) }
        let fd = openat(parent.fd, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw FolderFailure.io }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { close(fd); throw FolderFailure.io }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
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
    func sharedFolders(for peer: String) -> [MacSharedFolderGrant] {
        terminalPerson(for: peer)?.devices.first(where: { $0.id == peer })?.sharedFolders ?? []
    }

    func sharedFolder(for peer: String) -> MacSharedFolderGrant? {
        sharedFolders(for: peer).first
    }

    func setSharedFolder(_ url: URL, access: FileTransferAccess, for peer: String) throws {
        if access == .off {
            guard clearSharedFolder(for: peer) else { throw FolderFailure.unavailable }
            return
        }
        try setSharedFolders([MacSharedFolderGrant(url: url, access: access)], for: peer)
    }

    func setSharedFolders(_ folders: [MacSharedFolderGrant], for peer: String,
                          replacing previous: [MacSharedFolderGrant]? = nil) throws {
        var unique: [MacSharedFolderGrant] = []
        for folder in folders where !unique.contains(where: { $0.device == folder.device && $0.inode == folder.inode }) {
            unique.append(folder)
        }
        guard unique.count <= FileTransferFrame.maximumSharedFolders else { throw FolderFailure.tooManyFolders }
        if let access = unique.first?.access {
            guard access != .off, unique.allSatisfy({ $0.access == access }) else { throw FolderFailure.invalidRequest }
        }
        var matched = false
        guard registeredPeerFingerprints.contains(peer), updateReceiverDevice(peer, change: { device in
            guard previous == nil || device.sharedFolders == previous else { return }
            matched = true
            device.sharedFolders = unique
        }), matched else { throw FolderFailure.unavailable }
        NotificationCenter.default.post(name: .fileTransferPermissionChanged, object: peer)
    }

    func changeSharedFolderAccess(_ access: FileTransferAccess, for peer: String) {
        guard access != .off else { clearSharedFolder(for: peer); return }
        guard updateReceiverDevice(peer, change: { device in
            device.sharedFolders = device.sharedFolders.map { original in
                var folder = original
                folder.access = access
                return folder
            }
        }) else { return }
        NotificationCenter.default.post(name: .fileTransferPermissionChanged, object: peer)
    }

    @discardableResult
    func clearSharedFolder(for peer: String) -> Bool {
        (try? setSharedFolders([], for: peer)) != nil
    }
}

@MainActor
final class MacFileTransferHost {
    private weak var session: SessionModel?
    private var worker: MacSharedFolderWorker?

    init(session: SessionModel) { self.session = session }

    func sharedFolders(for peer: String) -> [MacSharedFolderGrant] {
        guard let session, session.registeredScreenPeer == peer else { return [] }
        return session.sharedFolders(for: peer).filter { $0.access != .off }
    }

    func terminalPaths(for grant: MacSharedFolderGrant) -> [String] {
        guard let path = try? grant.openRoot().path() else { return [] }
        // macOS exposes paths such as /var and /tmp both with and without /private.
        guard path.hasPrefix("/private/") else { return [path] }
        let alias = String(path.dropFirst("/private".count))
        guard let descriptor = try? SharedFileDescriptor(open(alias, O_RDONLY | O_DIRECTORY | O_CLOEXEC)),
              let info = try? descriptor.info(), info.st_dev == grant.device, info.st_ino == grant.inode else { return [path] }
        return [path, alias]
    }

    var terminalImageAllowed: Bool {
        guard let session, let peer = session.registeredScreenPeer else { return false }
        return session.allowRemoteTerminalInput && session.receiverServices(for: peer).terminalImagePasteAllowed
    }

    func handle(_ request: FileTransferRequest, peer: String, folder: MacSharedFolderGrant?) async throws -> FileTransferResponse {
        guard let session, session.registeredScreenPeer == peer else { throw FolderFailure.unavailable }
        if let folder {
            guard sharedFolders(for: peer).contains(folder) else { cancel(); throw FolderFailure.unavailable }
            if worker?.grant != folder { cancel(); worker = MacSharedFolderWorker(grant: folder) }
        } else {
            guard terminalImageAllowed else { cancel(); throw FolderFailure.unavailable }
            if worker == nil {
                worker = try MacSharedFolderWorker(terminalImageDirectory: MacTerminalClipboard.imageDirectory())
            }
        }
        guard let worker else { throw FolderFailure.unavailable }
        return try await worker.handle(request, gatekeeper: session.checksPeerFilesWithGatekeeper)
    }

    func cancel() {
        worker?.invalidate()
        worker = nil
    }

    deinit { worker?.invalidate() }
}

private enum FolderFailure: LocalizedError {
    case unavailable, invalidRequest, changed, exists, io, tooManyFolders
    var errorDescription: String? {
        switch self {
        case .unavailable: L("files.folder.open.failed")
        case .invalidRequest: L("files.transfer.request.invalid")
        case .changed: L("files.transfer.size.changed")
        case .exists: L("files.name.exists")
        case .io: L("files.io.failed")
        case .tooManyFolders: L("files.folder.share.limit")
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

    func path() throws -> String {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        return try buffer.withUnsafeMutableBufferPointer { output in
            guard let start = output.baseAddress, fcntl(fd, F_GETPATH, start) == 0,
                  let path = String(validatingUTF8: start) else { throw FolderFailure.unavailable }
            return path
        }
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
            entries.append(.init(name: name, isDirectory: type == S_IFDIR, size: type == S_IFDIR ? 0 : info.st_size,
                                 modified: Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec))))
            // JSON can encode each control byte in a filename as six ASCII bytes.
            encodedUpperBound += 128 + name.utf8.count * 6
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
    let isTerminalImage: Bool
    var written: Int64 = 0
    var committed = false

    init(parent: SharedFileDescriptor, name: String, size: Int64, isTerminalImage: Bool = false) throws {
        self.parent = parent
        target = name
        self.size = size
        self.isTerminalImage = isTerminalImage
        var info = stat()
        if fstatat(parent.fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 { throw FolderFailure.exists }
        guard errno == ENOENT else { throw FolderFailure.io }
        let mode = isTerminalImage ? O_RDWR : O_WRONLY
        file = try SharedFileDescriptor(openat(parent.fd, temporary, mode | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600))
    }

    func validateTerminalPNG() throws {
        // Decode from the already-open temporary file before publishing its name.
        let handle = FileHandle(fileDescriptor: file.fd, closeOnDealloc: false)
        try handle.seek(toOffset: 0)
        guard let data = try handle.readToEnd(), data.count == size, Self.hasCompletePNGContainer(data),
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetType(source) == UTType.png.identifier as CFString, CGImageSourceGetCount(source) == 1,
              CGImageSourceGetStatus(source) == .statusComplete,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, width > 0,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, height > 0,
              width <= TerminalClipboardImage.maximumPixels / height else { throw FolderFailure.invalidRequest }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceThumbnailMaxPixelSize: 32, kCGImageSourceShouldCacheImmediately: true]
        guard CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) != nil,
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { throw FolderFailure.invalidRequest }
    }

    // ImageIO can decode the first image even if another payload follows its IEND chunk.
    private static func hasCompletePNGContainer(_ data: Data) -> Bool {
        guard data.starts(with: FileTransferSession.pngSignature) else { return false }
        return data.withUnsafeBytes { bytes in
            var offset = FileTransferSession.pngSignature.count
            while bytes.count - offset >= 12 {
                let length = Int(UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
                guard length <= bytes.count - offset - 12 else { return false }
                let type = UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: offset + 4, as: UInt32.self))
                offset += 12 + length
                if type == 0x49454E44 { // IEND
                    return length == 0 && offset == bytes.count
                }
            }
            return false
        }
    }

    /// Marks a file from the connected device so Gatekeeper checks it before it first opens.
    func markForGatekeeper() {
        // Best effort. A volume without extended attributes still takes the upload.
        guard let path = try? file.path() else { return }
        GatekeeperCheck.mark(URL(fileURLWithPath: path))
    }

    deinit { if !committed { unlinkat(parent.fd, temporary, 0) } }
}

/// Gives a finished temporary file its final name without replacing an existing item.
enum ExclusiveRename {
    /// Takes the arguments of `renameat` and returns 0 or an errno value.
    typealias Call = (_ fromDir: Int32, _ from: String, _ toDir: Int32, _ to: String) -> Int32
    static let atomic: Call = { renameatx_np($0, $1, $2, $3, UInt32(RENAME_EXCL)) == 0 ? 0 : errno }
    static let hardLink: Call = { linkat($0, $1, $2, $3, 0) == 0 ? 0 : errno }

    static func move(_ fromDir: Int32, _ from: String, _ toDir: Int32, _ to: String,
                     rename: Call = ExclusiveRename.atomic, link: Call = ExclusiveRename.hardLink) -> Int32 {
        var code = rename(fromDir, from, toDir, to)
        // Only a volume without RENAME_EXCL, such as exFAT, takes the fallbacks below.
        guard code == ENOTSUP else { return code }
        // A hard link is also atomic and fails if the name exists.
        code = link(fromDir, from, toDir, to)
        if code == 0 { unlinkat(fromDir, from, 0) }
        guard code != 0, code != EEXIST else { return code }
        // No hard links either. Claim the name with an empty file, then replace only that placeholder.
        let placeholder = openat(toDir, to, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard placeholder >= 0 else { return errno }
        close(placeholder)
        guard renameat(fromDir, from, toDir, to) != 0 else { return 0 }
        code = errno
        unlinkat(toDir, to, 0)
        return code
    }
}

final class MacSharedFolderWorker: @unchecked Sendable {
    static let temporaryPrefix = ".jika-upload-"
    let grant: MacSharedFolderGrant?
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
    // Replaceable so a test can stand in for a volume without RENAME_EXCL.
    var renameExclusive = ExclusiveRename.atomic

    init(grant: MacSharedFolderGrant) { self.grant = grant }

    init(terminalImageDirectory: URL) throws {
        grant = nil
        root = try SharedFileDescriptor(open(terminalImageDirectory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC))
    }

    func invalidate() {
        lock.withLock { invalidated = true }
        queue.async { self.reset(); self.root = nil }
    }

    private func reset() { listing = nil; download = nil; upload = nil; bytesRemaining = 0 }

    /// `gatekeeper` says whether a finished upload gets Gatekeeper's mark. The device's setting is read for each
    /// request, so turning it off applies to the next file that completes.
    func handle(_ request: FileTransferRequest, gatekeeper: Bool = true) async throws -> FileTransferResponse {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    guard !self.lock.withLock({ self.invalidated }), self.grant?.access != .off else { throw FolderFailure.unavailable }
                    let response = try self.process(request, gatekeeper: gatekeeper)
                    guard !self.lock.withLock({ self.invalidated }) else { throw FolderFailure.unavailable }
                    continuation.resume(returning: response)
                } catch {
                    self.reset()
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    static func validName(_ name: String) -> Bool {
        FileTransferSession.validComponent(name) && !name.lowercased().utf8.starts(with: temporaryPrefix.utf8)
    }

    private func directory(_ path: [String]) throws -> SharedFileDescriptor {
        guard let grant, path.count <= 128, path.allSatisfy(Self.validName) else { throw FolderFailure.invalidRequest }
        if root == nil { root = try grant.openRoot() }
        guard let root else { throw FolderFailure.unavailable }
        return try path.reduce(root) { try $0.directory($1) }
    }

    private func parent(_ path: [String]) throws -> (SharedFileDescriptor, String) {
        guard let name = path.last, Self.validName(name) else { throw FolderFailure.invalidRequest }
        return (try directory(Array(path.dropLast())), name)
    }

    private func process(_ request: FileTransferRequest, gatekeeper: Bool) throws -> FileTransferResponse {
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
            guard grant?.access == .readWrite, size >= 0, download == nil, upload == nil else { throw FolderFailure.invalidRequest }
            listing = nil
            let (parent, name) = try parent(path)
            upload = try UploadFile(parent: parent, name: name, size: size)
            return .ok
        case let .openTerminalImage(size):
            guard grant == nil, let root, (Int64(FileTransferSession.pngSignature.count)...Int64(FileTransferSession.maximumTerminalImageBytes)).contains(size),
                  download == nil, upload == nil else { throw FolderFailure.invalidRequest }
            listing = nil
            let name = "JIKA-\(UUID().uuidString).png"
            upload = try UploadFile(parent: root, name: name, size: size, isTerminalImage: true)
            return .ok
        case let .write(data):
            guard let upload, !data.isEmpty, data.count <= FileTransferSession.chunkSize,
                  Int64(data.count) <= upload.size - upload.written else { throw FolderFailure.invalidRequest }
            if upload.isTerminalImage, upload.written < Int64(FileTransferSession.pngSignature.count) {
                let expected = FileTransferSession.pngSignature.dropFirst(Int(upload.written)).prefix(data.count)
                guard data.starts(with: expected) else { throw FolderFailure.invalidRequest }
            }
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
                // Terminal images stay unmarked. They are validated PNGs that tools read by path.
                if upload.isTerminalImage { try upload.validateTerminalPNG() } else if gatekeeper { upload.markForGatekeeper() }
                return try lock.withLock {
                    guard !invalidated else { throw FolderFailure.unavailable }
                    var response = FileTransferResponse.ok
                    if upload.isTerminalImage {
                        let path = (try upload.parent.path() as NSString).appendingPathComponent(upload.target)
                        guard FileTransferSession.validTerminalImagePath(path) else { throw FolderFailure.invalidRequest }
                        response = .savedTerminalImage(path: path)
                    }
                    let dir = upload.parent.fd
                    let code = ExclusiveRename.move(dir, upload.temporary, dir, upload.target, rename: renameExclusive)
                    guard code == 0 else { throw code == EEXIST ? FolderFailure.exists : FolderFailure.io }
                    upload.committed = true
                    return response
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
