import Foundation
import XCTest
@testable import JIKA

final class SignalPingTests: XCTestCase {
    func testDuplicateDisconnectKeepsTheFirstError() async {
        let ping = SignalSocket.Ping()
        ping.finish(POSIXError(.ECONNABORTED))
        ping.finish(POSIXError(.ECONNABORTED))
        ping.finish(CancellationError())
        ping.finish(nil)
        do {
            try await ping.wait()
            XCTFail("A late pong must not replace the disconnect")
        } catch {
            XCTAssertEqual((error as? POSIXError)?.code, .ECONNABORTED)
        }
    }

    func testLateErrorDoesNotReachTheNextPing() async throws {
        let first = SignalSocket.Ping()
        first.finish(nil)
        try await first.wait()
        let next = SignalSocket.Ping()
        first.finish(POSIXError(.ECONNABORTED))
        next.finish(nil)
        next.finish(POSIXError(.ECONNABORTED))
        try await next.wait()
    }

    func testCancelledWaitDoesNotRequireAPong() async {
        let ping = SignalSocket.Ping()
        let waiter = Task { try await ping.wait() }
        waiter.cancel()
        do {
            try await waiter.value
            XCTFail("A cancelled wait must throw")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        ping.finish(nil)
    }

    func testConcurrentNotificationsCannotResumeTheWaitTwice() async {
        let ping = SignalSocket.Ping()
        let waiter = Task { try await ping.wait() }
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<32 {
                group.addTask { ping.finish(POSIXError(.ECONNABORTED)) }
            }
        }
        do {
            try await waiter.value
            XCTFail("A failed ping must throw")
        } catch {
            XCTAssertEqual((error as? POSIXError)?.code, .ECONNABORTED)
        }
    }
}
