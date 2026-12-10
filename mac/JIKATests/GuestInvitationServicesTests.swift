import AppKit
import XCTest
@testable import JIKA

@MainActor
final class GuestInvitationServicesTests: XCTestCase {
    func testQRGuestConnectsWithEveryPermissionOff() async throws {
        let stun = try LoopbackSTUN()
        let guests = MacGuestReception()
        let entry = try guests.open(.qr) { stun.url }
        let host = entry.model
        let viewer = GuestConnectionModel()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 192, height: 80),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer {
            guests.remove(entry)
            viewer.stop()
            window.close()
            stun.stop()
        }
        let container = try XCTUnwrap(window.contentView)
        for (index, peer) in [host, viewer].enumerated() {
            peer.transport.webView.frame = NSRect(x: index * 96, y: 0, width: 96, height: 80)
            container.addSubview(peer.transport.webView)
        }

        host.startHost()
        await viewer.receive(host.outboundCode, source: .directCamera, stunURL: stun.url)
        await host.receive(viewer.outboundCode, source: .directCamera, stunURL: stun.url)
        await viewer.receive(host.outboundCode, source: .directCamera, stunURL: stun.url)
        try await waitFor("The scanned QR code connects without a comparison") {
            guests.connected.map(\.id) == [entry.id] && viewer.phase == .connected
        }
        let hostTerminal = try XCTUnwrap(host.terminalSession)
        let viewerTerminal = try XCTUnwrap(viewer.terminalSession)
        // A pre-selected terminal level used to reach the guest as soon as this channel opened.
        try await waitFor("The terminal channel opens") {
            hostTerminal.terminalChannelReady && viewerTerminal.terminalChannelReady
        }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(hostTerminal.guestTerminalAllowed)
        XCTAssertFalse(viewerTerminal.remoteTerminalAllowed)
        XCTAssertFalse(host.isSelectingScreen)
        XCTAssertFalse(host.isSharing)
        XCTAssertFalse(host.permitsRemoteControl)
        XCTAssertFalse(viewer.remoteScreenAvailable)
        XCTAssertFalse(viewer.canSendRemoteControl)

        // Access begins only when the host chooses it for the connected guest.
        hostTerminal.setGuestTerminalAllowed(true, acceptsInput: false)
        try await waitFor("The host grants the terminal after the guest has connected") {
            viewerTerminal.remoteTerminalAllowed && !viewerTerminal.remoteTerminalInputAllowed
        }
    }

    private func waitFor(_ description: String, file: StaticString = #filePath, line: UInt = #line,
                         _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(12)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail(description, file: file, line: line)
                throw CocoaError(.userCancelled)
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
