#if os(macOS)
import Darwin
import Foundation

struct ShellHostError: LocalizedError {
    let key: String
    init(_ key: String) { self.key = key }
    var errorDescription: String? { TerminalFrame.localizedEndReason(key) }
}

@MainActor
final class ShellHost {
    enum ExitCause {
        case shellExit, failure
    }

    private(set) var isReady = false
    private(set) var sixelEnabled = false

    var onOutput: ((Data) -> Void)?
    var onTitle: ((String) -> Void)?
    var onExit: ((String, ExitCause) -> Void)?

    private var process: Process?
    /// The jika-shell helper. The login shell is its only child.
    var processID: pid_t? { process.map(\.processIdentifier) }

    /// Read only our login shell's cwd. A command's own chdir (e.g. a build
    /// tool descending into a temporary folder) shouldn't rename this tab.
    var shellDirectory: String? {
        guard let process, process.isRunning else { return nil }
        let helper = process.processIdentifier
        var shell: pid_t = 0
        guard proc_listchildpids(helper, &shell, Int32(MemoryLayout<pid_t>.size)) > 0, shell > 1 else { return nil }
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(shell, PROC_PIDVNODEPATHINFO, 0, &info, size) == size,
              TrustedTerminals.parent(of: shell) == helper else { return nil }
        return withUnsafeBytes(of: &info.pvi_cdir.vip_path) { bytes in
            let path = bytes.prefix { $0 != 0 }
            guard path.first == UInt8(ascii: "/") else { return nil }
            return String(bytes: path, encoding: .utf8)
        }
    }

    private var input: DispatchIO?
    private var output: DispatchIO?
    private var pendingInput = Data()
    private var writingBytes = 0
    private var received = Data()
    private var terminalOpen = false
    private var outputPaused = false
    private var pumpingOutput = false
    private var readInFlight = false
    private var readFailure: String?

    // The parent and its child use private pipes for these length-prefixed frames.
    private enum Frame: UInt8 {
        case open = 79, input = 73, resize = 82, output = 68, title = 84, exit = 69
    }

    private static let maximumPayload = 16_384
    // Room for a large paste to wait until the PTY's reader catches up.
    private static let maximumQueuedInput = 4 * 1024 * 1024
    private static let maximumTitlePayload = 255
    private static let invalidTitleCharacters = CharacterSet.controlCharacters.union(.newlines)

    deinit {
        input?.close(flags: .stop)
        output?.close(flags: .stop)
        if let process, process.isRunning { process.terminate() }
    }

    func launch(in directory: URL = FileManager.default.homeDirectoryForCurrentUser,
                environment: [String: String]? = nil, enableSixel: Bool = false,
                preferences: UserDefaults = .standard, tabID: UUID? = nil) throws {
        guard process == nil else { throw ShellHostError("terminal.already.running") }
        guard let executable = Bundle.main.executableURL?.deletingLastPathComponent()
            .appendingPathComponent("jika-shell"),
              FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw ShellHostError("terminal.helper.missing")
        }
        let toHelper = Pipe()
        let fromHelper = Pipe()
        let writer = toHelper.fileHandleForWriting
        guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        let child = Process()
        child.executableURL = executable
        child.currentDirectoryURL = directory
        var variables = environment ?? ProcessInfo.processInfo.environment
        // The tab ID is a routing hint, never authorization. Don't inherit another shell's ID.
        variables["JIKA_TAB_ID"] = tabID?.uuidString
        if environment == nil, let language = Self.defaultLanguage(for: variables) { variables["LANG"] = language }
        let addCommandToPath = preferences.object(forKey: MacLaunchPreferences.addCommandToPathKey) as? Bool
            ?? MacLaunchPreferences.addCommandToPathByDefault
        if addCommandToPath {
            let helpers = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers").path
            let inheritedPath = variables["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
            let otherDirectories = inheritedPath.components(separatedBy: ":").filter { $0 != helpers && $0 != helpers + "/" }
            variables["PATH"] = ([helpers] + otherDirectories).joined(separator: ":")
        }
        var sixelForChild = false
        let terminfo = Bundle.main.url(forResource: "TerminalAssets", withExtension: "bundle")?
            .appendingPathComponent("terminfo", isDirectory: true)
        if enableSixel, let terminfo, FileManager.default.isReadableFile(atPath: terminfo.path) {
            variables["JIKA_SIXEL_TTY"] = "1"
            variables["TERMINFO_DIRS"] = terminfo.path + ":" + (variables["TERMINFO_DIRS"] ?? "")
            // Codex uses TERM to discover SIXEL when there is no TERM_PROGRAM override.
            variables.removeValue(forKey: "TERM_PROGRAM")
            sixelForChild = true
        }
        child.environment = variables
        child.standardInput = toHelper
        child.standardOutput = fromHelper
        // The child's stderr is diagnostic text, distinct from its framed stdout.
        child.standardError = FileHandle.standardError
        try child.run()

        process = child
        sixelEnabled = sixelForChild
        input = Self.channel(for: writer)
        let reader = Self.channel(for: fromHelper.fileHandleForReading)
        output = reader
        isReady = true
        pumpOutput()
    }

