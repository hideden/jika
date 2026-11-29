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
        case .connected: L("接続中")
        case .working: L("接続準備中")
        case .ready: L("接続")
        case .unregistered: L("登録")
        }
    }
}
