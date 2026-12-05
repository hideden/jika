import AppKit
import SwiftUI

/// One approval for the lifetime of an accepted MCP socket.
@MainActor
final class MCPAuthorization {
    private enum State {
        case unapproved, pending(Task<Void, Error>), allowed, denied, revoked
    }
    private var state = State.unapproved

    func authorize(confirm: @escaping @MainActor () async throws -> Bool,
                   onApproval: @escaping @MainActor () -> Void = {}) async throws {
        try Task.checkCancellation()
        let task: Task<Void, Error>
        switch state {
        case .allowed:
            return
        case .denied:
            throw MCPFailure(L("mcp.session.denied"))
        case .revoked:
            throw MCPFailure(L("mcp.session.revoked"))
        case .pending(let current):
            task = current
        case .unapproved:
            task = Task {
                let approved: Bool
                do {
                    approved = try await confirm()
                    try Task.checkCancellation()
                } catch {
                    if !Task.isCancelled { self.state = .unapproved }
                    throw error
                }
                guard approved else {
                    self.state = .denied
                    throw MCPFailure(L("mcp.session.denied"))
                }
                self.state = .allowed
                onApproval()
            }
            state = .pending(task)
        }
        try await task.value
        try Task.checkCancellation()
        guard case .allowed = state else { throw MCPFailure(L("mcp.session.revoked")) }
    }

    func cancelPendingApproval() {
        guard case .pending(let task) = state else { return }
        state = .unapproved
        task.cancel()
    }

    func reset() {
        cancelPendingApproval()
        if case .allowed = state { state = .unapproved }
    }

    func revoke() {
        cancelPendingApproval()
        state = .revoked
    }
}

struct CommandApprovalRequest {
    let title: String
    let details: String

    static func display(_ text: String) -> String {
        // Device and file names are untrusted. Keep one displayed value on one line.
        text.unicodeScalars.map {
            [.control, .format, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory) ? "�" : String($0)
        }.joined()
    }
}

@MainActor
final class CommandApprovalPanel: NSObject, NSWindowDelegate {
    static let shared = CommandApprovalPanel()
    private var window: NSPanel?
    private var pending: CheckedContinuation<Bool, Never>?
    private var activeID: UUID?

    func ask(_ request: CommandApprovalRequest) async throws -> Bool {
        try Task.checkCancellation()
        guard pending == nil else { throw MCPFailure(L("command.busy")) }
        let id = UUID()
        let timeout = Task {
            try await Task.sleep(for: .seconds(90))
            finish(false, id: id)
        }
        defer { timeout.cancel() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                pending = continuation
                activeID = id
                let panel = NSPanel(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
                panel.title = JIKABrand.name
                panel.isReleasedWhenClosed = false
                panel.hidesOnDeactivate = false
                panel.level = .floating
                panel.collectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary]
                panel.delegate = self
                panel.contentViewController = NSHostingController(rootView:
                    VStack(alignment: .leading, spacing: 16) {
                        Text(verbatim: request.title).font(.headline)
                        ScrollView { Text(verbatim: request.details).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                        HStack {
                            Spacer()
                            Button("action.cancel") { self.finish(false, id: id) }.keyboardShortcut(.cancelAction)
                            Button("command.allow") { self.finish(true, id: id) }
                        }
                    }.padding(20).frame(width: 490, height: 240))
                window = panel
                panel.center()
                NSApp.activate()
                panel.makeKeyAndOrderFront(nil)
                panel.orderFrontRegardless()
            }
        } onCancel: {
            Task { @MainActor in self.finish(false, id: id) }
        }
    }

    func windowWillClose(_ notification: Notification) {
        if let id = activeID { finish(false, id: id, closing: true) }
    }

    private func finish(_ answer: Bool, id: UUID, closing: Bool = false) {
        guard activeID == id, let continuation = pending else { return }
        activeID = nil
        pending = nil
        let panel = window
        window = nil
        if !closing { panel?.close() }
        continuation.resume(returning: answer)
    }
}
