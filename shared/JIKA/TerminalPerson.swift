#if os(macOS)
import Foundation
import ColorSync
import CoreGraphics

struct ReceiverServices: Equatable {
    var terminalEnabled = false
    var terminalInputAllowed = false
    var screenEnabled = false
    var screenDisplayID: CGDirectDisplayID?
    var screenControlAllowed = false
}

struct TerminalPerson: Codable, Equatable, Identifiable {
    struct Device: Codable, Equatable, Identifiable {
        let id: String
        var name: String
        var manuallyAssigned = false
        // Earlier records only tracked service permissions and may predate a completed connection.
        var isListed: Bool?
        var terminalEnabled: Bool?
        var terminalInputAllowed: Bool?
        // Store the physical display identity across launches, never fall back to another screen.
        var screenDisplayUUID: String?
        var screenControlAllowed: Bool?
        var fileShare: MacSharedFolderGrant?
        var browserAllowed: Bool?

        var displayName: String {
            let suffix = String(id.prefix(8))
            // Older records persisted the generated Japanese label as the device name.
            guard !name.isEmpty, name != "端末 \(suffix)" else { return L("端末 \(suffix)") }
            return name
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

    var name: String { customName ?? (isDefaultSelf && sharesAppleAccount ? L("自分") : devices.first?.displayName ?? L("接続相手")) }
    var terminalAllowed: Bool { permissionOverride ?? sharesAppleAccount }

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

struct TerminalPeopleStore {
    private static let key = "terminal.people.v1.mac"
    let preferences: UserDefaults

    func update(_ change: (inout [TerminalPerson]) -> Void) -> [TerminalPerson] {
        let stored = preferences.data(forKey: Self.key)
            .flatMap { try? JSONDecoder().decode([TerminalPerson].self, from: $0) } ?? []
        var people = stored
        change(&people)
        if people != stored, let updated = try? JSONEncoder().encode(people) {
            preferences.set(updated, forKey: Self.key)
        }
        return people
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
