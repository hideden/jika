import AppKit
import OSLog
import ServiceManagement

enum MacLidPowerStatus: String {
    case idle, pending, held, requiresApproval, failed
}

@MainActor
private enum MacLidPowerLog {
    static let logger = Logger(subsystem: JIKALidPowerService.name, category: "client")
    static var lastXPCError: String?

    static func xpcFailure(_ error: NSError) {
        let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError
        let signature = "\(error.domain)/\(error.code) underlying=\(underlying?.domain ?? "-")/\(underlying?.code ?? 0)"
        guard signature != lastXPCError else { return }
        lastXPCError = signature
        logger.error("XPC error \(signature, privacy: .public)")
    }
}

@MainActor
protocol MacClosedLidLease: AnyObject {
    func setHeld(_ held: Bool)
    func retryRequest()
    func stop()
}

@MainActor
final class MacLidPowerRegistration {
    static let shared = MacLidPowerRegistration()
    private let readStatus: () -> SMAppService.Status
    private let register: () throws -> Void
    private let hasBundledPlist: () -> Bool
    private var previousStatus: SMAppService.Status?
    private var attempted = false

    init(readStatus: @escaping () -> SMAppService.Status, hasBundledPlist: @escaping () -> Bool = { true },
         register: @escaping () throws -> Void) {
        self.readStatus = readStatus
        self.hasBundledPlist = hasBundledPlist
        self.register = register
    }

    private convenience init() {
        let name = JIKALidPowerService.name + ".plist"
        let service = SMAppService.daemon(plistName: name)
        let plist = Bundle.main.bundleURL.appendingPathComponent("Contents/Library/LaunchDaemons").appendingPathComponent(name)
        self.init(readStatus: { service.status }, hasBundledPlist: { FileManager.default.isReadableFile(atPath: plist.path) },
                  register: { try service.register() })
    }

    var status: SMAppService.Status {
        let current = readStatus()
        if previousStatus != current {
            previousStatus = current
            MacLidPowerLog.logger.notice("SMAppService status=\(current.rawValue) bundledPlist=\(self.hasBundledPlist())")
        }
        return current
    }

    func registerIfNeeded() -> SMAppService.Status {
        let initial = status
        // A packaged daemon with no Background Task Management record can report notFound.
        guard !attempted, initial == .notRegistered || (initial == .notFound && hasBundledPlist()) else { return initial }
        attempted = true
        do {
            try register()
            MacLidPowerLog.logger.notice("Registered daemon from status=\(initial.rawValue)")
        } catch {
            let failure = error as NSError
            MacLidPowerLog.logger.error("Registration from status=\(initial.rawValue) failed \(failure.domain, privacy: .public)/\(failure.code)")
        }
        return status
    }

    func allowManualRetry() { attempted = false }
}

@MainActor
protocol MacLidPowerChannel: AnyObject {
    func setHeld(_ held: Bool, reply: @escaping @MainActor (Bool) -> Void)
    func invalidate()
}

@MainActor
private final class MacLidXPCChannel: MacLidPowerChannel {
    private let connection: NSXPCConnection

    init(disconnected: @escaping @MainActor () -> Void) {
        let connection = NSXPCConnection(machServiceName: JIKALidPowerService.name, options: .privileged)
        connection.remoteObjectInterface = NSXPCInterface(with: JIKALidPowerProtocol.self)
        connection.setCodeSigningRequirement(
            #"anchor apple generic and identifier "dev.hideden.jika.lid-power" and certificate leaf[subject.OU] = "SG3PM7G86Y""#
        )
        connection.interruptionHandler = { Task { @MainActor in disconnected() } }
        connection.invalidationHandler = { Task { @MainActor in disconnected() } }
        self.connection = connection
        connection.resume()
    }

    func setHeld(_ held: Bool, reply: @escaping @MainActor (Bool) -> Void) {
        let proxy = connection.remoteObjectProxyWithErrorHandler { [weak connection] error in
            Task { @MainActor in MacLidPowerLog.xpcFailure(error as NSError) }
            connection?.invalidate()
        }
        guard let helper = proxy as? JIKALidPowerProtocol else { connection.invalidate(); return }
        helper.setHeld(held) { success in Task { @MainActor in reply(success) } }
    }

    func invalidate() { connection.invalidate() }
}

@MainActor
final class MacLidPowerClient: MacClosedLidLease {
    typealias OpenChannel = (@escaping @MainActor () -> Void) -> MacLidPowerChannel

