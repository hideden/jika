import CloudKit
import Combine
import Foundation

@MainActor
final class CloudInvitationInbox: ObservableObject {
    struct Invitation: Identifiable {
        let id = UUID()
        let metadata: CKShare.Metadata
    }

    @Published private(set) var invitations: [Invitation] = []

    func enqueue(_ metadata: CKShare.Metadata) {
        guard !invitations.contains(where: { $0.metadata.share.recordID == metadata.share.recordID }) else { return }
        invitations.append(Invitation(metadata: metadata))
    }

    func finish(_ id: Invitation.ID) {
        invitations.removeAll { $0.id == id }
    }
}
