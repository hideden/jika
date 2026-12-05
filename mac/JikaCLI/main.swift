import Darwin
import Foundation
import Security
import JIKACommandChannel

let usage = """
Usage: jika mcp
       jika send FILE --to DEVICE [--folder NAME_OR_ID]
DEVICE is the paired Mac's name or full peer ID. JIKA confirms each send.
"""

struct CommandError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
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

func send(_ args: ArraySlice<String>) throws {
    guard let path = args.first else { throw CommandError(usage) }
    var fields: [String: String] = [:]
    var options = args.dropFirst().makeIterator()
    while let flag = options.next() {
        guard ["--to", "--folder"].contains(flag), fields[flag] == nil, let value = options.next(),
              !value.isEmpty else { throw CommandError(usage) }
        fields[flag] = value
    }
    guard let target = fields["--to"] else { throw CommandError(usage) }
    let file = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
    guard file >= 0 else { throw CommandError("Cannot open \(path): \(String(cString: strerror(errno)))") }
    defer { close(file) }
    var info = stat()
    guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw CommandError("Choose a regular file. Package an app as a ZIP first.") }
    var request = ["target": target]
    request["folder"] = fields["--folder"]
    var data = try JSONEncoder().encode(request)
    data.append(10)
    guard data.count <= 65536 else { throw CommandError("Request too large.") }
    let fd = try connectToApp()
    defer { close(fd) }
    guard jika_send_mode(fd, Int8(JikaSend), file) == 0, MCPSocket.writeAll(data, to: fd) else { throw POSIXError(.EPIPE) }
    var response = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while response.count <= 65536 {
        let n = Darwin.read(fd, &buffer, buffer.count)
        if n < 0 && errno == EINTR { continue }
        guard n > 0 else { throw CommandError("JIKA closed the connection before confirming delivery.") }
        response.append(contentsOf: buffer.prefix(n))
        if let end = response.firstIndex(of: 10) {
            let result = try JSONDecoder().decode([String: String].self, from: response.prefix(upTo: end))
            if let message = result["error"] { throw CommandError(message) }
            guard let saved = result["saved"] else { throw CommandError("Invalid reply from JIKA.") }
            print(saved)
            return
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
    case "send": try send(args.dropFirst())
    default: throw CommandError(usage)
    }
} catch {
    FileHandle.standardError.write(Data(("jika: " + error.localizedDescription + "\n").utf8))
    exit(1)
}
