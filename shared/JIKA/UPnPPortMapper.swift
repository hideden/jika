import Foundation
import os

/// UPnP IGD uses the external port as the deletion key. Verify the mapping's
/// full identity before renewing or removing it, including after a lost reply.
enum UPnPPortMapper {
    private static let queue = DispatchQueue(label: "dev.hideden.jika.upnp", qos: .utility)

    private static func onQueue<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: work()) }
        }
    }

    static func attempt(gateway: String, localAddress: String, internalPort: UInt16,
                     suggestedExternalPort: UInt16, suggestedExternalAddress: String? = nil,
                     lifetime: UInt32) async -> GatewayMappingAttempt {
        guard !Task.isCancelled, internalPort >= 1024, suggestedExternalPort >= 1024, lifetime > 0 else { return .unavailable }
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        let work = { @Sendable () -> GatewayMappingAttempt in
            guard !cancelled.withLock({ $0 }), let transport = UPnPGatewayHTTP(gateway: gateway, local: localAddress),
                  let descriptionURL = transport.discover(),
                  let document = try? transport.request(descriptionURL),
                  let service = UPnPService.description(document, location: descriptionURL, gateway: gateway)
            else { return .unavailable }

            let mapping = UPnPMapping(local: localAddress, internalPort: internalPort, externalPort: suggestedExternalPort,
                                      seconds: lifetime, marker: "JIKA-" + UUID().uuidString.prefix(10)) { action, fields in
                try service.call(action, fields: fields, transport: transport)
            }
            guard let external = try? mapping.call("GetExternalIPAddress", [])["NewExternalIPAddress"],
                  !external.contains(":"), LANInterfaceAddresses.globalIP(external) == external,
                  suggestedExternalAddress == nil || external == suggestedExternalAddress else { return .unavailable }
            let seconds: UInt32
            do {
                guard let granted = try mapping.open(isCancelled: { cancelled.withLock { $0 } }) else { return .unavailable }
                seconds = granted
            } catch { return .uncertain }
            return .granted(GatewayPortLease(externalAddress: external, externalPort: suggestedExternalPort, lifetime: seconds,
                                    method: "UPnP", renew: {
                await onQueue { mapping.renew(minimumSeconds: seconds) }
            }, remove: {
                await onQueue { mapping.remove() }
            }))
        }
        return await withTaskCancellationHandler {
            await onQueue(work)
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
    }
}

enum UPnPError: Error, Equatable {
    case invalid
    case fault(Int)
    case unconfirmedMapping
}

struct UPnPMapping: Sendable {
    let local: String
    let internalPort: UInt16
    let externalPort: UInt16
    let seconds: UInt32
    let marker: String
    let call: @Sendable (String, [(String, String)]) throws -> [String: String]

    private var key: [(String, String)] {
        [("NewRemoteHost", ""), ("NewExternalPort", String(externalPort)), ("NewProtocol", "UDP")]
    }

    private func entry() throws -> [String: String]? {
        do { return try call("GetSpecificPortMappingEntry", key) }
        catch UPnPError.fault(714) { return nil }
    }

    private func owned(_ entry: [String: String]) -> Bool {
        entry["NewInternalClient"] == local && entry["NewInternalPort"] == String(internalPort) &&
            entry["NewPortMappingDescription"] == marker
    }

    private func addAndRead() throws -> UInt32? {
        // The request may have been committed even if the gateway lost its reply.
        do {
            _ = try call("AddPortMapping", key + [
                ("NewInternalPort", String(internalPort)), ("NewInternalClient", local),
                ("NewEnabled", "1"), ("NewPortMappingDescription", marker), ("NewLeaseDuration", String(seconds))
            ])
        } catch UPnPError.fault { return nil }
        catch { /* Verify whether the gateway committed the request. */ }
        guard let current = try? entry(), owned(current) else {
            remove()
            throw UPnPError.unconfirmedMapping
        }
        guard ["1", "true"].contains(current["NewEnabled"]?.lowercased() ?? ""),
              let remaining = current["NewLeaseDuration"].flatMap(UInt32.init),
              remaining > 0, remaining <= seconds else {
            remove()
            throw UPnPError.unconfirmedMapping
        }
        return remaining
    }

