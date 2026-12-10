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
    /// One labelled value, such as the destination or the file.
    struct Row {
        let label: String
        let value: String
    }

    let title: String
    var rows: [Row] = []
    /// An explanation shown under the rows.
    var note = ""

    /// The whole request as plain text, one labelled value per line.
    var details: String {
        (rows.map { $0.label + ": " + $0.value } + (note.isEmpty ? [] : [note])).joined(separator: "\n")
    }

    static func display(_ text: String) -> String {
        // Device and file names are untrusted. Keep one displayed value on one line.
        text.unicodeScalars.map {
            [.control, .format, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory) ? "�" : String($0)
        }.joined()
    }
}

struct CommandApprovalView: View {
    let request: CommandApprovalRequest
    /// When the panel closes by itself without allowing the request.
    let deadline: Date
    let answer: @MainActor (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(verbatim: request.title).font(.headline)
            if !request.rows.isEmpty {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 8) {
                    ForEach(Array(request.rows.enumerated()), id: \.offset) { _, row in
                        GridRow {
                            Text(verbatim: row.label).foregroundStyle(.secondary).fixedSize()
                                .gridColumnAlignment(.trailing)
                            // Each value is limited to a few lines, so a long path or URL can't push another row
                            // out of the panel. Cutting the middle keeps both the start and the file name in view.
                            Text(verbatim: row.value).lineLimit(3).truncationMode(.middle).textSelection(.enabled)
                                .help(Text(verbatim: row.value)).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            }
            if !request.note.isEmpty {
                Text(verbatim: request.note).foregroundStyle(.secondary).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let remaining = max(0, Int(deadline.timeIntervalSince(context.date).rounded(.up)))
                    Text(verbatim: String(format: L("command.autoclose"), remaining))
                        .font(.footnote).monospacedDigit().foregroundStyle(.secondary)
                }
                Spacer()
                Button("action.cancel") { answer(false) }.keyboardShortcut(.cancelAction)
                Button("command.allow") { answer(true) }
            }
        }
        .padding(20).frame(width: 490).fixedSize(horizontal: false, vertical: true)
    }
}

@MainActor
final class CommandApprovalPanel: NSObject, NSWindowDelegate {
    static let shared = CommandApprovalPanel()
    private static let timeoutSeconds = 90
    private var window: NSPanel?
    private var pending: CheckedContinuation<Bool, Never>?
    private var activeID: UUID?

    func ask(_ request: CommandApprovalRequest) async throws -> Bool {
        try Task.checkCancellation()
        guard pending == nil else { throw MCPFailure(L("command.busy")) }
        let id = UUID()
        let deadline = Date.now.addingTimeInterval(TimeInterval(Self.timeoutSeconds))
        let timeout = Task {
            try await Task.sleep(for: .seconds(Self.timeoutSeconds))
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
                    CommandApprovalView(request: request, deadline: deadline) { self.finish($0, id: id) })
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
