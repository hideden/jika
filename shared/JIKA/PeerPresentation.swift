import Foundation

/// Instructions for the foreground JIKA viewer. File references are ordinary, revocable
/// download grants from this connection; paths are always relative to the shared folder.
enum PeerPresentation: Codable, Equatable {
    case browser(String)
    case preview(folder: UUID, path: [String])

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
final class PeerPresentationRequest {
    static let received = Notification.Name("JIKAPeerPresentationRequested")
    let id: UUID
    let content: PeerPresentation
    let model: SessionModel
    let connection: Date?
    var claimed = false
    var policy: PeerPresentationPolicy { .forRequest(content, in: model) }
    var current: Bool { model.connectedAt == connection && content.allowed(in: model) && policy != .deny }

    init(id: UUID, content: PeerPresentation, model: SessionModel) {
        self.id = id
        self.content = content
        self.model = model
        connection = model.connectedAt
    }

    func report(_ state: PeerPresentationState) {
        guard model.phase == .connected, model.connectedAt == connection else { return }
        Task { [model, connection, id] in
            guard model.phase == .connected, model.connectedAt == connection else { return }
            try? await model.transport.sendFileFrame(.presentationResult(id: id, state: state))
        }
    }
}

enum PeerPresentationState: String, Codable {
    case requested, declined, unavailable, opened
}
