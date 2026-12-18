#if os(macOS)
import Foundation
import ColorSync
import CoreGraphics

struct ReceiverServices: Equatable {
    var terminalEnabled = false
    var terminalInputAllowed = false
    var terminalImagePasteAllowed = false
    var screenEnabled = false
    var screenDisplayID: CGDirectDisplayID?
    var screenControlAllowed = false
}

struct TerminalPerson: Codable, Equatable, Identifiable {
    struct Device: Codable, Equatable, Identifiable {
        let id: String
        var name: String
        let registrationID: UUID
        var manuallyAssigned = false
        // An explicit group choice applies to members present when the user makes it.
        var groupTerminalAllowed: Bool?
        // Earlier records only tracked service permissions and may predate a completed connection.
        var isListed: Bool?
        var terminalEnabled: Bool?
        var terminalInputAllowed: Bool?
        var terminalImagePasteAllowed: Bool?
        var terminalAlertGrant: APNSGateway.Envelope?
        // nil preserves subscriptions granted before the Mac had a per-device switch.
        // A refresh of the phone's token must never undo an explicit choice on this Mac.
        var terminalNotificationsEnabled: Bool?
        var receivesTerminalNotifications: Bool {
            terminalNotificationsEnabled ?? (terminalAlertGrant != nil)
        }
        // Store the physical display identity across launches, never fall back to another screen.
        var screenDisplayUUID: String?
        var screenControlAllowed: Bool?
        var fileShare: MacSharedFolderGrant?
        var additionalFileShares: [MacSharedFolderGrant]?
        var browserAllowed: Bool?

        var sharedFolders: [MacSharedFolderGrant] {
            get { (fileShare.map { [$0] } ?? []) + (additionalFileShares ?? []) }
            set {
                fileShare = newValue.first
                additionalFileShares = newValue.count > 1 ? Array(newValue.dropFirst()) : nil
            }
        }

        var displayName: String {
            name.isEmpty ? L(.deviceGeneratedName(String(id.prefix(8)))) : name
        }

        static func onlineDisplayID(for savedUUID: String) -> CGDirectDisplayID? {
            guard let uuid = CFUUIDCreateFromString(nil, savedUUID as CFString) else { return nil }
            let display = CGDisplayGetDisplayIDFromUUID(uuid)
            guard display != kCGNullDirectDisplay, CGDisplayIsOnline(display) != 0,
                  let identity = CGDisplayCreateUUIDFromDisplayID(display)?.takeRetainedValue(),
                  CFEqual(identity, uuid) else { return nil }
            return display
        }
    }

    let id: UUID
    var customName: String?
    var permissionOverride: Bool?
    var isDefaultSelf: Bool
    var devices: [Device]
    // Current-account proof is projected by SessionModel and never restored from disk.
    var sharesAppleAccount = false

    private enum CodingKeys: String, CodingKey {
        case id, customName, permissionOverride, isDefaultSelf, devices
    }

    var name: String { customName ?? (isDefaultSelf && sharesAppleAccount ? L("person.me") : devices.first?.displayName ?? L("connection.peer")) }
    var terminalAllowed: Bool { permissionOverride == true }

    mutating func setTerminalAllowed(_ allowed: Bool) {
        permissionOverride = allowed
        for index in devices.indices { devices[index].groupTerminalAllowed = allowed }
    }

    init(device: Device) {
        id = UUID()
        customName = nil
        permissionOverride = nil
        isDefaultSelf = false
        devices = [device]
    }

    static func normalizedName(_ name: String) -> String? {
        let excluded = CharacterSet.controlCharacters.union(.newlines)
        let clean = String(name.unicodeScalars.prefix(128).filter { !excluded.contains($0) })
            .trimmingCharacters(in: .whitespaces)
        return clean.isEmpty ? nil : clean
    }
}

@MainActor
struct TerminalPeopleStore {
    let identity: PairingIdentity
    var account: String { "mac.receiver-permissions." + identity.fingerprint }

    func update(registrations: [String: UUID], _ change: (inout [TerminalPerson]) -> Void) throws -> [TerminalPerson] {
        let decoder = JSONDecoder(), encoder = JSONEncoder()
        let bytes = try identity.trustStore.update(account: account, initial: {
            try encoder.encode([TerminalPerson]())
        }) { data in
            let stored = try decoder.decode([TerminalPerson].self, from: data)
            var people = stored.compactMap { original -> TerminalPerson? in
                var person = original
                person.devices.removeAll { registrations[$0.id] != $0.registrationID }
                // A protected group choice predating member snapshots is unambiguous only for its original single device.
                let singleDeviceGrant = original.devices.count == 1 && !person.isDefaultSelf && person.terminalAllowed
                for index in person.devices.indices where person.devices[index].groupTerminalAllowed == nil {
                    person.devices[index].groupTerminalAllowed = singleDeviceGrant && !person.devices[index].manuallyAssigned
                }
                return person.devices.isEmpty ? nil : person
            }
            change(&people)
            return people == stored ? data : try encoder.encode(people)
        }
        return try decoder.decode([TerminalPerson].self, from: bytes)
    }

    static func groupSameAccountDevice(_ fingerprint: String, confirmed: Set<String>, in people: inout [TerminalPerson]) {
        guard let source = people.firstIndex(where: { $0.devices.contains { $0.id == fingerprint } }),
              let member = people[source].devices.firstIndex(where: { $0.id == fingerprint }),
              !people[source].devices.contains(where: \.manuallyAssigned) else { return }
        let ownGroup = people.indices.first { index in
            index != source && people[index].isDefaultSelf &&
                people[index].devices.contains { confirmed.contains($0.id) }
        }
        if let ownGroup, canMerge(people[source], into: people[ownGroup]) {
            let device = people[source].devices.remove(at: member)
            people[ownGroup].devices.append(device)
            people[ownGroup].permissionOverride = people[ownGroup].permissionOverride ?? people[source].permissionOverride
            people[ownGroup].customName = people[ownGroup].customName ?? people[source].customName
            if people[source].devices.isEmpty { people.remove(at: source) }
        } else if ownGroup == nil {
            people[source].isDefaultSelf = true
        }
    }

    private static func canMerge(_ source: TerminalPerson, into destination: TerminalPerson) -> Bool {
        if let sourceChoice = source.permissionOverride, let destinationChoice = destination.permissionOverride,
           sourceChoice != destinationChoice { return false }
        if let sourceName = source.customName, let destinationName = destination.customName,
           sourceName != destinationName { return false }
        return true
    }
}
#endif
