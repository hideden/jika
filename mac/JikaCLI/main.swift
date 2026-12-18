import Darwin
import Foundation
import Security
import JIKACommandChannel

let usage = """
Usage: jika mcp
       jika list
       jika send FILE [--to DEVICE] [--folder NAME_OR_ID]
       jika open FILE [--to DEVICE]
       jika browser URL [--to DEVICE]
       jika notify [MESSAGE] [--open home|terminal|screen|files|URL] [--to DEVICE]
       jika notification [status|on|off|list]
       jika notification device DEVICE [status|on|off]

'notification on' sets this tab's bell. 'notification device' is a setting for
that device across all tabs. Use 'jika list' to see both NOTIFY and DELIVERY.
notify sends a one-time message even when the tab bell is off. MESSAGE is
always text (one line, up to 320 UTF-8 bytes). --open controls the tap:
  home       Connect to this Mac and show its available tools.
  terminal   Return to this JIKA terminal tab (default inside a tab).
  screen     Open screen sharing on the receiving device.
  files      Open the shared folders on the receiving device.
  URL        Open HTTP(S) in the JIKA browser via this Mac on tap.
Outside JIKA the default is home and this Mac asks before sending.
--to limits delivery to one enabled device by name or full ID. Without it,
eligible devices receive the notification, plus this Mac for home and terminal.

Use 'jika list' to see connections and full peer IDs. Omit --to with one available
destination, or specify its name or full ID. On a work Mac, 'return' sends the file
back over the existing connection. Choose where to save it on the controlling Mac.
"""

struct CommandError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

// Replies can carry text from another device. Keep it from driving the terminal.
func terminalSafe(_ text: String) -> String {
    String(String.UnicodeScalarView(text.unicodeScalars.filter {
        $0 == "\n" || $0 == "\t" || !($0.value < 0x20 || (0x7F...0x9F).contains($0.value))
    }))
}

func containingApp() throws -> Bundle {
    var size: UInt32 = 0
    _ = _NSGetExecutablePath(nil, &size)
    var bytes = [CChar](repeating: 0, count: Int(size))
    guard _NSGetExecutablePath(&bytes, &size) == 0 else { throw CommandError("Cannot locate the JIKA app.") }
    let executable = URL(fileURLWithPath: String(cString: bytes)).resolvingSymlinksInPath()
    let app = executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    guard let bundle = Bundle(url: app), bundle.bundleIdentifier != nil else {
        throw CommandError("Run jika from its JIKA app bundle or a symlink to it.")
    }
    return bundle
}

// The socket pathname and user ID alone don't authenticate the recipient of the file descriptor.
func isMatchingApp(_ fd: Int32, bundle: Bundle) -> Bool {
    var token = audit_token_t()
    var length = socklen_t(MemoryLayout.size(ofValue: token))
    guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &length) == 0,
          length == MemoryLayout.size(ofValue: token) else { return false }
    let attributes = [kSecGuestAttributeAudit as String: Data(bytes: &token, count: Int(length))] as CFDictionary
    let flags = SecCSFlags()
    var peer: SecCode?
    var app: SecStaticCode?
    var requirement: SecRequirement?
    guard SecCodeCopyGuestWithAttributes(nil, attributes, flags, &peer) == errSecSuccess, let peer,
          SecStaticCodeCreateWithPath(bundle.bundleURL as CFURL, flags, &app) == errSecSuccess, let app,
          SecCodeCopyDesignatedRequirement(app, flags, &requirement) == errSecSuccess, let requirement else { return false }
    return SecCodeCheckValidity(peer, flags, requirement) == errSecSuccess
}

func connectToApp() throws -> Int32 {
    let app = try containingApp()
    guard let id = app.bundleIdentifier else { throw CommandError("Cannot identify the JIKA app.") }
    let path = ProcessInfo.processInfo.environment["JIKA_MCP_SOCKET"] ?? MCPSocket.path(for: id)
    let fd = try MCPSocket.newSocket()
    do {
        _ = try MCPSocket.endpoint(path: path) { Darwin.connect(fd, $0, $1) }
        guard MCPSocket.sameUser(fd), isMatchingApp(fd, bundle: app) else { throw CommandError("The local socket does not belong to the matching signed JIKA app.") }
        return fd
    } catch {
        close(fd)
        throw CommandError("Open the matching JIKA app before running this command. \(error.localizedDescription)")
    }
}

func relay(_ source: Int32, to destination: Int32) {
    var buffer = [UInt8](repeating: 0, count: 16384)
    while true {
        let n = Darwin.read(source, &buffer, buffer.count)
        if n < 0 && errno == EINTR { continue }
        guard n > 0, MCPSocket.writeAll(Data(buffer.prefix(n)), to: destination) else { return }
    }
}

