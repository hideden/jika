import Darwin
import Foundation

@MainActor
final class MCPListener {
    private let service: MacMCPService
    private var listener: DispatchSourceRead?
    private var clients: [UUID: MCPClient] = [:]
    private let path: String

    init(service: MacMCPService, path: String = MCPSocket.path(for: Bundle.main.bundleIdentifier ?? "JIKA")) {
        self.service = service
        self.path = path
    }

    func stop() {
        listener?.cancel()
        listener = nil
        for client in Array(clients.values) { client.closeClient() }
    }

    func start() throws {
        let fd = try MCPSocket.newSocket()
        do {
            // Only remove a stale socket after taking the per-build listener lock.
            let lock = open(path + ".lock", O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard lock >= 0 else { throw POSIXError(.EACCES) }
            var installed = false
            defer { if !installed { close(lock) } }
            guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw POSIXError(.EADDRINUSE) }
            unlink(path)
            _ = try MCPSocket.endpoint(path: path) { Darwin.bind(fd, $0, $1) }
            guard chmod(path, 0o600) == 0, listen(fd, 8) == 0,
                  fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw POSIXError(.EIO) }
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
            source.setEventHandler { [weak self] in self?.acceptClient(fd) }
            source.setCancelHandler { [path] in unlink(path); close(fd); close(lock) }
            installed = true
            listener = source
            source.resume()
        } catch { close(fd); throw error }
    }

    private func acceptClient(_ listenerFD: Int32) {
        let fd = accept(listenerFD, nil, nil)
        guard fd >= 0 else { return }
        guard clients.count < 16, MCPSocket.sameUser(fd) else { close(fd); return }
        MCPSocket.protect(fd)
        _ = fcntl(fd, F_SETFL, 0)
        let id = UUID()
        let client = MCPClient(id: id, fd: fd, service: service) { [weak self] in self?.clients[id] = nil }
        clients[id] = client
        client.start()
    }
}
