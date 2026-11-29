import Foundation

enum PushProgressStage: Equatable {
    case requestingToken, tokenRegistered, tokenRegisteredWithStaleRoute
    case preparingOffer, waitingForAnswer, answerVerified
    case sendingPushOffer, pushAnswerReceived, pushAnswerAccepted
    case offerReceived, waitingForToken, offerVerified, sendingAnswer
    case failed(Failure)
    case cancelled

    enum Failure: Equatable {
        case prepareOffer, sendOffer, answerTimeout, connectionEnded
        case invalidOffer, activeSession, busySetup, identity, registration, route, verifyOffer
        case expiredOffer, replay, duplicatePending, offerLimit, prepareAnswer, forwardAnswer, protocolVersion
    }

    var isTerminal: Bool {
        switch self {
        case .answerVerified, .pushAnswerAccepted, .failed, .cancelled: true
        default: false
        }
    }

    var diagnosticName: String {
        if case .failed(let reason) = self { return "failed.\(reason)" }
        return String(describing: self)
    }
}

@MainActor
final class PushProgressStore {
    enum Direction { case incoming, outgoing }

    struct Attempt {
        let id = UUID()
        fileprivate(set) var stage: PushProgressStage
        fileprivate var deliveryIDs: [String] = []
    }

    private let log: DebugLogStore
    private(set) var attempts: [Attempt] = []
    private var localDestinationID: String?

    init(log: DebugLogStore = .shared) { self.log = log }

    // Only the caller's truncated digest belongs in diagnostics, never a device token.
    private static func shortDestinationID(_ value: String?) -> String? {
        guard let value, (12...16).contains(value.utf8.count),
              value.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) })
        else { return nil }
        return value.uppercased()
    }

    func recordRegistration(_ stage: PushProgressStage, destinationID: String? = nil) {
        localDestinationID = Self.shortDestinationID(destinationID)
        let destination = localDestinationID.map { " destination=\($0)" } ?? ""
        log.record("push.registration.\(stage.diagnosticName)\(destination)")
    }

    func begin(_ direction: Direction, at date: Date = .now) -> UUID {
        let attempt = Attempt(stage: direction == .incoming ? .offerReceived : .preparingOffer)
        attempts = [attempt] + attempts.prefix(15)
        let destination = direction == .incoming ? localDestinationID.map { " destination=\($0)" } ?? "" : ""
        log.record("push.\(attempt.stage.diagnosticName) direction=\(direction) attempt=\(attempt.id)\(destination)", at: date)
        return attempt.id
    }

    func recordDestination(_ shortID: String?, for id: UUID?) {
        guard let id, let value = Self.shortDestinationID(shortID), attempts.contains(where: { $0.id == id }) else { return }
        log.record("push.destination attempt=\(id) destination=\(value)")
    }

    // The APNs receipt may arrive after the peer has already answered. It never changes the last stage.
    func recordDeliveryID(_ deliveryID: String?, for id: UUID?) {
        guard let id, let deliveryID, (1...128).contains(deliveryID.utf8.count),
              deliveryID.utf8.allSatisfy({ (33...126).contains($0) }),
              let index = attempts.firstIndex(where: { $0.id == id }),
              !attempts[index].deliveryIDs.contains(deliveryID), attempts[index].deliveryIDs.count < 4 else { return }
        attempts[index].deliveryIDs.append(deliveryID)
        log.record("push.apple.delivery attempt=\(id) deliveryID=\(deliveryID)")
    }

    // The timeline lives in the shared log. Keep only the last stage needed to reject duplicate and late callbacks.
    func record(_ stage: PushProgressStage, for id: UUID?, at date: Date = .now) {
        guard let id, let index = attempts.firstIndex(where: { $0.id == id }),
              !attempts[index].stage.isTerminal, attempts[index].stage != stage else { return }
        attempts[index].stage = stage
        log.record("push.\(stage.diagnosticName) attempt=\(id)", at: date)
    }
}