    static func defaultTitle(environment: [String: String]? = nil) -> String {
        // Match how the helper selects the login shell.
        let variables = environment ?? ProcessInfo.processInfo.environment
        let path: String
        if let configured = variables["SHELL"], configured.hasPrefix("/") {
            path = configured
        } else if let shell = getpwuid(getuid())?.pointee.pw_shell,
                  let account = String(validatingCString: shell), account.hasPrefix("/") {
            path = account
        } else {
            return "zsh"
        }
        return sanitizedBasename(String(path.split(separator: "/").last ?? "")) ?? "zsh"
    }

    // An app opened from Finder has no locale variables, and its shell would
    // handle UTF-8 text as C-locale bytes. Terminal.app supplies LANG likewise.
    static func defaultLanguage(for variables: [String: String], locale: Locale = .current,
                                preferredLanguages: [String] = Locale.preferredLanguages) -> String? {
        guard ["LANG", "LC_ALL", "LC_CTYPE"].allSatisfy({ variables[$0]?.isEmpty != false }) else { return nil }
        // Locale.current speaks one of the app's own languages; the first preferred language is the user's.
        let preferred = preferredLanguages.first.map { Locale.Language(identifier: $0) }
        let candidates = [(preferred?.languageCode, locale.region), (preferred?.languageCode, preferred?.region),
                          (locale.language.languageCode, locale.region)]
        let categories = LC_COLLATE_MASK | LC_CTYPE_MASK | LC_MESSAGES_MASK | LC_MONETARY_MASK |
            LC_NUMERIC_MASK | LC_TIME_MASK
        for case (let language?, let region?) in candidates {
            let name = "\(language.identifier)_\(region.identifier).UTF-8"
            if let installed = newlocale(categories, name, nil) {
                freelocale(installed)
                return name
            }
        }
        return "en_US.UTF-8"
    }

    private static func sanitizedBasename(_ name: String) -> String? {
        guard name.rangeOfCharacter(from: invalidTitleCharacters) == nil else { return nil }
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed != ".", trimmed != "..", !trimmed.contains("/") else { return nil }
        return trimmed
    }

    private static func channel(for handle: FileHandle) -> DispatchIO {
        let channel = DispatchIO(type: .stream, fileDescriptor: handle.fileDescriptor, queue: .main) { _ in
            try? handle.close()
        }
        channel.setLimit(lowWater: 1)
        return channel
    }

    func open(columns: Int, rows: Int, pixels: CGSize? = nil) throws {
        guard isReady, !terminalOpen else { throw ShellHostError("terminal.shell.start.failed") }
        try send(.open, payload: sizePayload(columns: columns, rows: rows, pixels: pixels))
        terminalOpen = true
    }

    func write(_ bytes: Data) throws {
        guard terminalOpen, (1...Self.maximumPayload).contains(bytes.count) else {
            throw ShellHostError("terminal.input.unavailable")
        }
        try send(.input, payload: bytes)
    }

    func resize(columns: Int, rows: Int, pixels: CGSize? = nil) throws {
        guard terminalOpen else { throw ShellHostError("terminal.closed.state") }
        try send(.resize, payload: sizePayload(columns: columns, rows: rows, pixels: pixels))
    }

    func setOutputPaused(_ paused: Bool) {
        guard outputPaused != paused else { return }
        outputPaused = paused
        guard !paused, let channel = output else { return }
        Task { [weak self, weak channel] in
            guard let self, let channel, self.output === channel else { return }
            self.pumpOutput()
        }
    }

    func stop() {
        // Callbacks from a previous shell are ignored even if a new one has opened.
        let child = process
        process = nil
        input?.close(flags: .stop)
        output?.close(flags: .stop)
        input = nil
        output = nil
        pendingInput = Data()
        received = Data()
        writingBytes = 0
        outputPaused = false
        readInFlight = false
        readFailure = nil
        terminalOpen = false
        isReady = false
        sixelEnabled = false
        if let child, child.isRunning { child.terminate() }
    }

    private func finish(_ reason: String, cause: ExitCause = .failure) {
        stop()
        onExit?(reason, cause)
    }

