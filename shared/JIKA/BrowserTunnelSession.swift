import Combine
import Foundation
import Network

// The channel is ordered and reliable. Each stream may have only a small window
// of unread data in either direction; a read returns one unit of credit.
enum BrowserTunnelFrame: Codable {
    static let maximumBytes = 20 * 1024

    case permission(grant: UUID?, secureLoopback: Bool? = nil, authorities: [Data]? = nil)
    case open(id: UUID, grant: UUID, host: String, port: UInt16)
    case openSecureLoopback(id: UUID, grant: UUID, host: String, port: UInt16)
    case opened(id: UUID)
    case data(id: UUID, bytes: Data)
    case consumed(id: UUID)
    case finish(id: UUID)
    case reset(id: UUID)
}

extension Notification.Name {
    static let browserPermissionChanged = Notification.Name("JIKABrowserPermissionChanged")
}

@MainActor
final class BrowserTunnelStream {
    static let chunkSize = 12 * 1024
    static let window = 6

    let id: UUID
    var onClose: (() -> Void)?

    private let send: (BrowserTunnelFrame) async throws -> Void
    private let remove: (BrowserTunnelStream) -> Void
    private var ready = false
    private var closed = false
    private var localFinished = false
    private var remoteFinished = false
    private var writing = false
    private var outstanding = 0
    private var buffered: [Data] = []
    private var readyWaiters: [CheckedContinuation<Void, Error>] = []
    private var reader: CheckedContinuation<Void, Error>?
    private var writer: CheckedContinuation<Void, Error>?

    init(id: UUID, send: @escaping (BrowserTunnelFrame) async throws -> Void,
         remove: @escaping (BrowserTunnelStream) -> Void) {
        self.id = id
        self.send = send
        self.remove = remove
    }

    fileprivate func waitUntilReady() async throws {
        guard !closed else { throw URLError(.networkConnectionLost) }
        if !ready {
            try await wait { readyWaiters.append($0) }
        }
    }

    private func wait(_ register: (CheckedContinuation<Void, Error>) -> Void) async throws {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation(register)
            guard !closed else { throw URLError(.networkConnectionLost) }
        } onCancel: {
            Task { @MainActor in self.close() }
        }
    }

    fileprivate func didOpen() {
        guard !closed, !ready else { return }
        ready = true
        let waiters = readyWaiters
        readyWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    func read() async throws -> Data? {
        try await waitUntilReady()
        guard reader == nil else { throw URLError(.cannotDecodeContentData) }
        while buffered.isEmpty {
            guard !closed else { throw URLError(.networkConnectionLost) }
            if remoteFinished { return nil }
            try await wait { reader = $0 }
        }
        let chunk = buffered.removeFirst()
        try await send(.consumed(id: id))
        return chunk
    }

    func write(_ data: Data) async throws {
        try await waitUntilReady()
        guard !writing, !localFinished else { throw URLError(.cannotWriteToFile) }
        writing = true
        defer { writing = false }
        var offset = data.startIndex
        while offset < data.endIndex {
            if outstanding >= Self.window {
                try await wait { writer = $0 }
            }
            guard !closed else { throw URLError(.networkConnectionLost) }
            let end = min(offset + Self.chunkSize, data.endIndex)
            outstanding += 1
            try await send(.data(id: id, bytes: data.subdata(in: offset..<end)))
            offset = end
        }
    }

    func finishWriting() async throws {
        try await waitUntilReady()
        guard !writing else { throw URLError(.cannotWriteToFile) }
        if localFinished { return }
        localFinished = true
        try await send(.finish(id: id))
    }

    fileprivate func didReceive(_ bytes: Data) {
        guard !closed, !remoteFinished, !bytes.isEmpty, bytes.count <= Self.chunkSize,
              buffered.count < Self.window else { close(); return }
        buffered.append(bytes)
        wakeReader()
    }

    fileprivate func didConsume() {
        guard outstanding > 0 else { close(); return }
        outstanding -= 1
        let pending = writer
        writer = nil
        pending?.resume()
    }

    fileprivate func didFinish() {
        remoteFinished = true
        wakeReader()
    }

    private func wakeReader() {
        let pending = reader
        reader = nil
        pending?.resume()
    }

    func close() {
        terminate(notifyPeer: !(localFinished && remoteFinished && buffered.isEmpty))
    }

    fileprivate func terminate(notifyPeer: Bool) {
        guard !closed else { return }
        closed = true
        remove(self)
        buffered.removeAll()
        let error = URLError(.networkConnectionLost)
        for waiter in readyWaiters { waiter.resume(throwing: error) }
        readyWaiters.removeAll()
        reader?.resume(throwing: error)
        reader = nil
        writer?.resume(throwing: error)
        writer = nil
        let callback = onClose
        onClose = nil
        callback?()
        if notifyPeer {
            let id = id, send = send
            Task { try? await send(.reset(id: id)) }
        }
    }
}

