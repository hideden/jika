import Darwin
import Foundation
import SystemConfiguration

private func isConsoleUser(_ uid: uid_t) -> Bool {
    var consoleUID: uid_t = 0
    guard let name = SCDynamicStoreCopyConsoleUser(nil, &consoleUID, nil) as String?,
          name != "loginwindow" else { return false }
    return uid != 0 && uid == consoleUID
}

private final class LidPowerClient: NSObject, JIKALidPowerProtocol {
    private let id = UUID()
    private let uid: uid_t
    private let daemon: LidPowerDaemon
    private var closed = false

    init(uid: uid_t, daemon: LidPowerDaemon) {
        self.uid = uid
        self.daemon = daemon
    }

    func setHeld(_ held: Bool, withReply reply: @escaping (Bool) -> Void) {
        daemon.queue.async {
            guard !self.closed, !held || isConsoleUser(self.uid) else { reply(false); return }
            reply(self.daemon.setHeld(held, for: self.id))
        }
    }

    func disconnect() {
        daemon.queue.async {
            self.closed = true
            _ = self.daemon.setHeld(false, for: self.id)
        }
    }
}

private final class LidPowerDaemon: NSObject, NSXPCListenerDelegate {
    let queue = DispatchQueue(label: "dev.hideden.jika.lid-power.requests")
    let state: LidPowerState
    private var retryPending = false

    init(state: LidPowerState) {
        self.state = state
    }

    func setHeld(_ held: Bool, for id: UUID) -> Bool {
        let success = state.setHeld(held, for: id)
        if !success { retryRecovery() }
        return success
    }

    func recover() {
        if !state.recoverIfIdle() { retryRecovery() }
    }

    private func retryRecovery() {
        guard !retryPending else { return }
        retryPending = true
        // A failed restore leaves its journal in place, even if the last GUI has quit.
        queue.asyncAfter(deadline: .now() + 5) {
            self.retryPending = false
            self.recover()
        }
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        let uid = connection.effectiveUserIdentifier
        guard isConsoleUser(uid) else { return false }
        let client = LidPowerClient(uid: uid, daemon: self)
        connection.exportedInterface = NSXPCInterface(with: JIKALidPowerProtocol.self)
        connection.exportedObject = client
        connection.interruptionHandler = { [weak connection] in
            client.disconnect()
            connection?.invalidate()
        }
        connection.invalidationHandler = { client.disconnect() }
        connection.resume()
        return true
    }
}

guard geteuid() == 0, let journal = LidPowerJournal(parentPath: "/private/var/db", owner: 0) else { exit(EX_TEMPFAIL) }
let settings = LidPowerSettings(journal: journal)
let state = LidPowerState(journal: journal, readDisabled: settings.readDisabled, setDisabled: settings.setDisabled,
                          confirmEffective: settings.confirmEffective)
private let daemon = LidPowerDaemon(state: state)
// launchd starts us at boot as well as on demand. Reconcile an interrupted previous run before serving.
daemon.queue.sync { daemon.recover() }
let listener = NSXPCListener(machServiceName: JIKALidPowerService.name)
listener.setConnectionCodeSigningRequirement(
    "anchor apple generic and certificate leaf[subject.OU] = \"SG3PM7G86Y\" and " +
    "(identifier \"dev.hideden.jika-mac\" or identifier \"dev.hideden.jika-mac.dev\")"
)
listener.delegate = daemon

signal(SIGTERM, SIG_IGN)
let termination = DispatchSource.makeSignalSource(signal: SIGTERM, queue: daemon.queue)
termination.setEventHandler {
    listener.invalidate()
    exit(state.shutDown() ? EXIT_SUCCESS : EXIT_FAILURE)
}
termination.resume()
listener.resume()
dispatchMain()
