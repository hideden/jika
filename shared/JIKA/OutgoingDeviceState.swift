enum OutgoingDeviceState: Int {
    case connected, working, ready, unregistered

    @MainActor
    init(model: SessionModel?, registered: Bool) {
        switch model?.phase {
        case .connected: self = .connected
        case .connecting, .preparingOffer, .preparingAnswer, .awaitingAnswer, .resetting: self = .working
        default: self = model?.cloudBusy == true ? .working : registered ? .ready : .unregistered
        }
    }

    var title: String {
        switch self {
        case .connected: L("connection.active")
        case .working: L("connection.state.connecting")
        case .ready: L("connection.connect")
        case .unregistered: L("pairing.action")
        }
    }
}
