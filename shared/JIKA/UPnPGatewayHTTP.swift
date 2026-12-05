import Darwin
import Foundation

/// Numeric, interface-local HTTP for UPnP. Do not follow redirects, use a
/// system proxy, or grant HTTP exceptions to other app connections.
struct UPnPGatewayHTTP: Sendable {
    let gateway: String
    private let gatewayIP: in_addr
    private let localIP: in_addr
    private static let maxBody = 128 * 1024

    init?(gateway: String, local: String) {
        var destination = in_addr()
        var source = in_addr()
        guard inet_pton(AF_INET, gateway, &destination) == 1, inet_pton(AF_INET, local, &source) == 1,
              LANInterfaceAddresses.current().sharesLAN(local: local, peer: gateway) else { return nil }
        self.gateway = gateway
        gatewayIP = destination
        localIP = source
    }

    static func url(_ value: String, relativeTo base: URL? = nil, gateway: String) -> URL? {
        guard value.utf8.count <= 2048, let url = URL(string: value, relativeTo: base)?.absoluteURL,
              url.scheme?.lowercased() == "http", url.host == gateway, url.user == nil, url.password == nil,
              url.fragment == nil, let fields = URLComponents(url: url, resolvingAgainstBaseURL: true),
              fields.port.map({ (1...65535).contains($0) }) ?? true else { return nil }
        return url
    }

    func discover() -> URL? {
        guard let fd = openSocket(type: SOCK_DGRAM) else { return nil }
        defer { close(fd) }
        let multicast = "239.255.255.250"
        func search(_ destination: String, host: String) {
            var address = in_addr()
            guard inet_pton(AF_INET, destination, &address) == 1 else { return }
            let search = "M-SEARCH * HTTP/1.1\r\nHOST: \(host):1900\r\nMAN: \"ssdp:discover\"\r\n" +
                (host == multicast ? "MX: 1\r\n" : "") +
                "ST: urn:schemas-upnp-org:device:InternetGatewayDevice:1\r\n\r\n"
            _ = withAddress(address, port: 1900) { peer, length in
                Data(search.utf8).withUnsafeBytes { sendto(fd, $0.baseAddress, $0.count, 0, peer, length) }
            }
        }
        // XG-100NE answers a unicast datagram with the IGD v1 multicast Host
        // header. Send both forms directly to the gateway before using multicast.
        search(gateway, host: multicast)
        search(gateway, host: gateway)
        if let location = discoverReply(fd, timeout: 0.35) { return location }
        var source = localIP
        var ttl: UInt8 = 1
        if setsockopt(fd, IPPROTO_IP, IP_MULTICAST_IF, &source, socklen_t(MemoryLayout.size(ofValue: source))) == 0,
           setsockopt(fd, IPPROTO_IP, IP_MULTICAST_TTL, &ttl, 1) == 0 {
            search(multicast, host: multicast)
        }
        return discoverReply(fd, timeout: 1.25)
    }

