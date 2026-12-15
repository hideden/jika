#if os(macOS)
import XCTest
@testable import JIKA

final class HotspotAdvertisementLogTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    func testRegistrationsThatKeepReturningOnTheSameInterfaceRecordOneLine() {
        // A Mac left running for two days: every 34 seconds, a network change makes
        // the allowed-LAN monitor withdraw the service twice, 1.3 seconds apart.
        var advertisements = HotspotSignaling.AdvertisementLog()
        let store = DebugLogStore()
        store.record("icloud.offer.received", at: start)
        func ready(_ date: Date) {
            if let event = advertisements.ready(ifindex: 12, route: .sameNetwork, at: date) {
                store.record(event, at: date)
            }
        }
        ready(start.addingTimeInterval(1))
        for cycle in 1...5_000 {
            let changed = start.addingTimeInterval(Double(cycle) * 34)
            for offset in [0, 1.3] {
                advertisements.withdrawn(ifindex: 12, at: changed.addingTimeInterval(offset))
                ready(changed.addingTimeInterval(offset + 1.1))
            }
        }
        // DNS-SD can also confirm a live registration again without a withdrawal.
        ready(start.addingTimeInterval(200_000))

        let lines = store.entries.map(\.line)
        XCTAssertEqual(lines.count, 2, lines.suffix(3).joined(separator: "\n"))
        XCTAssertTrue(lines[0].hasSuffix(" icloud.offer.received"))
        XCTAssertTrue(lines[1].hasSuffix(" direct.advertisement.ready ifindex=12 route=sameNetwork"), lines[1])
        XCTAssertEqual(advertisements.stopped(at: start.addingTimeInterval(200_001)),
                       ["direct.advertisement.stopped ifindex=12 readvertised=10001"])
    }

    func testEachNewInterfaceOrRouteIsRecorded() {
        var advertisements = HotspotSignaling.AdvertisementLog()
        XCTAssertEqual(advertisements.ready(ifindex: 12, route: .sameNetwork, at: start),
                       "direct.advertisement.ready ifindex=12 route=sameNetwork")
        XCTAssertNil(advertisements.ready(ifindex: 12, route: .sameNetwork, at: start.addingTimeInterval(1)))

        // Ethernet joins the same LAN while Wi-Fi stays advertised.
        XCTAssertEqual(advertisements.ready(ifindex: 7, route: .sameNetwork, at: start.addingTimeInterval(2)),
                       "direct.advertisement.ready ifindex=7 route=sameNetwork")
        XCTAssertNil(advertisements.ready(ifindex: 7, route: .sameNetwork, at: start.addingTimeInterval(3)))

        // The Mac joins the iPhone's Personal Hotspot on the same Wi-Fi interface.
        advertisements.withdrawn(ifindex: 12, at: start.addingTimeInterval(4))
        XCTAssertEqual(advertisements.ready(ifindex: 12, route: .hotspot, at: start.addingTimeInterval(5)),
                       "direct.advertisement.ready ifindex=12 route=hotspot readvertised=1")
        XCTAssertNil(advertisements.ready(ifindex: 12, route: .hotspot, at: start.addingTimeInterval(6)))
    }

    func testFailureLongWithdrawalAndRestartRecordTheNextRegistration() {
        var advertisements = HotspotSignaling.AdvertisementLog()
        XCTAssertNotNil(advertisements.ready(ifindex: 12, route: .sameNetwork, at: start))
        advertisements.withdrawn(ifindex: 12, at: start.addingTimeInterval(10))
        XCTAssertNil(advertisements.ready(ifindex: 12, route: .sameNetwork, at: start.addingTimeInterval(11)))

        // A failure ends the advertisement and reports the registrations it hid.
        XCTAssertEqual(advertisements.failed(ifindex: 12), " readvertised=1")
        XCTAssertEqual(advertisements.failed(ifindex: 12), "")
        XCTAssertEqual(advertisements.ready(ifindex: 12, route: .sameNetwork, at: start.addingTimeInterval(13)),
                       "direct.advertisement.ready ifindex=12 route=sameNetwork")

        // Repeated withdrawals measure the gap from the first one.
        advertisements.withdrawn(ifindex: 12, at: start.addingTimeInterval(100))
        advertisements.withdrawn(ifindex: 12, at: start.addingTimeInterval(120))
        XCTAssertEqual(advertisements.ready(ifindex: 12, route: .sameNetwork,
                                            at: start.addingTimeInterval(100 + HotspotSignaling.AdvertisementLog.continuity + 1)),
                       "direct.advertisement.ready ifindex=12 route=sameNetwork")

        // An interface that left long before the advertiser stopped is not reported as stopping.
        XCTAssertNotNil(advertisements.ready(ifindex: 7, route: .sameNetwork, at: start.addingTimeInterval(200)))
        advertisements.withdrawn(ifindex: 7, at: start.addingTimeInterval(210))
        advertisements.withdrawn(ifindex: 12, at: start.addingTimeInterval(300))
        XCTAssertEqual(advertisements.stopped(at: start.addingTimeInterval(300)), ["direct.advertisement.stopped ifindex=12"])
        XCTAssertEqual(advertisements.stopped(at: start.addingTimeInterval(301)), [])
        XCTAssertEqual(advertisements.ready(ifindex: 12, route: .sameNetwork, at: start.addingTimeInterval(302)),
                       "direct.advertisement.ready ifindex=12 route=sameNetwork")
    }
}
#endif
