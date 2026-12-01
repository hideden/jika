import AppKit
import CloudKit
import SwiftUI

@MainActor
struct MacCloudInvitationButton: NSViewRepresentable {
    @Environment(\.isEnabled) private var isEnabled
    let model: SessionModel

    func makeNSView(context: Context) -> InvitationControl {
        let button = InvitationControl()
        button.title = L("cloud.invite")
        button.image = NSImage(systemSymbolName: "person.badge.plus", accessibilityDescription: nil)
        button.imagePosition = .imageLeading
        button.bezelStyle = .rounded
        button.target = button
        button.action = #selector(InvitationControl.openInvitation)
        button.setAccessibilityIdentifier("cloud.share.invite")
        button.setAccessibilityLabel(L("cloud.invite.other.account"))
        return button
    }

    func updateNSView(_ button: InvitationControl, context: Context) {
        button.update(model: model, isEnabled: isEnabled)
    }

    static func dismantleNSView(_ button: InvitationControl, coordinator: ()) {
        button.cancelPreparation()
    }

    @MainActor
    final class InvitationControl: NSButton, NSCloudSharingServiceDelegate {
        private weak var model: SessionModel?
        private var formIsEnabled = true
        private var preparation: Task<Void, Never>?
        private var activeService: NSSharingService?

        func update(model: SessionModel, isEnabled: Bool) {
            self.model = model
            formIsEnabled = isEnabled
            updateEnabled()
        }

        func cancelPreparation() {
            preparation?.cancel()
        }

        @objc func openInvitation() {
            guard isEnabled, preparation == nil, let model else { return }
            preparation = Task { [weak self] in
                defer {
                    self?.preparation = nil
                    self?.updateEnabled()
                }
                guard let share = await model.prepareCloudInvitation() else { return }
                do {
                    try Task.checkCancellation()
                    guard let self, self.window?.isVisible == true else { return }
                    try self.presentInvitation(share: share)
                } catch {
                    guard !Task.isCancelled else { return }
                    self?.presentSharingError(error)
                }
            }
            updateEnabled()
        }

        private func updateEnabled() {
            isEnabled = formIsEnabled && preparation == nil
        }

        private func presentInvitation(share: CKShare) throws {
            let container = CKContainer(identifier: CloudConnectionSharing.containerIdentifier)
            let provider = NSItemProvider()
            provider.registerCloudKitShare(share, container: container)
            guard let service = NSSharingService(named: .cloudSharing) else {
                throw SharingPresentationError.serviceUnavailable
            }
            service.delegate = self
            guard service.canPerform(withItems: [provider]) else {
                throw SharingPresentationError.unsupportedShare
            }
            activeService = service
            service.perform(withItems: [provider])
        }

        private enum SharingPresentationError: LocalizedError {
            case serviceUnavailable
            case unsupportedShare

            var errorDescription: String? {
                switch self {
                case .serviceUnavailable: return L("cloud.sharing.open.failed")
                case .unsupportedShare: return L("cloud.share.saved.window.failed")
                }
            }
        }

        func anchoringView(for sharingService: NSSharingService, showRelativeTo positioningRect: UnsafeMutablePointer<NSRect>,
                           preferredEdge: UnsafeMutablePointer<NSRectEdge>) -> NSView? {
            guard window?.isVisible == true else { return nil }
            positioningRect.pointee = bounds
            preferredEdge.pointee = .maxY
            return self
        }

        nonisolated func options(for cloudKitSharingService: NSSharingService,
                                 share provider: NSItemProvider) -> NSSharingService.CloudKitOptions {
            [.allowPrivate, .allowReadWrite]
        }

        nonisolated func sharingService(_ sharingService: NSSharingService, didCompleteForItems items: [Any], error: Error?) {
            let serviceID = ObjectIdentifier(sharingService)
            Task { @MainActor [weak self] in
                guard let self, let activeService = self.activeService,
                      ObjectIdentifier(activeService) == serviceID else { return }
                self.activeService = nil
                if let error { self.presentSharingError(error) }
            }
        }

        private func presentSharingError(_ error: Error) {
            guard !(error is CancellationError), (error as? CocoaError)?.code != .userCancelled,
                  let window, window.isVisible else { return }
            window.presentError(error)
        }
    }
}
