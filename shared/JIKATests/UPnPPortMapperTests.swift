import Foundation
import XCTest
@testable import JIKA

final class UPnPPortMapperTests: XCTestCase {
    // Driven synchronously by one test at a time, as on the mapper's serial queue.
    private final class Router: @unchecked Sendable {
        var entry: [String: String]?
        var actions: [String] = []
        var reportedLease = "90"
        var loseAddReply = false
        var loseReadback = false
        var rejectAdd = false

        func mapping() -> UPnPMapping {
            UPnPMapping(local: "192.168.0.2", internalPort: 50000, externalPort: 47835,
                        seconds: 90, marker: "JIKA-unique") { [self] action, fields in
                actions.append(action)
                let args = Dictionary(uniqueKeysWithValues: fields)
                XCTAssertEqual(args["NewExternalPort"], "47835")
                XCTAssertEqual(args["NewRemoteHost"], "")
                XCTAssertEqual(args["NewProtocol"], "UDP")
                switch action {
                case "GetSpecificPortMappingEntry":
                    if loseReadback && entry != nil { throw URLError(.timedOut) }
                    guard let entry else { throw UPnPError.fault(714) }
                    return entry
                case "AddPortMapping":
                    if rejectAdd { throw UPnPError.fault(718) }
                    XCTAssertEqual(args["NewLeaseDuration"], "90")
                    entry = args
                    entry?["NewLeaseDuration"] = reportedLease
                    if loseAddReply { throw URLError(.timedOut) }
                    return [:]
                case "DeletePortMapping":
                    entry = nil
                    return [:]
                default:
                    XCTFail("Unexpected action")
                    throw UPnPError.invalid
                }
            }
        }
    }

    func testOwnFiniteMappingReadBackAfterLostAddReplyAndCleanup() throws {
        let router = Router()
        let mapping = router.mapping()
        router.loseAddReply = true
        XCTAssertEqual(try mapping.open(), 90)
        XCTAssertTrue(mapping.renew(minimumSeconds: 90))
        mapping.remove()
        XCTAssertNil(router.entry)
        XCTAssertEqual(router.actions.filter { $0 == "DeletePortMapping" }.count, 1)
    }

    func testRefusesPermanentMappingAndDeletesIt() {
        let router = Router()
        router.reportedLease = "0"
        XCTAssertThrowsError(try router.mapping().open())
        XCTAssertNil(router.entry)
        XCTAssertEqual(router.actions.last, "DeletePortMapping")
    }

    func testClosedPeerDoesNotCreateMappingAfterPreflight() throws {
        let router = Router()
        XCTAssertNil(try router.mapping().open(isCancelled: { true }))
        XCTAssertEqual(router.actions, ["GetSpecificPortMappingEntry"])
        XCTAssertNil(router.entry)
    }

    func testNeverReplacesRenewsOrDeletesAnotherOwnersEntry() throws {
        let router = Router()
        let mapping = router.mapping()
        XCTAssertNotNil(try mapping.open())
        router.actions.removeAll()
        router.entry?["NewPortMappingDescription"] = "some other session"
        XCTAssertNil(try mapping.open())
        XCTAssertFalse(mapping.renew(minimumSeconds: 90))
        mapping.remove()
        XCTAssertEqual(router.actions, Array(repeating: "GetSpecificPortMappingEntry", count: 3))
        XCTAssertNotNil(router.entry)
    }

    func testEmptyPreflightAndConflictAllowRetryButUnverifiedWriteDoesNot() throws {
        let router = Router()
        router.rejectAdd = true
        XCTAssertNil(try router.mapping().open())
        XCTAssertEqual(router.actions, ["GetSpecificPortMappingEntry", "AddPortMapping"])
        router.rejectAdd = false
        router.loseAddReply = true
        router.loseReadback = true
        XCTAssertThrowsError(try router.mapping().open()) {
            XCTAssertEqual($0 as? UPnPError, .unconfirmedMapping)
        }
        XCTAssertNotNil(router.entry)
    }

    func testPPPGatewayDescriptionAndSameGatewayControlURLs() throws {
        let gateway = "192.168.0.1"
        let description = try XCTUnwrap(URL(string: "http://192.168.0.1:51000/device/root.xml"))
        func service(_ control: String, base: String = "") -> UPnPService? {
            let xml = """
            <root xmlns="urn:schemas-upnp-org:device-1-0">\(base)<device><serviceList>
            <service><serviceType>urn:schemas-upnp-org:service:WANCommonInterfaceConfig:1</serviceType><controlURL>/no</controlURL></service>
            <service><serviceType>urn:schemas-upnp-org:service:WANPPPConnection:1</serviceType><controlURL>\(control)</controlURL></service>
            </serviceList></device></root>
            """
            return UPnPService.description(Data(xml.utf8), location: description, gateway: gateway)
        }
        XCTAssertEqual(service("ctl")?.url.absoluteString, "http://192.168.0.1:51000/device/ctl")
        XCTAssertEqual(service("/ctl")?.url.absoluteString, "http://192.168.0.1:51000/ctl")
        XCTAssertNil(service("http://192.168.0.9/ctl"))
        XCTAssertNil(service("http://name:secret@192.168.0.1/ctl"))
        XCTAssertNil(service("ctl", base: "<URLBase>http://another.test/</URLBase>"))
        XCTAssertNil(service("/ctl", base: "<!DOCTYPE root>"))
    }

    func testIncompleteSOAPFaultAndChunkedResponses() throws {
        let header = "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 6\r\n\r\n"
        XCTAssertNil(try UPnPGatewayHTTP.responseBody(Data((header + "fa").utf8), finished: false))
        XCTAssertThrowsError(try UPnPGatewayHTTP.responseBody(Data((header + "fa").utf8), finished: true))
        XCTAssertEqual(try UPnPGatewayHTTP.responseBody(Data((header + "fault!").utf8), finished: false), Data("fault!".utf8))
        let chunked = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n2\r\nde\r\n0\r\n\r\n"
        XCTAssertEqual(try UPnPGatewayHTTP.responseBody(Data(chunked.utf8), finished: false), Data("abcde".utf8))
        XCTAssertThrowsError(try UPnPGatewayHTTP.responseBody(Data("HTTP/1.1 302 Found\r\nLocation: http://other/\r\n\r\n".utf8), finished: true))
    }
}