func runNotification(_ args: ArraySlice<String>) throws {
    if args.count == 1, args.first == "list" {
        print(terminalSafe(try commandReply(Int8(JikaList), expecting: "devices")))
        return
    }
    if args.count == 1, args.first == "--help" || args.first == "-h" {
        print(usage)
        return
    }
    var request: [String: String] = [:]
    let action: String
    if args.first == "device" {
        guard (2...3).contains(args.count), let peer = args.dropFirst().first, !peer.isEmpty else {
            throw CommandError(usage)
        }
        request["target"] = peer
        action = args.dropFirst(2).first ?? "status"
    } else {
        guard args.count <= 1 else { throw CommandError(usage) }
        guard let tab = ProcessInfo.processInfo.environment["JIKA_TAB_ID"], UUID(uuidString: tab) != nil else {
            throw CommandError("Run this command from a JIKA terminal tab.")
        }
        request["tab"] = tab
        action = args.first ?? "status"
    }
    guard ["status", "on", "off"].contains(action) else { throw CommandError(usage) }
    request["action"] = action
    print(terminalSafe(try commandReply(Int8(JikaNotification), request: request, expecting: "notification")))
}

func runNotify(_ args: ArraySlice<String>) throws {
    var target: String?, message: String?, open: String?
    var options = args.makeIterator()
    while let argument = options.next() {
        if argument == "--to" {
            guard target == nil, let name = options.next(), !name.isEmpty, !name.hasPrefix("--") else {
                throw CommandError(usage)
            }
            target = name
        } else if argument == "--open" {
            guard open == nil, let value = options.next(), !value.isEmpty, !value.hasPrefix("-") else {
                throw CommandError(usage)
            }
            open = value
        } else if argument == "--help" || argument == "-h" {
            print(usage)
            return
        } else if argument == "--" {
            guard message == nil, let text = options.next(), !text.isEmpty, options.next() == nil else { throw CommandError(usage) }
            message = text
        } else {
            guard message == nil, !argument.hasPrefix("-"), !argument.isEmpty else { throw CommandError(usage) }
            message = argument
        }
    }
    var request: [String: String] = [:]
    request["tab"] = ProcessInfo.processInfo.environment["JIKA_TAB_ID"]
    request["target"] = target
    request["message"] = message
    request["open"] = open
    print(terminalSafe(try commandReply(Int8(JikaNotify), request: request, expecting: "notified")))
}

func runPeerCommand(_ command: String, args: ArraySlice<String>) throws {
    guard let value = args.first else { throw CommandError(usage) }
    let flags = command == "send" ? ["--to", "--folder"] : ["--to"]
    var fields: [String: String] = [:]
    var options = args.dropFirst().makeIterator()
    while let flag = options.next() {
        guard flags.contains(flag), fields[flag] == nil, let value = options.next(),
              !value.isEmpty else { throw CommandError(usage) }
        fields[flag] = value
    }
    var request = [String: String]()
    request["target"] = fields["--to"]
    if command == "browser" {
        request["url"] = value
        print(terminalSafe(try commandReply(Int8(JikaBrowser), request: request, expecting: "opened")))
        return
    }
    let path = value
    let file = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
    guard file >= 0 else { throw CommandError("Cannot open \(path): \(String(cString: strerror(errno)))") }
    defer { close(file) }
    var info = stat()
    guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw CommandError("Choose a regular file. Package an app as a ZIP first.") }
    request["folder"] = fields["--folder"]
    let sending = command == "send"
    print(terminalSafe(try commandReply(Int8(sending ? JikaSend : JikaOpen), request: request, file: file, expecting: sending ? "saved" : "opened")))
}

func commandReply(_ mode: Int8, request: [String: String] = [:], file: Int32 = -1, expecting key: String) throws -> String {
    var data = try JSONEncoder().encode(request)
    data.append(10)
    guard data.count <= 65536 else { throw CommandError("Request too large.") }
    let fd = try connectToApp()
    defer { close(fd) }
    guard jika_send_mode(fd, mode, file) == 0, MCPSocket.writeAll(data, to: fd) else { throw POSIXError(.EPIPE) }
    var response = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while response.count <= 65536 {
        let n = Darwin.read(fd, &buffer, buffer.count)
        if n < 0 && errno == EINTR { continue }
        guard n > 0 else { throw CommandError("JIKA closed the connection before replying.") }
        response.append(contentsOf: buffer.prefix(n))
        if let end = response.firstIndex(of: 10) {
            let result = try JSONDecoder().decode([String: String].self, from: response.prefix(upTo: end))
            if let message = result["error"] { throw CommandError(message) }
            guard let value = result[key] else { throw CommandError("Invalid reply from JIKA.") }
            return value
        }
    }
    throw CommandError("Invalid reply from JIKA.")
}

do {
    let args = Array(CommandLine.arguments.dropFirst())
    switch args.first {
    case "--help", "-h", "help": print(usage)
    case "mcp" where args.count == 1:
        let fd = try connectToApp()
        defer { close(fd) }
        guard jika_send_mode(fd, Int8(JikaMCP), -1) == 0 else { throw POSIXError(.EPIPE) }
        DispatchQueue.global().async { relay(STDIN_FILENO, to: fd); shutdown(fd, SHUT_WR) }
        relay(fd, to: STDOUT_FILENO)
    case "list" where args.count == 1: print(terminalSafe(try commandReply(Int8(JikaList), expecting: "devices")))
    case "notify": try runNotify(args.dropFirst())
    case "notification": try runNotification(args.dropFirst())
    case let command? where ["send", "open", "browser"].contains(command): try runPeerCommand(command, args: args.dropFirst())
    default: throw CommandError(usage)
    }
} catch {
    FileHandle.standardError.write(Data(("jika: " + terminalSafe(error.localizedDescription) + "\n").utf8))
    exit(1)
}
