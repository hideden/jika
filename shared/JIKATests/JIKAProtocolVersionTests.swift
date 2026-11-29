import XCTest
@testable import JIKA

final class JIKAProtocolVersionTests: XCTestCase {
    func testHighestCommonVersionWinsRegardlessOfOrderOrNewerAlternatives() throws {
        XCTAssertEqual(try JIKAProtocolVersion.negotiate([5, 1, 3], local: [3, 4, 1]), 3)
        XCTAssertEqual(try JIKAProtocolVersion.negotiate([2, 1]), 1)
        XCTAssertEqual(try JIKAProtocolVersion.negotiate(nil), 1)
        XCTAssertEqual(try JIKAProtocolVersion.validateSelection(nil, offered: [1]), 1)
    }

    func testDisjointListsIdentifyWhichDeviceNeedsUpdating() {
        XCTAssertThrowsError(try JIKAProtocolVersion.negotiate([2, 3], local: [1])) {
            XCTAssertEqual($0 as? JIKAProtocolVersion.Failure, .updateLocal)
        }
        XCTAssertThrowsError(try JIKAProtocolVersion.negotiate(nil, local: [2, 3])) {
            XCTAssertEqual($0 as? JIKAProtocolVersion.Failure, .updatePeer)
        }
    }

    func testInvalidOrUnofferedValuesCannotSelectAVersion() {
        for invalid in [[], [0], [-1, 1], [1, 1]] as [[Int]] {
            XCTAssertThrowsError(try JIKAProtocolVersion.negotiate(invalid)) {
                XCTAssertEqual($0 as? JIKAProtocolVersion.Failure, .invalidNegotiation)
            }
        }
        XCTAssertThrowsError(try JIKAProtocolVersion.validateSelection(1, offered: [2])) {
            XCTAssertEqual($0 as? JIKAProtocolVersion.Failure, .invalidNegotiation)
        }
    }
}
