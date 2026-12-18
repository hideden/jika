import Combine
import Foundation

/// Display requests for a registered viewer. A file refers either to an existing shared
/// folder or to a one-use grant for the single descriptor supplied by the CLI.
enum PeerPresentation: Codable, Equatable {
    case browser(String)
    case preview(folder: UUID, path: [String])
    case offeredFile(name: String, size: Int64)

    static let maximumPreviewBytes: Int64 = 64 * 1024 * 1024

    var webURL: URL? {
        guard case .browser(let string) = self, string.utf8.count <= 4096,
              let url = URL(string: string), BrowserAddress.isWebURL(url),
              url.host?.isEmpty == false, url.user == nil, url.password == nil else { return nil }
        return url
    }

    @MainActor func allowed(in model: SessionModel) -> Bool {
        guard model.phase == .connected, model.isConnectingToPeer, !model.isGuestTerminal,
              let peer = model.peerPublicKeys?.fingerprint, model.registeredPeerFingerprints.contains(peer) else { return false }
        switch self {
        case .browser: return webURL != nil && model.browser.allowed
        case let .preview(folder, path):
            return !path.isEmpty && path.count <= 128 && path.allSatisfy(FileTransferSession.validComponent)
                && model.files.hasFolder(folder)
        case let .offeredFile(name, size):
            return FileTransferSession.validComponent(name) && (0...Self.maximumPreviewBytes).contains(size)
        }
    }
}

enum PeerPresentationPolicy: String, CaseIterable {
    case ask, allow, deny

    static func key(for registration: UUID, browser: Bool) -> String {
        "presentation." + registration.uuidString + (browser ? ".browser" : ".file")
    }

    @MainActor static func forRequest(_ content: PeerPresentation, in model: SessionModel) -> Self {
        guard let registration = model.browserDataStoreIdentifier else { return .deny }
        let key = key(for: registration, browser: content.webURL != nil)
        return model.cloudPreferences.string(forKey: key).flatMap(Self.init(rawValue:)) ?? .ask
    }
}

@MainActor
final class PeerPresentationRequest: ObservableObject {
    static let received = Notification.Name("JIKAPeerPresentationRequested")
    let id: UUID
    let content: PeerPresentation
    let model: SessionModel
    let connection: Date?
    private let reportsResult: Bool
    var claimed = false
    @Published var cancelled = false
    var policy: PeerPresentationPolicy { .forRequest(content, in: model) }
    var current: Bool { !cancelled && model.connectedAt == connection && content.allowed(in: model) && policy != .deny }

    init(id: UUID, content: PeerPresentation, model: SessionModel, reportsResult: Bool = true) {
        self.reportsResult = reportsResult
        self.id = id
        self.content = content
        self.model = model
        connection = model.connectedAt
    }

    func report(_ state: PeerPresentationState) {
        // A notification tap has no pending file-channel request waiting for a reply.
        guard reportsResult, model.phase == .connected, model.connectedAt == connection else { return }
        Task { [model, connection, id] in
            guard model.phase == .connected, model.connectedAt == connection else { return }
            try? await model.transport.sendFileFrame(.presentationResult(id: id, state: state))
        }
    }

    func temporaryPreview() async throws -> PresentationFileCopy {
        guard current else { throw FileTransferError.unavailable }
        let copy: PresentationFileCopy
        switch content {
        case let .preview(folder, path):
            guard let name = path.last else { throw FileTransferError.invalidResponse }
            copy = try PresentationFileCopy(name: name)
            // Another window may be downloading. Each takes its turn on the one channel.
            try await model.files.waitUntilIdle(timeout: FileTransferSession.presentationQueueTimeout)
            guard current else { throw FileTransferError.unavailable }
            try await model.files.download(path, to: copy.url, maximumSize: PeerPresentation.maximumPreviewBytes, folder: folder)
        case let .offeredFile(name, _):
            copy = try PresentationFileCopy(name: name)
            try await model.files.downloadPreview(self, to: copy.url)
        case .browser: throw FileTransferError.invalidResponse
        }
        try Task.checkCancellation()
        guard current else { throw FileTransferError.unavailable }
        return copy
    }
}

final class PresentationFileCopy {
    let url: URL
    private let directory: URL

    fileprivate init(name: String) throws {
        guard FileTransferSession.validComponent(name) else { throw FileTransferError.invalidResponse }
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        url = directory.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }

    deinit { try? FileManager.default.removeItem(at: directory) }
}

enum PeerPresentationState: String, Codable {
    case requested, declined, unavailable, opened
}