    private func discoverReply(_ fd: Int32, timeout: TimeInterval) -> URL? {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var bytes = [UInt8](repeating: 0, count: 8192)
        while wait(fd, events: POLLIN, until: deadline) {
            var sender = sockaddr_in()
            var size = socklen_t(MemoryLayout.size(ofValue: sender))
            let n = withUnsafeMutablePointer(to: &sender) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { peer in
                    bytes.withUnsafeMutableBytes { recvfrom(fd, $0.baseAddress, $0.count, 0, peer, &size) }
                }
            }
            guard n > 0, sender.sin_addr.s_addr == gatewayIP.s_addr,
                  let response = String(bytes: bytes.prefix(n), encoding: .utf8) else { continue }
            let lines = response.components(separatedBy: "\r\n")
            guard let status = lines.first, status.hasPrefix("HTTP/1."), status.split(separator: " ").dropFirst().first == "200" else { continue }
            for line in lines.dropFirst() {
                guard let split = line.firstIndex(of: ":"), line[..<split].lowercased() == "location" else { continue }
                let value = line[line.index(after: split)...].trimmingCharacters(in: .whitespaces)
                if let url = Self.url(value, gateway: gateway) { return url }
            }
        }
        return nil
    }

    func request(_ url: URL, soapAction: String? = nil, body: Data? = nil) throws -> Data {
        guard Self.url(url.absoluteString, gateway: gateway) != nil,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let port = UInt16(exactly: parts.port ?? 80), let fd = openSocket(type: SOCK_STREAM) else { throw UPnPError.invalid }
        defer { close(fd) }
        let deadline = ProcessInfo.processInfo.systemUptime + 1.5
        let started = withAddress(gatewayIP, port: port) { connect(fd, $0, $1) }
        guard started == 0 || (errno == EINPROGRESS && wait(fd, events: POLLOUT, until: deadline)) else { throw UPnPError.invalid }
        var error: Int32 = 0
        var size = socklen_t(MemoryLayout.size(ofValue: error))
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &size) == 0, error == 0 else { throw UPnPError.invalid }
        let target = (parts.percentEncodedPath.isEmpty ? "/" : parts.percentEncodedPath) + (parts.percentEncodedQuery.map { "?" + $0 } ?? "")
        var header = "\(body == nil ? "GET" : "POST") \(target) HTTP/1.1\r\nHost: \(gateway):\(port)\r\nConnection: close\r\n"
        if let body, let soapAction {
            header += "Content-Type: text/xml; charset=\"utf-8\"\r\nSOAPAction: \"\(soapAction)\"\r\nContent-Length: \(body.count)\r\n"
        }
        var request = Data((header + "\r\n").utf8)
        if let body { request.append(body) }
        var sent = 0
        while sent < request.count {
            guard wait(fd, events: POLLOUT, until: deadline) else { throw UPnPError.invalid }
            let n = request.withUnsafeBytes { send(fd, $0.baseAddress!.advanced(by: sent), $0.count - sent, 0) }
            guard n > 0 else { throw UPnPError.invalid }
            sent += n
        }

        var response = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while response.count <= Self.maxBody + 16384, wait(fd, events: POLLIN, until: deadline) {
            let n = buffer.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, 0) }
            guard n >= 0 else { throw UPnPError.invalid }
            response.append(contentsOf: buffer.prefix(n))
            if let body = try Self.responseBody(response, finished: n == 0) { return body }
            if n == 0 { break }
        }
        throw UPnPError.invalid
    }

    static func responseBody(_ data: Data, finished: Bool) throws -> Data? {
        let delimiter = Data("\r\n\r\n".utf8)
        guard let split = data.range(of: delimiter) else {
            if data.count > 8192 || finished { throw UPnPError.invalid }
            return nil
        }
        guard split.lowerBound <= 8192, let header = String(data: data[..<split.lowerBound], encoding: .utf8) else { throw UPnPError.invalid }
        let lines = header.components(separatedBy: "\r\n")
        guard let status = lines.first, status.hasPrefix("HTTP/1."),
              ["200", "500"].contains(status.split(separator: " ").dropFirst().first.map(String.init)) else { throw UPnPError.invalid }
        var fields: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let separator = line.firstIndex(of: ":") else { throw UPnPError.invalid }
            let key = line[..<separator].lowercased()
            guard fields[key] == nil || (key != "content-length" && key != "transfer-encoding") else { throw UPnPError.invalid }
            fields[key] = line[line.index(after: separator)...].trimmingCharacters(in: .whitespaces)
        }
        let body = data[split.upperBound...]
        if let transfer = fields["transfer-encoding"] {
            guard transfer.lowercased() == "chunked", fields["content-length"] == nil else { throw UPnPError.invalid }
            var result = Data()
            var offset = body.startIndex
            while let end = body.range(of: Data("\r\n".utf8), in: offset..<body.endIndex) {
                guard end.lowerBound - offset <= 128, let line = String(data: body[offset..<end.lowerBound], encoding: .ascii),
                      let size = Int(line.prefix { $0 != ";" }, radix: 16), size >= 0,
                      size <= maxBody - result.count else { throw UPnPError.invalid }
                offset = end.upperBound
                if size == 0 { return result }
                guard body.endIndex - offset >= size + 2 else { break }
                result.append(body[offset..<offset + size])
                offset += size
                guard body[offset] == 13, body[offset + 1] == 10 else { throw UPnPError.invalid }
                offset += 2
            }
        } else if let length = fields["content-length"] {
            guard let length = Int(length), (0...maxBody).contains(length) else { throw UPnPError.invalid }
            if body.count >= length { return Data(body.prefix(length)) }
        } else if finished && body.count <= maxBody {
            return Data(body)
        }
        if finished { throw UPnPError.invalid }
        return nil
    }

    private func openSocket(type: Int32) -> Int32? {
        let fd = socket(AF_INET, type, 0)
        guard fd >= 0 else { return nil }
        var one: Int32 = 1
        let size = socklen_t(MemoryLayout.size(ofValue: one))
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, size) == 0,
              // SO_DONTROUTE suppresses multicast SSDP on Darwin. Discovery
              // already binds its outbound interface and limits multicast TTL.
              (type == SOCK_DGRAM || setsockopt(fd, SOL_SOCKET, SO_DONTROUTE, &one, size) == 0),
              withAddress(localIP, port: 0, { bind(fd, $0, $1) }) == 0 else {
            close(fd)
            return nil
        }
        return fd
    }

    private func withAddress<T>(_ address: in_addr, port: UInt16,
                                _ body: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T {
        var peer = sockaddr_in()
        peer.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        peer.sin_family = sa_family_t(AF_INET)
        peer.sin_addr = address
        peer.sin_port = port.bigEndian
        return withUnsafePointer(to: &peer) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
    }

    private func wait(_ fd: Int32, events: Int32, until deadline: TimeInterval) -> Bool {
        let ms = (deadline - ProcessInfo.processInfo.systemUptime) * 1000
        guard ms > 0 else { return false }
        var descriptor = pollfd(fd: fd, events: Int16(events), revents: 0)
        return poll(&descriptor, 1, Int32(ms.rounded(.up))) > 0 &&
            descriptor.revents & Int16(events | POLLHUP) != 0
    }
}
