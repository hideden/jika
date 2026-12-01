import Darwin
import Foundation
import IOKit

/// All calls run on the daemon's serial queue. Each XPC connection owns at most one hold.
final class LidPowerState {
    private let journal: LidPowerJournal
    private let readDisabled: () -> Bool?
    private let setDisabled: (Bool) -> Bool
    private let confirmEffective: (Bool) -> Bool
    private var holders: Set<UUID> = []

    init(journal: LidPowerJournal, readDisabled: @escaping () -> Bool?, setDisabled: @escaping (Bool) -> Bool,
         confirmEffective: @escaping (Bool) -> Bool) {
        self.journal = journal
        self.readDisabled = readDisabled
        self.setDisabled = setDisabled
        self.confirmEffective = confirmEffective
    }

    func setHeld(_ held: Bool, for client: UUID) -> Bool {
        if !held {
            holders.remove(client)
            return recoverIfIdle()
        }
        if holders.isEmpty {
            guard recoverIfIdle(), let disabled = readDisabled() else { return false }
            if !disabled {
                // Do not take ownership while the kernel and the administrator's preference disagree.
                guard confirmEffective(false) else { return false }
                // Persist our obligation before pmset can change the system-wide preference.
                guard journal.begin() else { return false }
                guard setDisabled(true), readDisabled() == true else {
                    _ = recoverIfIdle()
                    return false
                }
            }
            guard confirmEffective(true) else {
                _ = recoverIfIdle()
                return false
            }
        }
        holders.insert(client)
        return true
    }

    @discardableResult func recoverIfIdle() -> Bool {
        guard holders.isEmpty else { return true }
        guard let owned = journal.exists() else { return false }
        guard owned else { return true }
        guard let disabled = readDisabled() else { return false }
        if disabled {
            guard setDisabled(false), readDisabled() == false else { return false }
        }
        guard confirmEffective(false) else { return false }
        return journal.finish()
    }

    func shutDown() -> Bool {
        holders.removeAll()
        return recoverIfIdle()
    }
}

/// The marker lives across reboots. Its presence means JIKA observed sleep enabled before changing it.
final class LidPowerJournal {
    let directory: Int32
    private let owner: uid_t
    private let marker = "restore-sleep"

    init?(parentPath: String, owner: uid_t) {
        self.owner = owner
        let parent = open(parentPath, O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else { return nil }
        defer { close(parent) }
        var info = stat()
        guard fstat(parent, &info) == 0, info.st_uid == owner, info.st_mode & 0o022 == 0 else { return nil }
        let name = JIKALidPowerService.name
        if mkdirat(parent, name, 0o700) == 0 {
            guard fsync(parent) == 0 else { return nil }
        } else if errno != EEXIST {
            return nil
        }
        let fd = openat(parent, name, O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        // pmset inherits this same open file description on stdin. Even if the daemon dies
        // mid-write, its replacement cannot restore until the orphaned pmset has exited.
        guard fstat(fd, &info) == 0, info.st_uid == owner, info.st_mode & 0o077 == 0,
              flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            return nil
        }
        directory = fd
    }

    deinit { close(directory) }

    func exists() -> Bool? {
        var info = stat()
        guard fstatat(directory, marker, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            return errno == ENOENT ? false : nil
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == owner, info.st_nlink == 1,
              info.st_mode & 0o077 == 0, info.st_size == 0 else { return nil }
        return true
    }

    func begin() -> Bool {
        let fd = openat(directory, marker, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return fsync(directory) == 0 && fcntl(fd, F_FULLFSYNC) == 0
    }

    func finish() -> Bool {
        guard unlinkat(directory, marker, 0) == 0 else { return false }
        return fcntl(directory, F_FULLFSYNC) == 0
    }
}

struct LidPowerSettings {
    let journal: LidPowerJournal

    func readDisabled() -> Bool? {
        guard let output = run(["-g"], captureOutput: true) else { return nil }
        return Self.parse(output)
    }

    static func parse(_ output: String) -> Bool? {
        let lines = output.components(separatedBy: .newlines)
        // Only the system-wide section describes this persisted setting. Later sections can
        // include process names and strings provided by other apps.
        guard let header = lines.firstIndex(of: "System-wide power settings:") else {
            return lines.contains("Currently in use:") ? false : nil
        }
        for line in lines.dropFirst(header + 1) {
            if let first = line.first, !first.isWhitespace { break }
            let fields = line.split(whereSeparator: { $0.isWhitespace })
            if fields.first == "SleepDisabled" {
                guard fields.count == 2 else { return nil }
                switch fields[1] {
                case "1": return true
                case "0": return false
                default: return nil
                }
            }
        }
        return false
    }

    func setDisabled(_ disabled: Bool) -> Bool {
        run(["-a", "disablesleep", disabled ? "1" : "0"], captureOutput: false) != nil
    }

    func confirmEffective(_ disabled: Bool) -> Bool {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != IO_OBJECT_NULL else { return false }
        defer { IOObjectRelease(root) }
        // pmset commits the preference before powerd applies it to the kernel.
        for attempt in 0...20 {
            let property = IORegistryEntryCreateCFProperty(root, "SleepDisabled" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue()
            // On a fresh system the root domain starts with sleep enabled and only publishes
            // this key once powerd applies a preference.
            let current = property == nil ? false : (property as? Bool)
            if current == disabled { return true }
            if attempt < 20 { Thread.sleep(forTimeInterval: 0.1) }
        }
        return false
    }

    private func run(_ arguments: [String], captureOutput: Bool) -> String? {
        let command = Process()
        command.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        command.arguments = arguments
        command.environment = [:]
        command.standardInput = FileHandle(fileDescriptor: journal.directory, closeOnDealloc: false)
        command.standardError = FileHandle.nullDevice
        let pipe = captureOutput ? Pipe() : nil
        command.standardOutput = pipe?.fileHandleForWriting ?? FileHandle.nullDevice
        do {
            try command.run()
            try pipe?.fileHandleForWriting.close()
            let data = try pipe?.fileHandleForReading.readToEnd()
            command.waitUntilExit()
            guard command.terminationReason == .exit, command.terminationStatus == EXIT_SUCCESS else { return nil }
            return data.map { String(decoding: $0, as: UTF8.self) } ?? ""
        } catch {
            return nil
        }
    }
}
