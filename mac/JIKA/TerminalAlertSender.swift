import Foundation

/// Preserve capacity for connection handshakes on the same push endpoint.
/// A superseded alert must never navigate back to an unrelated shell.
@MainActor
final class TerminalAlertSender {
    private struct Target: Hashable {
        let tab: UUID?
        let phone: String?
    }
    private var pending: [Target: Task<Void, Never>] = [:]
    private var recent: [(target: Target, status: TerminalProgramStatus, date: ContinuousClock.Instant)] = []
    var send: (URLRequest) async throws -> Void = { request in _ = try await APNSGateway.sendRequest(request) }

    func cancel(tab: UUID) {
        for target in pending.keys where target.tab == tab {
            pending.removeValue(forKey: target)?.cancel()
        }
    }

    // These routes never wait behind an APNs request or depend on the APNs preference.
    func scheduleOnMacs(tab: UUID, status: TerminalProgramStatus,
                        deliver: @escaping @MainActor () async throws -> Void) {
        schedule(Target(tab: tab, phone: nil), status: status, deliver: deliver)
    }

    func schedule(tab: UUID, phone: String, status: TerminalProgramStatus,
                  request: @escaping @MainActor () -> URLRequest?) {
        let target = Target(tab: tab, phone: phone)
        schedule(target, status: status) { [weak self] in
            guard let self, let request = request() else { return }
            self.recent.append((target, status, .now))
            try await self.send(request)
        }
    }

    func sendOnce(tab: UUID?, phone: String, request: URLRequest) async throws {
        let target = Target(tab: tab, phone: phone)
        guard nextDelay(target: target, status: .done) == .zero else {
            throw MCPFailure("Too many recent terminal notifications. Try again shortly.")
        }
        recent.append((target, .done, .now))
        try await send(request)
    }

    private func schedule(_ target: Target, status: TerminalProgramStatus,
                          deliver: @escaping @MainActor () async throws -> Void) {
        pending[target]?.cancel()
        pending[target] = Task { [weak self] in
            // Drop prompts answered immediately and coalesce repeated reports.
            do { try await Task.sleep(for: .milliseconds(650)) } catch { return }
            // Queue simultaneous completions rather than losing the fourth
            // tab. Any newer event for this tab supersedes its pending one.
            while target.phone != nil, let delay = self?.nextDelay(target: target, status: status), delay > .zero {
                do { try await Task.sleep(for: delay) } catch { return }
            }
            guard let self, !Task.isCancelled else { return }
            self.pending[target] = nil
            do { try await deliver() }
            catch { GuestDiagnostics.record("host.terminal.notification.failed") }
        }
    }

    private func nextDelay(target: Target, status: TerminalProgramStatus) -> Duration {
        let now = ContinuousClock.now
        recent.removeAll { now - $0.date >= .seconds(60) }
        var next = now
        if let last = recent.last(where: { $0.target == target && $0.status == status }) {
            next = max(next, last.date + .seconds(4))
        }
        if recent.count >= 3 { next = max(next, recent[recent.count - 3].date + .seconds(10)) }
        let phone = recent.filter { $0.target.phone == target.phone }
        if phone.count >= 7 { next = max(next, phone[phone.count - 7].date + .seconds(60)) }
        return next - now
    }
}
