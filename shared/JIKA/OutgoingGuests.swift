import Combine
import Foundation

enum GuestExchangeMethod: String, CaseIterable {
    case qr, code, manual

    struct Disabled: LocalizedError {
        var errorDescription: String? { ConnectionRoute.disabledMessage }
    }

    func isEnabled(in preferences: UserDefaults) -> Bool {
        ConnectionRoute.guest.isEnabled(in: preferences) && (self == .manual || ConnectionRoute.apns.isEnabled(in: preferences))
    }

    var sourceTitle: String {
        switch self {
        case .qr: "QR"
        case .code: L("invitation.code.title")
        case .manual: L("exchange.manual.code")
        }
    }

    var startTitle: String {
        switch self {
        case .qr: L("connection.connect.with.qr")
        case .code: L("invitation.code.connect")
        case .manual: L("exchange.offer.create.and.copy")
        }
    }

    var continueTitle: String {
        switch self {
        case .qr: L("guest.connection.continue")
        case .code: L("invitation.code.continue")
        case .manual: L("exchange.manual.continue")
        }
    }

    var hostTitle: String {
        switch self {
        case .qr: L("guest.invite.with.qr")
        case .code: L("guest.invite.with.code")
        case .manual: L("exchange.manual.receive")
        }
    }

    var symbol: String {
        switch self {
        case .qr: "qrcode"
        case .code: "ticket"
        case .manual: "doc.on.doc"
        }
    }

    var buttonID: String {
        switch self {
        case .qr: "offer.qr.create"
        case .code: "guest.code.join"
        case .manual: "offer.create"
        }
    }

    var remainingID: String {
        switch self {
        case .qr: "guest.remaining"
        case .code: "guest.code.remaining"
        case .manual: "offer.remaining"
        }
    }

    var connectedID: String {
        switch self {
        case .qr: "guest.connected"
        case .code: "guest.code.connected"
        case .manual: "manual.guest.connected"
        }
    }
}

struct OutgoingGuest: Identifiable {
    let id = UUID()
    let number: Int
    let method: GuestExchangeMethod
    let model: GuestConnectionModel
    let stunURL: String?
    @MainActor var phase: GuestConnectionModel.Phase { model.phase }
    @MainActor var deadline: Date? { model.exchangeDeadline }
    @MainActor var name: String { model.peerDisplayName ?? L(.guestNumber(number)) }
}

@MainActor
final class OutgoingGuests: ObservableObject {
    @Published private(set) var sessions: [OutgoingGuest] = []
    private var sessionChanges: [UUID: AnyCancellable] = [:]
    private var nextNumber = 1
    private let preferences: UserDefaults

    init(preferences: UserDefaults = .standard) {
        self.preferences = preferences
    }

    func open(_ method: GuestExchangeMethod, stunURL: () throws -> String?) throws -> OutgoingGuest {
        guard method.isEnabled(in: preferences) else { throw GuestExchangeMethod.Disabled() }
        if let pending = sessions.first(where: { $0.method == method && $0.phase != .connected && $0.phase != .ended }) {
            return pending
        }
        let server = method == .manual ? nil : try stunURL()
        let model = GuestConnectionModel(qualityPreferences: preferences, method: method)
        let guest = OutgoingGuest(number: nextNumber, method: method, model: model, stunURL: server)
        nextNumber += 1
        sessions.append(guest)
        sessionChanges[guest.id] = guest.model.$phase.removeDuplicates()
            .combineLatest(guest.model.$peerDisplayName.removeDuplicates())
            .receive(on: DispatchQueue.main)
            .sink { [weak self] phase, _ in
                guard let self, self.sessions.contains(where: { $0.id == guest.id }) else { return }
                if phase == .ended { self.remove(guest.id) }
                else { self.objectWillChange.send() }
            }
        return guest
    }

    func releaseUnused() {
        for session in sessions where session.phase == .idle || session.phase == .ended { remove(session.id) }
    }

    private func remove(_ id: UUID) {
        sessionChanges.removeValue(forKey: id)
        sessions.removeAll { $0.id == id }
    }
}