@MainActor
final class BrowserTunnelSession: ObservableObject {
    @Published private(set) var offeredAuthorities: [BrowserAuthority] = []
    @Published private(set) var allowed = false
    private static let maximumStreams = 24
    private weak var session: SessionModel?
    private var channelID: UUID?
    private var viewerRegistration: UUID?
    private var grant: UUID?
    private(set) var supportsSecureLoopback = false
    private var streams: [UUID: BrowserTunnelStream] = [:]
    private var opening: [UUID: Task<Void, Never>] = [:]
    #if os(macOS)
    private var lastOfferedRoots: [Data] = []
    private var permissionObserver: AnyCancellable?
    private let dial: @MainActor (String, UInt16, BrowserTunnelStream, Bool) async throws -> Void

    init(session: SessionModel, dial: @escaping @MainActor (String, UInt16, BrowserTunnelStream, Bool) async throws -> Void = {
        try await BrowserHostConnection.connect(host: $0, port: $1, stream: $2, tls: $3 ? NWProtocolTLS.Options() : nil)
    }) {
        self.session = session
        self.dial = dial
    }
    #else
    init(session: SessionModel) { self.session = session }
    #endif

    private var isViewer: Bool {
        guard let session, session.phase == .connected, !session.isGuestTerminal, session.isConnectingToPeer,
              let registration = session.browserDataStoreIdentifier else { return false }
        return channelID == nil || registration == viewerRegistration
    }

    func makeBookmarks() -> BrowserBookmarks {
        session?.makeBrowserBookmarks() ?? BrowserBookmarks()
    }

    // The Mac whose network the pages are opened from.
    var peerName: String? {
        guard let session else { return nil }
        return session.peerDisplayName ?? session.peerFingerprint.flatMap(session.rememberedDisplayName(for:))
    }

    var browserDataStoreIdentifier: UUID? {
        isViewer ? viewerRegistration : nil
    }

    var tabStore: BrowserTabStore? {
        guard let registration = browserDataStoreIdentifier,
              let store = session?.browserTabStore, store.registration == registration else { return nil }
        return store
    }

    func channelOpened() {
        guard channelID == nil else { return }
        if isViewer {
            viewerRegistration = session?.browserDataStoreIdentifier
            channelID = UUID()
            return
        }
        #if os(macOS)
        guard let peer = session?.registeredScreenPeer else { return }
        channelID = UUID()
        permissionObserver = NotificationCenter.default.publisher(for: .browserPermissionChanged)
            .sink { [weak self] notice in
                if let changed = notice.object as? String, changed != peer { return }
                self?.refreshPermission()
            }
        refreshPermission()
        #endif
    }

    func disconnected() {
        channelID = nil
        viewerRegistration = nil
        grant = nil
        supportsSecureLoopback = false
        allowed = false
        offeredAuthorities = []
        #if os(macOS)
        lastOfferedRoots = []
        permissionObserver = nil
        #endif
        stopStreams()
    }

    private func stopStreams() {
        for stream in Array(streams.values) { stream.terminate(notifyPeer: false) }
    }

    private func createStream(id: UUID, channel: UUID) -> BrowserTunnelStream {
        let stream = BrowserTunnelStream(id: id) { [weak self] frame in
            guard let self, channelID == channel, let session else { throw URLError(.networkConnectionLost) }
            try await session.transport.sendBrowserFrame(frame)
        } remove: { [weak self] stream in
            guard let self, streams[stream.id] === stream else { return }
            streams.removeValue(forKey: stream.id)
            opening.removeValue(forKey: stream.id)?.cancel()
        }
        streams[id] = stream
        return stream
    }

    private static func validTarget(host: String, port: UInt16) -> Bool {
        port != 0 && !host.isEmpty && host.utf8.count <= 253 &&
            host.utf8.allSatisfy {
                (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) ||
                $0 == 45 || $0 == 46 || $0 == 58 || $0 == 95
            }
    }

    // The ports WebKit refuses to load from (the Fetch standard's bad ports). A JIKA browser
    // never asks for one, so only a modified viewer could reach these non-web services.
    private static let nonWebPorts: Set<UInt16> = [
        1, 7, 9, 11, 13, 15, 17, 19, 20, 21, 22, 23, 25, 37, 42, 43, 53, 69, 77, 79, 87, 95, 101, 102, 103, 104,
        109, 110, 111, 113, 115, 117, 119, 123, 135, 137, 139, 143, 161, 179, 389, 427, 465, 512, 513, 514, 515,
        526, 530, 531, 532, 540, 548, 554, 556, 563, 587, 601, 636, 989, 990, 993, 995, 1719, 1720, 1723, 2049,
        3659, 4045, 5060, 5061, 6000, 6566, 6665, 6666, 6667, 6668, 6669, 6697, 10080
    ]

