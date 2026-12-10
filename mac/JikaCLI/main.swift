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
    case let command? where ["send", "open", "browser"].contains(command): try runPeerCommand(command, args: args.dropFirst())
    default: throw CommandError(usage)
    }
} catch {
    FileHandle.standardError.write(Data(("jika: " + terminalSafe(error.localizedDescription) + "\n").utf8))
    exit(1)
}
