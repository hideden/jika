import Combine
import Foundation

enum GuestExchangeMethod: String, CaseIterable {
    case qr, code, manual

    var sourceTitle: String {
        switch self {
        case .qr: "QR"
        case .code: L("招待コード")
        case .manual: L("手動コード")
        }
    }

    var startTitle: String {
        switch self {
        case .qr: L("QRで接続")
        case .code: L("招待コードで接続")
        case .manual: L("Offerを作成・コピー")
        }
    }

    var continueTitle: String {
        switch self {
        case .qr: L("ゲスト接続を続ける")
        case .code: L("招待コードでの接続を続ける")
        case .manual: L("手動コード交換を続ける")
        }
    }

    var hostTitle: String {
        switch self {
        case .qr: L("QRでゲストを招待")
        case .code: L("コードでゲストを招待")
        case .manual: L("手動コードを受け取る")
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
    @MainActor var name: String { model.peerDisplayName ?? L("ゲスト \(number)") }
}

@MainActor
final class OutgoingGuests: ObservableObject {
    @Published private(set) var sessions: [OutgoingGuest] = []
    private var sessionChanges: [UUID: AnyCancellable] = [:]
    private var nextNumber = 1

    func open(_ method: GuestExchangeMethod, stunURL: () throws -> String?) throws -> OutgoingGuest {
        if let pending = sessions.first(where: { $0.method == method && $0.phase != .connected && $0.phase != .ended }) {
            return pending
        }
        let server = method == .manual ? nil : try stunURL()
        let guest = OutgoingGuest(number: nextNumber, method: method, model: GuestConnectionModel(), stunURL: server)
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