    func open(isCancelled: () -> Bool = { false }) throws -> UInt32? {
        do { guard try entry() == nil else { return nil } }
        catch { return nil } // No write was attempted.
        guard !isCancelled() else { return nil }
        return try addAndRead()
    }

    func renew(minimumSeconds: UInt32) -> Bool {
        guard let current = try? entry(), owned(current), let granted = try? addAndRead() else { return false }
        // Gateways can report remaining seconds instead of the original duration.
        guard granted >= minimumSeconds || minimumSeconds - granted == 1 else { remove(); return false }
        return true
    }

    func remove() {
        // Each attempt re-reads ownership. A router which lost our first reply
        // may have already handed the port to another application.
        for _ in 0..<2 {
            do {
                guard let current = try entry(), owned(current) else { return }
                _ = try call("DeletePortMapping", key)
                return
            } catch { continue }
        }
    }
}

struct UPnPService: Sendable {
    let type: String
    let url: URL

    static func description(_ data: Data, location: URL, gateway: String) -> Self? {
        guard let xml = UPnPXML(data) else { return nil }
        let base: URL
        if let raw = xml.fields["URLBase"] {
            guard let parsed = UPnPGatewayHTTP.url(raw, gateway: gateway) else { return nil }
            base = parsed
        } else {
            base = location
        }
        for fields in xml.services {
            guard let type = fields["serviceType"],
                  ["WANIPConnection:1", "WANIPConnection:2", "WANPPPConnection:1"].contains(where: {
                      type == "urn:schemas-upnp-org:service:" + $0
                  }), let path = fields["controlURL"],
                  let control = UPnPGatewayHTTP.url(path, relativeTo: base, gateway: gateway) else { continue }
            return Self(type: type, url: control)
        }
        return nil
    }

    func call(_ action: String, fields: [(String, String)], transport: UPnPGatewayHTTP) throws -> [String: String] {
        // Field names are fixed by the actions above. Values contain only
        // validated numeric addresses/ports, a generated marker, and UDP.
        // XG-100NE requires explicit tags for an empty NewRemoteHost.
        let arguments = fields.map { "<\($0.0)>\($0.1)</\($0.0)>" }.joined()
        let body = """
        <?xml version="1.0" encoding="utf-8"?>
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/"><s:Body><u:\(action) xmlns:u="\(type)">\(arguments)</u:\(action)></s:Body></s:Envelope>
        """
        let reply = try transport.request(url, soapAction: type + "#" + action, body: Data(body.utf8))
        guard let xml = UPnPXML(reply) else { throw UPnPError.invalid }
        if let code = xml.fields["errorCode"].flatMap(Int.init) { throw UPnPError.fault(code) }
        guard xml.elements.contains(action + "Response") else { throw UPnPError.invalid }
        return xml.fields
    }
}

/// The same small parser handles the device description, SOAP results and faults.
private final class UPnPXML: NSObject, XMLParserDelegate {
    var fields: [String: String] = [:]
    var services: [[String: String]] = []
    var elements: Set<String> = []
    private var service: [String: String]?
    private var text = ""
    private var depth = 0

    init?(_ data: Data) {
        // UPnP descriptions do not need DTDs or external entities. Require UTF-8
        // before checking the declaration so alternate encodings cannot hide it.
        guard data.count <= 128 * 1024, let source = String(data: data, encoding: .utf8),
              !source.contains("\0"), !source.contains("<!DOCTYPE") else { return nil }
        super.init()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.delegate = self
        guard parser.parse() else { return nil }
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String]) {
        depth += 1
        if depth > 48 { parser.abortParsing(); return }
        elements.insert(name)
        if name == "service" { service = [:] }
        text = ""
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !value.isEmpty {
            fields[name] = value
            if service != nil { service?[name] = value }
        }
        if name == "service", let completed = service { services.append(completed); service = nil }
        depth -= 1
        text = ""
    }
}
