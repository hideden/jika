import SwiftUI

/// Keep a paste bound to the attachment and permission the user originally selected.
struct TerminalImagePasteTarget: Equatable {
    let revision: UUID
    let presentation: UUID
    let imageGrant: UUID
}

enum TerminalImagePath {
    static func shellArgument(_ path: String) -> String? {
        guard path.utf8.first == UInt8(ascii: "/"), !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { return nil }
        let literal = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789/_.,-")
        if path.unicodeScalars.allSatisfy(literal.contains) { return path }
        return "'" + path.replacingOccurrences(of: "'", with: "'\\''", options: .literal) + "'"
    }
}

@MainActor
extension SessionModel {
    var terminalImagePasteTarget: TerminalImagePasteTarget? {
        terminalImagePasteTarget(for: terminalDisplay)
    }

    func terminalImagePasteTarget(for display: TerminalDisplay) -> TerminalImagePasteTarget? {
        guard canOpenRemoteTerminal, !isGuestTerminal, terminalChannelReady,
              terminalAttachment(for: display)?.state == .active, remoteTerminalInputAllowed,
              let grant = files.terminalImageGrant else { return nil }
        return TerminalImagePasteTarget(revision: display.revision,
                                        presentation: display.imagePastePresentation, imageGrant: grant)
    }

    func pasteTerminalImage(_ result: Result<Data, Error>, into target: TerminalImagePasteTarget) {
        guard let display = availableImagePasteDisplay(for: target) else { return }
        switch result {
        case .failure(let error):
            display.imagePasteError = error.localizedDescription
        case .success(let png):
            uploadTerminalImage(into: target, display: display) { png }
        }
    }

    #if os(macOS)
    func pasteTerminalImageFile(_ file: URL, into target: TerminalImagePasteTarget) {
        guard let display = availableImagePasteDisplay(for: target) else { return }
        uploadTerminalImage(into: target, display: display) {
            let reader = Task.detached(priority: .userInitiated) {
                try Task.checkCancellation()
                return try TerminalClipboardImage.png(from: file)
            }
            return try await withTaskCancellationHandler { try await reader.value } onCancel: { reader.cancel() }
        }
    }
    #endif

    private func availableImagePasteDisplay(for target: TerminalImagePasteTarget) -> TerminalDisplay? {
        guard let display = terminalAttachment(forRevision: target.revision)?.display,
              terminalImagePasteTarget(for: display) == target, display.canInsertImagePath else { return nil }
        guard !display.uploadingTerminalImage else {
            display.imagePasteError = FileTransferError.busy.localizedDescription
            return nil
        }
        return display
    }

    private func uploadTerminalImage(into target: TerminalImagePasteTarget, display: TerminalDisplay,
                                     load: @escaping @MainActor () async throws -> Data) {
        display.beginImageUpload { [weak self] in
            guard let self, terminalImagePasteTarget(for: display) == target else { return }
            do {
                let png = try await load()
                guard !Task.isCancelled, terminalImagePasteTarget(for: display) == target, display.canInsertImagePath else { return }
                let path = try await files.uploadTerminalImage(png)
                guard !Task.isCancelled, terminalImagePasteTarget(for: display) == target, display.canInsertImagePath else { return }
                let inserted = await display.pasteImageFilePath(path, into: target.revision) {
                    self.terminalImagePasteTarget(for: display) == target
                }
                if !inserted, !Task.isCancelled, terminalImagePasteTarget(for: display) == target, display.canInsertImagePath {
                    display.imagePasteError = L("terminal.image.paste.path.failed")
                }
            } catch {
                if !Task.isCancelled, terminalImagePasteTarget(for: display) == target, display.canInsertImagePath {
                    display.imagePasteError = error.localizedDescription
                }
            }
        }
    }
}

struct TerminalImagePasteFeedback: ViewModifier {
    @ObservedObject var display: TerminalDisplay

    func body(content: Content) -> some View {
        content.overlay(alignment: .top) {
            if display.uploadingTerminalImage {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("terminal.image.paste.uploading")
                    Button("action.cancel") { display.cancelImagePaste() }
                }
                .font(.callout)
                .padding(8)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                .padding(.top, 4)
            }
        }
        .alert("terminal.image.paste.failed", isPresented: Binding(
            get: { display.imagePasteError != nil }, set: { if !$0 { display.imagePasteError = nil } }
        ), presenting: display.imagePasteError) { _ in
            Button("action.close", role: .cancel) {}
        } message: { message in
            Text(verbatim: message)
        }
    }
}
