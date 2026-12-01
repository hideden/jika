import ServiceManagement
import XCTest
@testable import JIKA

@MainActor
final class MacLidPowerClientTests: XCTestCase {
    private final class Channel: MacLidPowerChannel {
        let disconnected: @MainActor () -> Void
        private(set) var requests: [Bool] = []
        private(set) var replies: [@MainActor (Bool) -> Void] = []
        private(set) var invalidated = false

        init(disconnected: @escaping @MainActor () -> Void) { self.disconnected = disconnected }

        func setHeld(_ held: Bool, reply: @escaping @MainActor (Bool) -> Void) {
            requests.append(held)
            replies.append(reply)
        }

        func invalidate() { invalidated = true }
    }

    func testReachableDaemonCanPrepareWithoutPowerAndReleaseAnOutstandingRequest() throws {
        let registration = MacLidPowerRegistration(readStatus: { .notRegistered }, register: {
            XCTFail("A reachable signed daemon needs no additional registration")
        })
        var statuses = [MacLidPowerStatus]()
        var channels = [Channel]()
        let client = MacLidPowerClient(registration: registration, open: {
            let channel = Channel(disconnected: $0)
            channels.append(channel)
            return channel
        }, report: { statuses.append($0) })
        client.setHeld(false)
        let channel = try XCTUnwrap(channels.first)
        XCTAssertEqual(channel.requests, [false])
        channel.replies[0](true)
        XCTAssertEqual(statuses.last, .idle)
        client.setHeld(true)
        client.setHeld(false)
        channel.replies[1](true)
        XCTAssertEqual(statuses.last, .pending, "Ignore acknowledgment of an obsolete hold")
        channel.replies[2](true)
        XCTAssertEqual(statuses.last, .idle)
        client.setHeld(true)
        channel.replies[3](true)
        XCTAssertEqual(statuses.last, .held)
        client.stop()
        XCTAssertEqual(channel.requests, [false, true, false, true, false])
        channel.replies[4](true)
        XCTAssertTrue(channel.invalidated)
        channel.disconnected()
        client.setHeld(true)
        XCTAssertEqual(channels.count, 1)
    }

    func testApprovalDoesNotReregisterAndReconnectUsesCurrentMode() throws {
        var serviceStatus = SMAppService.Status.notRegistered
        var registrations = 0
        let registration = MacLidPowerRegistration(readStatus: { serviceStatus }, register: {
            registrations += 1
            serviceStatus = .requiresApproval
        })
        var statuses = [MacLidPowerStatus]()
        var channels = [Channel]()
        let client = MacLidPowerClient(registration: registration, open: {
            let channel = Channel(disconnected: $0)
            channels.append(channel)
            return channel
        }, report: { statuses.append($0) })
        defer { client.stop() }
        client.setHeld(true)
        channels[0].disconnected()
        XCTAssertEqual(statuses.last, .requiresApproval)
        client.refreshIfNeeded()
        channels[1].disconnected()
        XCTAssertEqual(registrations, 1)
        client.setHeld(false)
        channels[2].disconnected()
        serviceStatus = .enabled
        client.refreshIfNeeded()
        let approved = try XCTUnwrap(channels.last)
        XCTAssertEqual(approved.requests, [false])
        approved.replies[0](true)
        XCTAssertEqual(statuses.last, .idle)
        channels[0].disconnected()
        client.setHeld(true)
        approved.replies[1](false)
        XCTAssertEqual(statuses.last, .failed, "An application-level error cannot report power as held")
        client.refreshIfNeeded()
        approved.replies[2](true)
        XCTAssertEqual(statuses.last, .held)
        XCTAssertEqual(registrations, 1)
    }

    func testRegistrationFailureRequiresManualRetryBeforeTryingToRegisterAgain() {
        var count = 0
        let registration = MacLidPowerRegistration(readStatus: { .notRegistered }, register: {
            count += 1
            throw CocoaError(.fileReadNoPermission)
        })
        XCTAssertEqual(registration.registerIfNeeded(), .notRegistered)
        XCTAssertEqual(registration.registerIfNeeded(), .notRegistered)
        XCTAssertEqual(count, 1)
        registration.allowManualRetry()
        XCTAssertEqual(registration.registerIfNeeded(), .notRegistered)
        XCTAssertEqual(count, 2)
    }

    func testNotFoundRegistersPackagedDaemonOnlyOnce() {
        var packaged = false
        var attempts = 0
        var serviceStatus = SMAppService.Status.notFound
        let registration = MacLidPowerRegistration(readStatus: { serviceStatus }, hasBundledPlist: { packaged }, register: {
            attempts += 1
        })
        XCTAssertEqual(registration.registerIfNeeded(), .notFound)
        XCTAssertEqual(attempts, 0)
        packaged = true
        XCTAssertEqual(registration.registerIfNeeded(), .notFound)
        XCTAssertEqual(registration.registerIfNeeded(), .notFound)
        XCTAssertEqual(attempts, 1)
        serviceStatus = .requiresApproval
        XCTAssertEqual(registration.registerIfNeeded(), .requiresApproval)
        XCTAssertEqual(attempts, 1)
    }

    func testApprovalConnectsWithoutReturningToTheApp() async throws {
        var serviceStatus = SMAppService.Status.requiresApproval
        let registration = MacLidPowerRegistration(readStatus: { serviceStatus }, register: {
            XCTFail("The daemon is already registered")
        })
        var channels = [Channel]()
        let client = MacLidPowerClient(registration: registration, open: {
            let channel = Channel(disconnected: $0)
            channels.append(channel)
            return channel
        }, report: { _ in })
        defer { client.stop() }
        client.setHeld(false)
        channels[0].disconnected()
        serviceStatus = .enabled
        let deadline = ContinuousClock.now + .seconds(5)
        while channels.count == 1, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(channels.count, 2)
        XCTAssertEqual(channels.last?.requests, [false])
    }
}