    static func relays(port: UInt16) -> Bool {
        port != 0 && !nonWebPorts.contains(port)
    }

    func open(host: String, port: UInt16, secureLoopback: Bool = false) async throws -> BrowserTunnelStream {
        guard isViewer, let channelID, let grant, let session, streams.count < Self.maximumStreams else {
            throw URLError(.cannotConnectToHost)
        }
        guard Self.validTarget(host: host, port: port) else { throw URLError(.badURL) }
        if secureLoopback, !supportsSecureLoopback { throw URLError(.unsupportedURL) }
        let id = UUID()
        let stream = createStream(id: id, channel: channelID)
        let timeout = Task { [weak stream] in
            do { try await Task.sleep(for: .seconds(20)) } catch { return }
            stream?.close()
        }
        defer { timeout.cancel() }
        do {
            return try await withTaskCancellationHandler {
                try Task.checkCancellation()
                let frame: BrowserTunnelFrame = secureLoopback ? .openSecureLoopback(id: id, grant: grant, host: host, port: port)
                                                              : .open(id: id, grant: grant, host: host, port: port)
                try await session.transport.sendBrowserFrame(frame)
                try await stream.waitUntilReady()
                try Task.checkCancellation()
                return stream
            } onCancel: {
                Task { @MainActor in stream.close() }
            }
        } catch {
            stream.close()
            throw error
        }
    }

    func receive(_ frame: BrowserTunnelFrame) {
        guard let channelID else { return }
        switch frame {
        case .permission(let token, let secureLoopback, let certificates):
            guard isViewer else { return }
            if token != grant { stopStreams() }
            grant = token
            supportsSecureLoopback = token != nil && secureLoopback == true
            offeredAuthorities = token == nil ? [] : BrowserAuthority.offered(certificates ?? [])
            allowed = token != nil
        case let .open(id, token, host, port), let .openSecureLoopback(id, token, host, port):
            #if os(macOS)
            guard !isViewer, let session, let peer = session.registeredScreenPeer,
                  token == grant, session.browserAllowed(for: peer) else { return }
            guard streams[id] == nil else { streams[id]?.close(); return }
            guard Self.validTarget(host: host, port: port), Self.relays(port: port),
                  streams.count < Self.maximumStreams else {
                Task { try? await session.transport.sendBrowserFrame(.reset(id: id)) }
                return
            }
            let stream = createStream(id: id, channel: channelID)
            opening[id] = Task { [weak self] in
                do {
                    guard let self else { stream.close(); return }
                    let secure: Bool
                    if case .openSecureLoopback = frame {
                        guard ["localhost", "127.0.0.1", "::1"].contains(host) else { throw URLError(.badURL) }
                        secure = true
                    } else { secure = false }
                    try await dial(host, port, stream, secure)
                    guard streams[id] === stream, grant == token,
                          session.registeredScreenPeer == peer, session.browserAllowed(for: peer) else {
                        stream.close()
                        return
                    }
                    try await session.transport.sendBrowserFrame(.opened(id: id))
                    stream.didOpen()
                    opening[id] = nil
                } catch {
                    stream.close()
                }
            }
            #endif
        case .opened(let id):
            if isViewer { streams[id]?.didOpen() }
        case .data(let id, let bytes):
            streams[id]?.didReceive(bytes)
        case .consumed(let id):
            streams[id]?.didConsume()
        case .finish(let id):
            streams[id]?.didFinish()
        case .reset(let id):
            streams[id]?.terminate(notifyPeer: false)
        }
    }

    #if os(macOS)
    func refreshPermission() {
        guard let channelID, let session, !session.isConnectingToPeer else { return }
        let available = session.registeredScreenPeer.map { session.browserAllowed(for: $0) } == true
        let roots = available ? MacBrowserAuthorities(defaults: session.cloudPreferences).items.map(\.der) : []
        if available && grant != nil && roots == lastOfferedRoots { return }
        lastOfferedRoots = roots
        if !available || grant == nil { stopStreams() }
        let token = available ? (grant ?? UUID()) : nil
        grant = token
        Task { [weak self] in
            guard let self, self.channelID == channelID, grant == token, lastOfferedRoots == roots else { return }
            do {
                try await session.transport.sendBrowserFrame(.permission(grant: token, secureLoopback: true,
                                                                         authorities: roots.isEmpty ? nil : roots))
            }
            catch { if self.channelID == channelID { disconnected() } }
        }
    }
    #endif
}