    private let registration: MacLidPowerRegistration
    private let open: OpenChannel
    private let report: @MainActor (MacLidPowerStatus) -> Void
    private var desired: Bool?
    private var channel: MacLidPowerChannel?
    private var connectionID: UUID?
    private var requestID: UUID?
    private var status: MacLidPowerStatus = .idle
    private var approvalStarted: ContinuousClock.Instant?
    private var retry: Task<Void, Never>?
    private var replyTimeout: Task<Void, Never>?
    private var foreground: NSObjectProtocol?
    private var stopped = false

    convenience init(report: @escaping @MainActor (MacLidPowerStatus) -> Void) {
        self.init(registration: .shared, open: { MacLidXPCChannel(disconnected: $0) }, report: report)
    }

    init(registration: MacLidPowerRegistration, open: @escaping OpenChannel,
         report: @escaping @MainActor (MacLidPowerStatus) -> Void) {
        self.registration = registration
        self.open = open
        self.report = report
        foreground = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.refreshIfNeeded() } }
    }

    func setHeld(_ held: Bool) {
        guard !stopped, desired != held else { return }
        desired = held
        update(.pending)
        sendDesired()
    }

    func refreshIfNeeded() {
        guard status == .requiresApproval || status == .failed else { return }
        sendDesired()
    }

    func retryRequest() {
        guard !stopped, status == .failed else { return }
        registration.allowManualRetry()
        approvalStarted = nil
        refreshIfNeeded()
    }

    private func sendDesired() {
        guard !stopped, let desired else { return }
        retry?.cancel()
        if channel == nil {
            let id = UUID()
            connectionID = id
            channel = open { [weak self] in self?.disconnected(id) }
        }
        let request = UUID()
        requestID = request
        replyTimeout?.cancel()
        replyTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            guard let self, self.requestID == request, let id = self.connectionID else { return }
            self.disconnected(id)
        }
        channel?.setHeld(desired) { [weak self] success in
            guard let self, !self.stopped, self.requestID == request else { return }
            self.replyTimeout?.cancel()
            MacLidPowerLog.lastXPCError = nil
            if success { self.approvalStarted = nil }
            self.update(success ? (desired ? .held : .idle) : .failed)
            if !success { self.scheduleRetry(after: .seconds(30)) }
        }
    }

    private func disconnected(_ id: UUID) {
        guard !stopped, connectionID == id else { return }
        connectionID = nil
        requestID = nil
        replyTimeout?.cancel()
        channel?.invalidate()
        channel = nil
        // Release and development builds may share an already approved daemon.
        // Only request registration after an authenticated connection was unavailable.
        let initial = registration.status
        let current = registration.registerIfNeeded()
        update(current == .requiresApproval ? .requiresApproval : .failed)
        if current == .requiresApproval { watchForApproval() }
        else { scheduleRetry(after: initial != .enabled && current == .enabled ? .milliseconds(250) : .seconds(30)) }
    }

    private func watchForApproval() {
        if approvalStarted == nil { approvalStarted = .now }
        retry?.cancel()
        retry = Task { [weak self] in
            // Check the local registration during initial setup, including while System Settings stays in front.
            let nextProbe = ContinuousClock.now + .seconds(30)
            while let started = self?.approvalStarted, ContinuousClock.now - started < .seconds(60),
                  ContinuousClock.now < nextProbe {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                if self?.registration.status == .enabled { break }
            }
            if self?.registration.status != .enabled {
                do { try await Task.sleep(until: nextProbe, clock: .continuous) } catch { return }
            }
            self?.refreshIfNeeded()
        }
    }

    private func scheduleRetry(after delay: Duration) {
        retry?.cancel()
        retry = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            self?.refreshIfNeeded()
        }
    }

    private func update(_ next: MacLidPowerStatus) {
        guard status != next else { return }
        status = next
        MacLidPowerLog.logger.notice("Lid request state=\(next.rawValue, privacy: .public) requested=\(self.desired == true)")
        report(next)
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        retry?.cancel()
        replyTimeout?.cancel()
        if let foreground { NotificationCenter.default.removeObserver(foreground) }
        foreground = nil
        guard let channel else { return }
        self.channel = nil
        // A connection also relinquishes its request if the app exits before this reply.
        channel.setHeld(false) { _ in channel.invalidate() }
        Task {
            try? await Task.sleep(for: .seconds(2))
            channel.invalidate()
        }
    }
}
