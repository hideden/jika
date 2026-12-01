import SwiftUI

@MainActor
extension SessionModel {
    func browserAllowed(for peer: String) -> Bool {
        registeredPeerFingerprints.contains(peer) &&
            terminalPerson(for: peer)?.devices.first(where: { $0.id == peer })?.browserAllowed == true
    }

    func setBrowserAllowed(_ allowed: Bool, for peer: String) {
        guard registeredPeerFingerprints.contains(peer), browserAllowed(for: peer) != allowed else { return }
        updateReceiverDevice(peer) { $0.browserAllowed = allowed }
        NotificationCenter.default.post(name: .browserPermissionChanged, object: peer)
    }
}

struct MacBrowserPermissionControl: View {
    @ObservedObject var model: SessionModel
    let peer: String

    var body: some View {
        MacPermissionPicker(title: L("browser.title"), options: [(false, L("setting.off")), (true, L("setting.enabled"))],
                            selection: Binding(get: { model.browserAllowed(for: peer) },
                                               set: { model.setBrowserAllowed($0, for: peer) }))
        .help("browser.permission.hint")
        .accessibilityIdentifier("receive.browser")
    }
}