    private func pumpOutput() {
        guard !pumpingOutput else { return }
        pumpingOutput = true
        defer { pumpingOutput = false }
        while let channel = output, !outputPaused {
            deliverFrames(from: channel)
            // Delivery callbacks can stop or replace the shell or apply pressure.
            guard output === channel else { continue }
            guard !outputPaused, !readInFlight else { return }
            if let failure = readFailure {
                finish(failure)
            } else {
                read(from: channel)
                return
            }
        }
    }

    private func read(from channel: DispatchIO) {
        let requested = Self.maximumPayload
        var bytesRead = 0
        readInFlight = true
        channel.read(offset: 0, length: requested, queue: .main) { [weak self, weak channel] done, chunk, error in
            MainActor.assumeIsolated {
                guard let self, let channel, self.output === channel else { return }
                if let chunk, !chunk.isEmpty {
                    bytesRead += chunk.count
                    self.received.append(Data(chunk))
                }
                if done || error != 0 {
                    self.readInFlight = false
                    if error != 0 {
                        self.readFailure = "terminal.output.unreadable"
                    } else if bytesRead != requested {
                        self.readFailure = "terminal.helper.disconnected"
                    }
                }
                self.pumpOutput()
            }
        }
    }

    private func deliverFrames(from channel: DispatchIO) {
        // Stop at a frame boundary. At most one small DispatchIO read remains
        // outstanding and the pipe then propagates pressure to the PTY.
        while output === channel && !outputPaused && received.count >= 5 {
            let start = received.startIndex
            let body = start + 5
            let length = received[(start + 1)..<body].reduce(0) { ($0 << 8) | Int($1) }
            let type = Frame(rawValue: received[start])
            guard (type == .output && terminalOpen && (1...Self.maximumPayload).contains(length)) ||
                  (type == .title && length <= Self.maximumPayload) ||
                  (type == .exit && length <= 512) else {
                finish("terminal.response.invalid")
                return
            }
            guard received.count >= 5 + length else { return }
            let end = body + length
            let payload = received.subdata(in: body..<end)
            received.removeSubrange(start..<end)
            if type == .title {
                // Optional metadata can be dropped without interrupting the shell.
                guard terminalOpen, (1...Self.maximumTitlePayload).contains(length),
                      let name = String(data: payload, encoding: .utf8),
                      let title = Self.sanitizedBasename(name) else { continue }
                onTitle?(title)
            } else if type == .exit {
                let reason = String(data: payload, encoding: .utf8)
                let cause: ExitCause = terminalOpen && reason != nil ? .shellExit : .failure
                finish(reason.flatMap { $0.isEmpty ? nil : $0 } ?? "terminal.closed.message", cause: cause)
                return
            } else {
                onOutput?(payload)
            }
        }
    }

    private func sizePayload(columns: Int, rows: Int, pixels: CGSize?) throws -> Data {
        guard (1...500).contains(columns), (1...300).contains(rows) else {
            throw ShellHostError("terminal.dimensions.invalid")
        }
        var values = [columns, rows]
        if let pixels {
            let limit = CGFloat(UInt16.max)
            guard (1...limit).contains(pixels.width), (1...limit).contains(pixels.height) else {
                throw ShellHostError("terminal.dimensions.invalid")
            }
            values += [Int(pixels.width), Int(pixels.height)]
        }
        return Data(values.flatMap { [UInt8($0 >> 8), UInt8(truncatingIfNeeded: $0)] })
    }

    private func send(_ type: Frame, payload: Data) throws {
        guard let input else { throw ShellHostError("terminal.input.closed") }
        let count = payload.count
        guard writingBytes + pendingInput.count + 5 + count <= Self.maximumQueuedInput else {
            throw ShellHostError("terminal.input.queue.full")
        }
        pendingInput.append(contentsOf: [type.rawValue, 0, 0, UInt8(count >> 8), UInt8(truncatingIfNeeded: count)])
        pendingInput.append(payload)
        flush(to: input)
    }

    private func flush(to channel: DispatchIO) {
        guard writingBytes == 0, !pendingInput.isEmpty else { return }
        let bytes = pendingInput.withUnsafeBytes { DispatchData(bytes: $0) }
        writingBytes = pendingInput.count
        pendingInput = Data()
        channel.write(offset: 0, data: bytes, queue: .main) { [weak self, weak channel] done, _, error in
            MainActor.assumeIsolated {
                guard let self, let channel, self.input === channel, done else { return }
                self.writingBytes = 0
                if error != 0 {
                    // The helper may already have closed stdin during natural
                    // exit. Let the read side drain its final output and exit frame.
                    channel.close(flags: .stop)
                    self.input = nil
                    self.pendingInput = Data()
                } else {
                    self.flush(to: channel)
                }
            }
        }
    }
}
#endif
