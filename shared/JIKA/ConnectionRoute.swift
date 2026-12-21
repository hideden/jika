import Foundation

extension Notification.Name {
    static let connectionRoutesChanged = Notification.Name("JIKA.connectionRoutesChanged")
}

enum ConnectionRoute: CaseIterable {
    case icloud, apns, signaling, guest, hotspot, lan

    static var disabledMessage: String { L("connection.route.disabled") }

    var preferenceKey: String {
        switch self {
        case .icloud: "connection.iCloud"
        case .apns: "connection.apns"
        case .signaling: "connection.signaling"
        case .guest: "connection.guest"
        case .hotspot: "connection.hotspotDirect"
        case .lan: LANConnectionRules.key
        }
    }

    func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        if self == .lan { return LANConnectionRules.load(from: defaults).isEnabled }
        return defaults.object(forKey: preferenceKey) as? Bool ?? true
    }

    @MainActor
    func setEnabled(_ enabled: Bool, in defaults: UserDefaults = .standard) {
        guard enabled != isEnabled(in: defaults) else { return }
        if self == .lan {
            if defaults === UserDefaults.standard {
                LANConnectionMonitor.shared.rules.isEnabled = enabled
            } else {
                var rules = LANConnectionRules.load(from: defaults)
                rules.isEnabled = enabled
                rules.save(in: defaults)
            }
        } else {
            defaults.set(enabled, forKey: preferenceKey)
            NotificationCenter.default.post(name: .connectionRoutesChanged, object: defaults)
        }
    }
}

enum PeerRouteState: Equatable {
    case off, enabled, configured, notSetUp, waitingForToken, needsUpdate, notListed
    case checking, checkOnConnect, allowed, notDetected, needsNetwork, unavailable
}

extension LocalDirectRoute {
    var connectionRoute: ConnectionRoute { self == .hotspot ? .hotspot : .lan }
}

extension SessionModel.OutgoingSignalingMethod {
    var connectionRoute: ConnectionRoute {
        switch self {
        case .cloud: .icloud
        case .push: .apns
        case .signaling: .signaling
        case .local(let route): route.connectionRoute
        }
    }
}
