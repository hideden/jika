import Foundation

/// Optional, read-only information from the directly connected gateway.
/// Discovery does not prove that the gateway can grant a usable UDP lease.
enum NATGatewayCheck {
    static func measure(route: GatewayLANRoute, external: String,
                        worker: STUNPortObservation.Worker) async -> NATDiagnosis.Gateway? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                guard !worker.stopped else { continuation.resume(returning: nil); return }
                var result = GatewayDatagramMapper.queryStatus(route, external: external) { !worker.stopped }
                if !worker.stopped,
                   let transport = UPnPGatewayHTTP(gateway: route.gateway, local: route.localAddress),
                   let location = transport.discover(), !worker.stopped,
                   let document = try? transport.request(location), !worker.stopped,
                   let service = UPnPService.description(document, location: location, gateway: route.gateway),
                   let reply = try? service.call("GetExternalIPAddress", fields: [], transport: transport),
                   let raw = reply["NewExternalIPAddress"],
                   let ip = LANInterfaceAddresses.canonicalIP(raw), !ip.contains(":") {
                    result.upnp = true
                    if ip != external { result.differentWAN = true }
                }
                continuation.resume(returning: result)
            }
        }
    }
}
