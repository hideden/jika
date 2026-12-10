import SwiftUI

@MainActor
extension SessionModel {
    func browserAllowed(for peer: String) -> Bool {
        registeredPeerFingerprints.contains(peer) &&
            terminalPerson(for: peer)?.devices.first(where: { $0.id == peer })?.browserAllowed == true
    }

    func setBrowserAllowed(_ allowed: Bool, for peer: String) {
        guard updateReceiverDevice(peer, change: { $0.browserAllowed = allowed }) else { return }
        NotificationCenter.default.post(name: .browserPermissionChanged, object: peer)
    }
}

struct MacBrowserPermissionControl: View {
    @ObservedObject var model: SessionModel
    let peer: String

    var body: some View {
        let note: LocalizedStringKey = model.browserAllowed(for: peer) ? "browser.level.enabled.hint" : "browser.level.off.hint"
        MacPermissionPicker(title: L("browser.title"), options: [(false, L("setting.off")), (true, L("setting.enabled"))],
                            selection: Binding(get: { model.browserAllowed(for: peer) },
                                               set: { model.setBrowserAllowed($0, for: peer) }))
        .help(note)
        .accessibilityHint(Text(note))
        .accessibilityIdentifier("receive.browser")
        .frame(width: MacServicePicker.width, alignment: .leading)
    }
}
