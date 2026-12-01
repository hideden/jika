#if os(macOS)
import XCTest
import CryptoKit
import AppKit
import SwiftUI
@testable import JIKA

@MainActor
final class ShellHostTests: XCTestCase {
    func testLocalShellInputResizeAndFinalOutputBeforeExit() async throws {
        let host = ShellHost()
        defer { host.stop() }
        let context = try shellContext()
        var bytes = Data()
        var outputAtExit: [String] = []
        host.onOutput = { bytes.append($0) }
        host.onExit = { _, _ in outputAtExit.append(String(decoding: bytes, as: UTF8.self)) }

        XCTAssertThrowsError(try host.write(Data([1])))
        try host.launch(in: context.directory, environment: context.environment)
        XCTAssertTrue(host.isReady)
        XCTAssertThrowsError(try host.open(columns: 0, rows: 24))
        try host.open(columns: 80, rows: 24)
        XCTAssertThrowsError(try host.open(columns: 80, rows: 24))
        XCTAssertThrowsError(try host.resize(columns: 80, rows: 301))
        XCTAssertThrowsError(try host.write(Data(repeating: 0, count: 16_385)))
        try host.write(Data("stty -echo; printf '\\n%s%s\\n' FIRST MARK\n".utf8))
        try await waitFor { String(decoding: bytes, as: UTF8.self).contains("FIRSTMARK") }

        // A resize and two writes travel through the same pipe in order.
        try host.resize(columns: 112, rows: 33)
        try host.write(Data("value=café\n".utf8))
        try host.write(Data("stty size; pwd -P; printf 'FINAL=%s\\n' \"$value\"; exit\n".utf8))
        try await waitFor { !outputAtExit.isEmpty }
        XCTAssertFalse(host.isReady)
        XCTAssertEqual(outputAtExit.count, 1)
        let transcript = try XCTUnwrap(outputAtExit.first)
        XCTAssertTrue(transcript.contains("33 112\r\n"), transcript)
        XCTAssertTrue(transcript.contains(context.directory.resolvingSymlinksInPath().path), transcript)
        XCTAssertTrue(transcript.contains("FINAL=café\r\n"), transcript)
        XCTAssertThrowsError(try host.write(Data([1])))
    }

    func testShellOutputPausesAndResumesWithoutLosingFinalBytes() async throws {
        let host = ShellHost()
        defer { host.stop() }
        let context = try shellContext()
        var output = Data()
        var pauseAt: Int?
        var pauseOnNextFrame = false
        var exit: ShellHost.ExitCause?
        host.onOutput = { [weak host] bytes in
            output.append(bytes)
            if pauseOnNextFrame, pauseAt == nil {
                pauseAt = output.count
                host?.setOutputPaused(true)
            }
        }
        host.onExit = { _, cause in exit = cause }
        try host.launch(in: context.directory, environment: context.environment)
        try host.open(columns: 80, rows: 24)
        try host.write(Data("stty -echo; printf '%s%s\\n' FLOW READY\n".utf8))
        try await waitFor { String(decoding: output, as: UTF8.self).contains("FLOWREADY") }

        pauseOnNextFrame = true
        try host.write(Data("/usr/bin/yes FLOWROW | /usr/bin/head -n 24000; printf '%s%s\\n' FLOW DONE; exit\n".utf8))
        try await waitFor { pauseAt != nil }
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(output.count, try XCTUnwrap(pauseAt))
        XCTAssertNil(exit)
        XCTAssertTrue(host.isReady)

        host.setOutputPaused(false)
        try await waitFor(timeout: 15) { exit != nil }
        guard case .shellExit? = exit else { return XCTFail("Expected an ordinary shell exit") }
        let transcript = String(decoding: output, as: UTF8.self)
        XCTAssertEqual(transcript.components(separatedBy: "FLOWROW\r\n").count - 1, 24_000)
        XCTAssertTrue(transcript.contains("FLOWDONE"))
    }

    func testStoppingAndRelaunchingWhileOldCallbacksArePending() async throws {
        let context = try shellContext()
        let host = ShellHost()
        defer { host.stop() }
        var output = Data()
        var naturalExits = 0
        host.onOutput = { output.append($0) }
        host.onExit = { _, _ in naturalExits += 1 }

        let missing = context.directory.appendingPathComponent("missing", isDirectory: true)
        XCTAssertThrowsError(try host.launch(in: missing, environment: context.environment))
        XCTAssertFalse(host.isReady)
        try host.launch(in: context.directory, environment: context.environment)
        try host.open(columns: 80, rows: 24)
        try host.write(Data("sleep 30\n".utf8))
        host.stop()
        host.stop()
        XCTAssertFalse(host.isReady)

        try host.launch(in: context.directory, environment: context.environment)
        try host.open(columns: 80, rows: 24)
        try host.write(Data("printf '\\n%s%s\\n' RE START; exit\n".utf8))
        try await waitFor { naturalExits == 1 }
        XCTAssertFalse(host.isReady)
        XCTAssertTrue(String(decoding: output, as: UTF8.self).contains("RESTART"), String(decoding: output, as: UTF8.self))
    }

    func testPhoneJoinsAnExistingLocalTerminalAndDetaches() async throws {
        try await checkRemoteTerminal(initiatorRole: .phone)
    }

    func testRemoteTerminalWaitsForRenderingDuringLargeOutputAndStaysOpen() async throws {
        try await checkRemoteTerminal(initiatorRole: .phone, exerciseOutputBurst: true)
    }

    func testReceiverServicesPersistAndAreScopedToOneDeviceInTheSamePerson() throws {
        let load = try reloadableMac()
        let mac = try load()
        let phone = try isolatedIdentity(), laptop = try isolatedIdentity()
        for device in [phone, laptop] {
            try mac.savePairingCode(device.pairingCode)
            mac.markTerminalDeviceAsSameAccount(device.fingerprint)
        }
        XCTAssertEqual(try personID(for: phone.fingerprint, in: mac), try personID(for: laptop.fingerprint, in: mac))
        XCTAssertTrue(mac.receiverServices(for: phone.fingerprint).terminalInputAllowed)
        let display = CGMainDisplayID()
        mac.setReceiverTerminalEnabled(true, for: phone.fingerprint)
        mac.setReceiverTerminalInputAllowed(false, for: phone.fingerprint)
        mac.setReceiverScreenDisplay(display, for: phone.fingerprint)
        // The configured screen can disappear between selecting it and allowing input.
        mac.resolveReceiverScreenDisplay = { _ in nil }
        mac.setReceiverScreenControlAllowed(true, for: phone.fingerprint)
        XCTAssertNil(mac.receiverServices(for: phone.fingerprint).screenDisplayID)
        XCTAssertTrue(mac.receiverServices(for: phone.fingerprint).screenControlAllowed)
        mac.setReceiverTerminalEnabled(false, for: laptop.fingerprint)
        let restarted = try load()
        XCTAssertEqual(restarted.receiverServices(for: phone.fingerprint),
                       ReceiverServices(terminalEnabled: true, terminalInputAllowed: false, screenEnabled: true,
                                        screenDisplayID: display, screenControlAllowed: true))
        XCTAssertFalse(restarted.receiverServices(for: laptop.fingerprint).terminalEnabled)
        XCTAssertNil(restarted.receiverServices(for: laptop.fingerprint).screenDisplayID)
        restarted.setReceiverScreenDisplay(nil, for: phone.fingerprint)
        restarted.setReceiverScreenControlAllowed(true, for: phone.fingerprint)
        XCTAssertFalse(restarted.receiverServices(for: phone.fingerprint).screenControlAllowed)
        XCTAssertNil(try load().receiverServices(for: phone.fingerprint).screenDisplayID)
    }

    func testTerminalPermissionGroupsRegisteredDevicesAndPersistsAcrossReloads() throws {
        let loadMac = try reloadableMac()
        let phone = try isolatedIdentity(), mac = try isolatedIdentity(), otherPhone = try isolatedIdentity()

        let fresh = try loadMac()
        XCTAssertTrue(fresh.terminalPeople.isEmpty)
        XCTAssertNil(fresh.peerFingerprint)
        XCTAssertFalse(fresh.canShareLocalTerminal)
        XCTAssertFalse(fresh.allowRemoteTerminal)

        try fresh.savePairingCode(phone.pairingCode)
        let firstPerson = try personID(for: phone.fingerprint, in: fresh)
        fresh.renameTerminalPerson(firstPerson, to: "A")
        XCTAssertFalse(fresh.remoteTerminalPreference)
        try fresh.savePairingCode(mac.pairingCode)
        fresh.moveTerminalDevice(mac.fingerprint, to: firstPerson)
        fresh.selectRegisteredPeer(phone.fingerprint)
        fresh.markTerminalDeviceAsSameAccount(phone.fingerprint)
        XCTAssertTrue(fresh.remoteTerminalPreference)
        try fresh.savePairingCode(otherPhone.pairingCode)
        let secondPerson = try personID(for: otherPhone.fingerprint, in: fresh)
        XCTAssertNotEqual(firstPerson, secondPerson)
        XCTAssertFalse(fresh.remoteTerminalPreference)

        let cold = try loadMac()
        XCTAssertEqual(try personID(for: phone.fingerprint, in: cold), firstPerson)
        XCTAssertEqual(try personID(for: mac.fingerprint, in: cold), firstPerson)
        cold.selectRegisteredPeer(phone.fingerprint)
        XCTAssertFalse(cold.remoteTerminalPreference)
        cold.markTerminalDeviceAsSameAccount(phone.fingerprint)
        XCTAssertEqual(try personID(for: phone.fingerprint, in: cold), firstPerson)
        XCTAssertTrue(cold.remoteTerminalPreference)
        cold.setTerminalAllowed(true, for: secondPerson)
        cold.setTerminalAllowed(false, for: firstPerson)
        cold.selectRegisteredPeer(otherPhone.fingerprint)
        XCTAssertTrue(cold.remoteTerminalPreference)

        let reloaded = try loadMac()
        let person = try XCTUnwrap(reloaded.terminalPeople.first { $0.id == firstPerson })
        XCTAssertEqual(person.name, "A")
        XCTAssertFalse(person.terminalAllowed)
        XCTAssertEqual(Set(person.devices.map(\.id)), Set([phone.fingerprint, mac.fingerprint]))
        for device in [phone, mac] {
            reloaded.selectRegisteredPeer(device.fingerprint)
            XCTAssertEqual(reloaded.peerFingerprint, device.fingerprint)
            XCTAssertFalse(reloaded.remoteTerminalPreference)
            XCTAssertFalse(reloaded.allowRemoteTerminal)
        }
        reloaded.selectRegisteredPeer(otherPhone.fingerprint)
        XCTAssertEqual(reloaded.peerFingerprint, otherPhone.fingerprint)
        XCTAssertTrue(reloaded.remoteTerminalPreference)

        reloaded.selectRegisteredPeer(phone.fingerprint)
        reloaded.forgetPeer()
        reloaded.selectRegisteredPeer(phone.fingerprint)
        XCTAssertNotEqual(reloaded.peerFingerprint, phone.fingerprint)
        XCTAssertFalse(reloaded.terminalPeople.flatMap(\.devices).contains { $0.id == phone.fingerprint })
        XCTAssertEqual(try personID(for: mac.fingerprint, in: reloaded), firstPerson)
        XCTAssertEqual(try personID(for: otherPhone.fingerprint, in: reloaded), secondPerson)
        try reloaded.savePairingCode(phone.pairingCode)
        let renewedPerson = try personID(for: phone.fingerprint, in: reloaded)
        XCTAssertNotEqual(renewedPerson, firstPerson)
        reloaded.markTerminalDeviceAsSameAccount(mac.fingerprint)
        XCTAssertFalse(reloaded.remoteTerminalPreference)
        reloaded.setTerminalAllowed(true, for: firstPerson)

        let enabled = try loadMac()
        for device in [mac, otherPhone] {
            enabled.selectRegisteredPeer(device.fingerprint)
            XCTAssertEqual(enabled.peerFingerprint, device.fingerprint)
            XCTAssertTrue(enabled.remoteTerminalPreference)
        }
        enabled.selectRegisteredPeer(phone.fingerprint)
        XCTAssertFalse(enabled.remoteTerminalPreference)
    }

    func testAutomaticallyGroupedDevicesRequireTheirOwnFreshProofAfterReload() async throws {
        let loadMac = try reloadableMac()
        let phone = try isolatedIdentity(), mac = try isolatedIdentity()
        let verified = try loadMac()
        try verified.savePairingCode(phone.pairingCode)
        verified.markTerminalDeviceAsSameAccount(phone.fingerprint)
        let person = try personID(for: phone.fingerprint, in: verified)
        try verified.savePairingCode(mac.pairingCode)
        verified.markTerminalDeviceAsSameAccount(mac.fingerprint)
        XCTAssertEqual(try personID(for: mac.fingerprint, in: verified), person)
        XCTAssertTrue(verified.remoteTerminalPreference)

        let cold = try loadMac()
        for device in [phone, mac] {
            XCTAssertEqual(try personID(for: device.fingerprint, in: cold), person)
            XCTAssertTrue(cold.selectRegisteredPeer(device.fingerprint))
            XCTAssertFalse(cold.remoteTerminalPreference)
        }
        XCTAssertTrue(cold.selectRegisteredPeer(phone.fingerprint))
        cold.markTerminalDeviceAsSameAccount(phone.fingerprint)
        XCTAssertTrue(cold.remoteTerminalPreference)
        XCTAssertTrue(cold.selectRegisteredPeer(mac.fingerprint))

        try mac.pair(with: cold.ownCode)
        let remote = SessionModel(role: .mac, identityProvider: { mac }, cloudPreferences: try isolatedPreferences())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 120, height: 80),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        remote.transport.webView.frame = NSRect(x: 0, y: 0, width: 120, height: 80)
        window.contentView?.addSubview(remote.transport.webView)
        window.orderBack(nil)
        defer { window.close() }
        let stun = try LoopbackSTUN()
        defer { stun.stop() }
        cold.stunAddress = stun.url
        remote.stunAddress = stun.url
        await remote.createOffer()
        XCTAssertNil(remote.error)
        cold.inbound = remote.outbound
        await cold.createAnswer()
        XCTAssertNil(cold.error)
        remote.inbound = cold.outbound
        await remote.acceptAnswer()
        try await waitFor(timeout: 20) { cold.terminalChannelReady && remote.terminalChannelReady }

        XCTAssertEqual(cold.peerFingerprint, mac.fingerprint)
        XCTAssertFalse(cold.allowRemoteTerminal)
        remote.openTerminal(columns: 80, rows: 24)
        try await waitFor { remote.remoteTerminalTabsAvailable }
        XCTAssertFalse(remote.canCreateRemoteTerminalTab)
        cold.setTerminalAllowed(true, for: person)
        XCTAssertTrue(cold.allowRemoteTerminal)
        try await waitFor { remote.canCreateRemoteTerminalTab }
        await remote.reset()
        await cold.reset()
    }

    func testPhoneStartsAndReusesAnAuthorizedHeadlessLocalShell() async throws {
        let macIdentity = try isolatedIdentity(), phoneIdentity = try isolatedIdentity()
        try macIdentity.pair(with: phoneIdentity.pairingCode)
        try phoneIdentity.pair(with: macIdentity.pairingCode)
        let mac = SessionModel(role: .mac, identityProvider: { macIdentity }, cloudPreferences: try isolatedPreferences())
        let phone = SessionModel(role: .phone, identityProvider: { phoneIdentity }, cloudPreferences: try isolatedPreferences())
        let person = try personID(for: phoneIdentity.fingerprint, in: mac)
        XCTAssertFalse(mac.remoteTerminalPreference)
        mac.markTerminalDeviceAsSameAccount(phoneIdentity.fingerprint)
        XCTAssertTrue(mac.remoteTerminalPreference)
        mac.setTerminalAllowed(false, for: person)
        let workspace = TerminalWorkspace(model: mac)
        let context = try shellContext()
        var preparations = 0
        var creationAttempts = 0
        var rejectCreation = false
        var closedTabs: [UUID] = []
        var creationReplies: [(requestID: UUID, tabID: UUID?)] = []
        mac.onPrepareLocalTerminal = {
            preparations += 1
            workspace.ensureLocalTerminalForPeer(in: context.directory, environment: context.environment)
        }
        mac.onCreateLocalTerminal = {
            creationAttempts += 1
            guard !rejectCreation else { return nil }
            return workspace.createLocalTerminalForPeer(in: context.directory, environment: context.environment)
        }
        mac.onCloseLocalTerminal = { id in
            closedTabs.append(id)
            workspace.closeTab(id)
        }
        let handlePhoneEvent = phone.transport.onEvent
        phone.transport.onEvent = { event in
            handlePhoneEvent?(event)
            if case let .terminal(.tabCreated(requestID, tabID)) = event {
                creationReplies.append((requestID, tabID))
            }
        }

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 390),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let phonePane = NSHostingView(rootView: RemoteTerminalPane(model: phone, isSelected: true))
        phonePane.frame = NSRect(x: 0, y: 0, width: 600, height: 340)
        window.contentView?.addSubview(phonePane)
        phone.transport.webView.frame = NSRect(x: 0, y: 345, width: 100, height: 40)
        window.contentView?.addSubview(phone.transport.webView)
        window.orderBack(nil)
        XCTAssertNil(mac.transport.webView.window)
        defer {
            mac.onPrepareLocalTerminal = nil
            mac.onCreateLocalTerminal = nil
            mac.onCloseLocalTerminal = nil
            phone.transport.onEvent = handlePhoneEvent
            workspace.closeAll()
            window.close()
        }

        let stun = try LoopbackSTUN()
        defer { stun.stop() }
        for model in [phone, mac] { model.stunAddress = stun.url }
        await phone.createOffer()
        XCTAssertNil(phone.error)
        mac.inbound = phone.outbound
        await mac.createAnswer()
        XCTAssertNil(mac.error)
        phone.inbound = mac.outbound
        await phone.acceptAnswer()
        try await waitFor(timeout: 20) { phone.terminalChannelReady && mac.terminalChannelReady }
        XCTAssertFalse(mac.allowRemoteTerminal)
        XCTAssertFalse(workspace.hasTabs)
        XCTAssertFalse(phone.canCreateRemoteTerminalTab)

        phone.openTerminal(columns: 80, rows: 24)
        try await waitFor {
            if case .closed = phone.terminalState { return true }
            return false
        }
        XCTAssertEqual(preparations, 0)
        XCTAssertFalse(workspace.hasTabs)
        XCTAssertTrue(phone.remoteTerminalTabsAvailable)
        XCTAssertTrue(phone.remoteTerminalTabs.isEmpty)
        XCTAssertFalse(phone.canCreateRemoteTerminalTab)
        let deniedRequest = UUID()
        try await phone.transport.sendTerminal(.createTab(requestID: deniedRequest))
        try await waitFor { creationReplies.contains { $0.requestID == deniedRequest && $0.tabID == nil } }
        XCTAssertEqual(creationAttempts, 0)
        XCTAssertFalse(workspace.hasTabs)
        phone.closeTerminal()

        mac.setTerminalAllowed(true, for: person)
        XCTAssertTrue(mac.allowRemoteTerminal)
        mac.draft = "Ready for the test request"
        await mac.send()
        try await waitFor { phone.messages.last?.text == "Ready for the test request" }
        XCTAssertEqual(preparations, 0)
        XCTAssertFalse(workspace.hasTabs)

        phone.openTerminal(columns: 80, rows: 24)
        try await waitFor(timeout: 12) { phone.terminalState == .active && mac.remoteTerminalAttached }
        XCTAssertEqual(preparations, 1)
        XCTAssertEqual(workspace.localTerminals.count, 1)
        let terminal = try XCTUnwrap(workspace.localTerminals.first)
        XCTAssertEqual(terminal.state, .active)
        XCTAssertEqual(phone.remoteTerminalTabs.map(\.number), [terminal.number])
        XCTAssertEqual(phone.selectedRemoteTerminalTabID, terminal.id)
        phone.sendTerminalInput(Data("stty -echo; saved=retained; printf '\\n%s%s\\n' HEADLESS -OK\n".utf8))
        try await waitForScreen(phone.terminalDisplay, "HEADLESS-OK")
        let queryStatus = "stty -icanon min 0 time 20; printf '\\033[5n'; " +
            "dsr=$(dd bs=1 count=4 2>/dev/null); stty icanon; " +
            "if [ \"$dsr\" = \"$(printf '\\033[0n')\" ]; then printf '\\nDSR=reply\\n'; " +
            "else printf '\\nDSR=missing\\n'; fi\n"
        phone.sendTerminalInput(Data(queryStatus.utf8))
        try await waitForScreen(phone.terminalDisplay, "DSR=reply")

        phone.closeTerminal()
        try await waitFor { !mac.remoteTerminalAttached }
        XCTAssertEqual(terminal.state, .active)
        phone.openTerminal(columns: 90, rows: 26)
        try await waitFor(timeout: 12) { phone.terminalState == .active && mac.remoteTerminalAttached }
        XCTAssertEqual(workspace.localTerminals.map(\.id), [terminal.id])
        XCTAssertEqual(phone.selectedRemoteTerminalTabID, terminal.id)
        XCTAssertNil(mac.transport.webView.window)
        phone.sendTerminalInput(Data("printf '\\nCONTINUED=%s\\n' \"$saved\"\n".utf8))
        try await waitForScreen(phone.terminalDisplay, "CONTINUED=retained")

        XCTAssertTrue(phone.canCreateRemoteTerminalTab)
        rejectCreation = true
        phone.createRemoteTerminalTab()
        try await waitFor { creationReplies.count == 2 && phone.canCreateRemoteTerminalTab }
        XCTAssertNil(creationReplies.last?.tabID)
        XCTAssertNotNil(phone.remoteTabCreationError)
        XCTAssertEqual(creationAttempts, 1)
        XCTAssertEqual(workspace.localTerminals.map(\.id), [terminal.id])
        XCTAssertEqual(phone.selectedRemoteTerminalTabID, terminal.id)
        XCTAssertEqual(phone.terminalState, .active)

        rejectCreation = false
        phone.createRemoteTerminalTab()
        phone.createRemoteTerminalTab()
        try await waitFor(timeout: 12) {
            workspace.localTerminals.count == 2 && phone.terminalState == .active &&
                phone.selectedRemoteTerminalTabID == workspace.localTerminals.last?.id
        }
        XCTAssertEqual(creationAttempts, 2)
        XCTAssertNil(phone.remoteTabCreationError)
        let newTerminal = try XCTUnwrap(workspace.localTerminals.last)
        XCTAssertNotEqual(newTerminal.id, terminal.id)
        XCTAssertEqual(newTerminal.number, terminal.number + 1)
        XCTAssertEqual(phone.remoteTerminalTabs.map(\.number), [terminal.number, newTerminal.number])
        XCTAssertEqual(terminal.state, .active)
        XCTAssertEqual(phone.remoteTerminalTabs.map(\.id), [terminal.id, newTerminal.id])
        phone.sendTerminalInput(Data("stty -echo; printf '\\nNEW=%s\\n' \"${saved:-empty}\"\n".utf8))
        try await waitForScreen(phone.terminalDisplay, "NEW=empty")
        phone.selectAdjacentRemoteTerminalTab(forward: true)
        XCTAssertEqual(phone.selectedRemoteTerminalTabID, newTerminal.id)
        XCTAssertEqual(phone.terminalState, .active)
        phone.selectAdjacentRemoteTerminalTab(forward: false)
        try await waitFor(timeout: 12) { phone.terminalState == .active && phone.selectedRemoteTerminalTabID == terminal.id }
        try await waitForScreen(phone.terminalDisplay, "CONTINUED=retained")
        phone.selectAdjacentRemoteTerminalTab(forward: false)
        XCTAssertEqual(phone.selectedRemoteTerminalTabID, terminal.id)
        XCTAssertEqual(phone.terminalState, .active)
        phone.selectAdjacentRemoteTerminalTab(forward: true)
        try await waitFor(timeout: 12) { phone.terminalState == .active && phone.selectedRemoteTerminalTabID == newTerminal.id }
        try await waitForScreen(phone.terminalDisplay, "NEW=empty")
        phone.selectAdjacentRemoteTerminalTab(forward: false)
        try await waitFor(timeout: 12) { phone.terminalState == .active && phone.selectedRemoteTerminalTabID == terminal.id }
        phone.sendTerminalInput(Data("printf '\\nORIGINAL=%s\\n' \"$saved\"\n".utf8))
        try await waitForScreen(phone.terminalDisplay, "ORIGINAL=retained")

        let completedRequest = try XCTUnwrap(creationReplies.last)
        XCTAssertEqual(completedRequest.tabID, newTerminal.id)
        // Remote and local tabs share the Mac window. It can be full even when the phone sees only two shells.
        mac.setLocalTerminals(workspace.localTerminals, workspaceHasCapacity: false)
        try await waitFor { !phone.canCreateRemoteTerminalTab }
        XCTAssertTrue(phone.canCloseRemoteTerminalTab(newTerminal.id))
        XCTAssertEqual(phone.remoteTerminalTabs.map(\.id), [terminal.id, newTerminal.id])
        let requestAtCapacity = UUID()
        try await phone.transport.sendTerminal(.createTab(requestID: requestAtCapacity))
        try await waitFor { creationReplies.contains { $0.requestID == requestAtCapacity && $0.tabID == nil } }
        XCTAssertEqual(creationAttempts, 2)
        try await phone.transport.sendTerminal(.createTab(requestID: completedRequest.requestID))
        try await waitFor { creationReplies.filter { $0.requestID == completedRequest.requestID }.count == 2 }
        XCTAssertEqual(creationReplies.last?.tabID, newTerminal.id)
        XCTAssertEqual(workspace.localTerminals.map(\.id), [terminal.id, newTerminal.id])
        XCTAssertEqual(phone.selectedRemoteTerminalTabID, terminal.id)
        mac.setLocalTerminals(workspace.localTerminals, workspaceHasCapacity: true)
        try await waitFor { phone.canCreateRemoteTerminalTab }

        let closeLocal = mac.onCloseLocalTerminal
        mac.onCloseLocalTerminal = nil
        phone.closeRemoteTerminalTab(newTerminal.id)
        try await waitFor { phone.remoteTabClosureError != nil && phone.canCloseRemoteTerminalTab(newTerminal.id) }
        XCTAssertEqual(workspace.localTerminals.map(\.id), [terminal.id, newTerminal.id])
        mac.onCloseLocalTerminal = closeLocal
        let third = try XCTUnwrap(workspace.createLocalTerminalForPeer(in: context.directory, environment: context.environment))
        try await waitFor { phone.remoteTerminalTabs.count == 3 }
        let thirdNumber = try XCTUnwrap(workspace.localTerminals.last?.number)
        XCTAssertEqual(thirdNumber, newTerminal.number + 1)
        phone.selectRemoteTerminalTab(newTerminal.id)
        try await waitFor { phone.terminalState == .active && phone.selectedRemoteTerminalTabID == newTerminal.id }
        phone.closeRemoteTerminalTab(newTerminal.id)
        XCTAssertNil(phone.remoteTabClosureError)
        XCTAssertFalse(phone.canCloseRemoteTerminalTab(newTerminal.id))
        phone.closeRemoteTerminalTab(newTerminal.id)
        try await waitFor { phone.terminalState == .active && phone.selectedRemoteTerminalTabID == third }
        XCTAssertEqual(phone.remoteTerminalTabs.map(\.number), [terminal.number, thirdNumber])
        XCTAssertEqual(workspace.selectedTabID, terminal.id)
        try await phone.transport.sendTerminal(.closeTab(tabID: newTerminal.id))
        phone.selectRemoteTerminalTab(terminal.id)
        phone.closeRemoteTerminalTab(third)
        try await waitFor { phone.remoteTerminalTabs.map(\.id) == [terminal.id] }
        XCTAssertEqual(phone.selectedRemoteTerminalTabID, terminal.id)
        XCTAssertEqual(closedTabs, [newTerminal.id, third])
        try await phone.transport.sendTerminal(.createTab(requestID: completedRequest.requestID))
        try await waitFor { creationReplies.filter { $0.requestID == completedRequest.requestID }.count == 3 }
        XCTAssertNil(creationReplies.last?.tabID)
        XCTAssertEqual(creationAttempts, 2)
        XCTAssertEqual(workspace.localTerminals.map(\.id), [terminal.id])

        mac.setReceiverTerminalInputAllowed(false, for: phoneIdentity.fingerprint)
        try await waitFor { !phone.remoteTerminalInputAllowed }
        XCTAssertFalse(phone.canCreateRemoteTerminalTab)
        XCTAssertFalse(phone.canCloseRemoteTerminalTab(terminal.id))
        try await phone.transport.sendTerminal(.closeTab(tabID: terminal.id))
        let readOnlyRequest = UUID()
        try await phone.transport.sendTerminal(.createTab(requestID: readOnlyRequest))
        try await waitFor { creationReplies.contains { $0.requestID == readOnlyRequest && $0.tabID == nil } }
        XCTAssertEqual(creationAttempts, 2)
        XCTAssertEqual(closedTabs, [newTerminal.id, third])
        XCTAssertEqual(terminal.state, .active)
        mac.setReceiverTerminalInputAllowed(true, for: phoneIdentity.fingerprint)
        try await waitFor { phone.canCreateRemoteTerminalTab && phone.canCloseRemoteTerminalTab(terminal.id) }
        phone.closeRemoteTerminalTab(terminal.id)
        try await waitFor { phone.remoteTerminalTabs.isEmpty && phone.canCreateRemoteTerminalTab }
        XCTAssertNil(phone.selectedRemoteTerminalTabID)
        XCTAssertEqual(phone.phase, .connected)
        XCTAssertEqual(creationAttempts, 2)
        XCTAssertFalse(workspace.hasTabs)
        mac.setTerminalAllowed(false, for: person)
        try await waitFor { !phone.canCreateRemoteTerminalTab }
        mac.setTerminalAllowed(true, for: person)
        try await waitFor { phone.canCreateRemoteTerminalTab }
        XCTAssertEqual(creationAttempts, 2)
        phone.createRemoteTerminalTab()
        try await waitFor(timeout: 12) {
            workspace.localTerminals.count == 1 && phone.terminalState == .active &&
                phone.selectedRemoteTerminalTabID == workspace.localTerminals.first?.id
        }
        XCTAssertEqual(creationAttempts, 3)
        XCTAssertNotEqual(workspace.localTerminals.first?.id, terminal.id)
        XCTAssertEqual(workspace.localTerminals.first?.number, thirdNumber + 1)
        XCTAssertEqual(phone.remoteTerminalTabs.map(\.number), [thirdNumber + 1])

        await phone.reset()
        await mac.reset()
    }

    func testMacJoinsAnExistingLocalTerminalAndDetaches() async throws {
        try await checkRemoteTerminal(initiatorRole: .mac)
    }

    func testLocalTerminalSharedGridHasOneOwnerAndKeepsOtherViewersLive() async throws {
        let context = try shellContext()
        let terminal = LocalTerminalSession(directory: context.directory)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let content = try XCTUnwrap(window.contentView)
        let pane = NSHostingView(rootView: ShellTerminalPane(terminal: terminal, isSelected: true))
        pane.frame = content.bounds
        pane.autoresizingMask = [.width, .height]
        content.addSubview(pane)
        window.orderFront(nil)
        defer { terminal.close(); window.close() }

        struct Viewer {
            var ownsGrid = false
            var shared = false
            var columns = 0
            var rows = 0
            var snapshot: String?
            var output = Data()

            var text: String { String(decoding: output, as: UTF8.self) }

            mutating func receive(_ update: LocalTerminalSession.RemoteUpdate) {
                switch update {
                case let .ownership(canResize, shared):
                    ownsGrid = canResize
                    self.shared = shared
                case let .grid(columns, rows):
                    self.columns = columns
                    self.rows = rows
                case .opened(let snapshot):
                    self.snapshot = String(decoding: snapshot, as: UTF8.self)
                case .output(let bytes):
                    output.append(bytes)
                case .failed(let reason):
                    XCTFail(reason)
                }
            }
        }

        terminal.start(environment: context.environment)
        terminal.sendInput(Data("stty -echo; printf '%s%s\\n' BOOT SNAPSHOT\n".utf8))
        try await waitForScreen(terminal.display, "BOOTSNAPSHOT")

        let firstID = UUID(), secondID = UUID()
        var first = Viewer(), second = Viewer()
        XCTAssertTrue(terminal.attachRemote(id: firstID, writable: true, columns: 96, rows: 31, supportsSharedSize: true) {
            first.receive($0)
        })
        try await waitFor { first.snapshot != nil }
        XCTAssertFalse(terminal.canAttachRemote(supportsSharedSize: false))
        XCTAssertTrue(terminal.attachRemote(id: secondID, writable: true, columns: 107, rows: 36, supportsSharedSize: true) {
            second.receive($0)
        })
        try await waitFor { second.snapshot != nil }
        XCTAssertTrue(first.ownsGrid && first.shared)
        XCTAssertTrue(!second.ownsGrid && second.shared)
        XCTAssertTrue(second.snapshot?.contains("BOOTSNAPSHOT") == true)
        XCTAssertEqual(second.columns, 96)
        XCTAssertEqual(second.rows, 31)

        terminal.resizeForPeer(id: secondID, columns: 109, rows: 38)
        terminal.sendInput(Data("printf 'FOLLOWER='; stty size\n".utf8), from: secondID)
        try await waitFor { first.text.contains("FOLLOWER=31 96") && second.text.contains("FOLLOWER=31 96") }

        terminal.claimResize(id: firstID, columns: 101, rows: 33)
        XCTAssertTrue(first.ownsGrid)
        XCTAssertEqual(second.columns, 101)
        XCTAssertEqual(second.rows, 33)

        terminal.claimResize(id: secondID, columns: 107, rows: 36)
        XCTAssertTrue(!first.ownsGrid && second.ownsGrid)
        terminal.sendInput(Data("printf 'TAKEOVER='; stty size\n".utf8), from: secondID)
        try await waitFor { first.text.contains("TAKEOVER=36 107") && second.text.contains("TAKEOVER=36 107") }

        terminal.setRemoteWritable(false, for: secondID)
        terminal.claimResize(id: secondID, columns: 110, rows: 39)
        terminal.sendInput(Data("printf '%s%s\\n' BLOCKED INPUT\n".utf8), from: secondID)
        terminal.sendInput(Data("printf 'READONLY='; stty size\n".utf8), from: firstID)
        try await waitFor { second.text.contains("READONLY=36 107") }
        XCTAssertFalse(second.text.contains("BLOCKEDINPUT"))
        XCTAssertFalse(second.ownsGrid)

        terminal.claimResize(id: firstID, columns: 104, rows: 35)
        terminal.detachRemote(id: firstID)
        terminal.sendInput(Data("printf 'AFTERDETACH='; stty size\n".utf8))
        try await waitFor { second.text.contains("AFTERDETACH=35 104") }
        XCTAssertTrue(second.shared)
        XCTAssertEqual(second.columns, 104)
        XCTAssertEqual(second.rows, 35)

        let oldNaturalGrid = terminal.localGrid
        window.setContentSize(NSSize(width: 620, height: 340))
        try await waitFor { terminal.localGrid != oldNaturalGrid }
        terminal.detachRemote(id: secondID)
        _ = try await terminal.display.snapshot()
        let naturalGrid = terminal.localGrid
        terminal.sendInput(Data("printf 'NATURAL='; stty size\n".utf8))
        try await waitForScreen(terminal.display, "NATURAL=\(naturalGrid.rows) \(naturalGrid.columns)")
    }

    func testLocalTerminalsKeepIndependentFoldersAndShells() async throws {
        let firstContext = try shellContext(shell: "/bin/zsh"), secondContext = try shellContext(shell: "/bin/zsh")
        let first = LocalTerminalSession(directory: firstContext.directory)
        let second = LocalTerminalSession(directory: secondContext.directory)
        XCTAssertNotEqual(first.id, second.id)

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 420),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        for (index, terminal) in [first, second].enumerated() {
            let pane = NSHostingView(rootView: ShellTerminalPane(terminal: terminal, isSelected: true))
            pane.frame = NSRect(x: 480 * index, y: 0, width: 480, height: 400)
            window.contentView?.addSubview(pane)
        }
        window.orderFront(nil)
        defer { first.close(); second.close(); window.close() }

        first.start(environment: firstContext.environment)
        second.start(environment: secondContext.environment)
        XCTAssertEqual(first.state, .active)
        XCTAssertEqual(second.state, .active)
        try await waitFor { first.title == "zsh" && second.title == "zsh" }
        first.sendInput(Data("stty -echo; value=first; basename \"$(pwd -P)\"\n".utf8))
        second.sendInput(Data("stty -echo; value=second; basename \"$(pwd -P)\"\n".utf8))
        let firstMarker = firstContext.directory.lastPathComponent
        let secondMarker = secondContext.directory.lastPathComponent
        try await waitForScreen(first.display, firstMarker)
        try await waitForScreen(second.display, secondMarker)
        let firstScreen = try await first.display.snapshot()
        let secondScreen = try await second.display.snapshot()
        XCTAssertFalse(String(decoding: firstScreen, as: UTF8.self).contains(secondMarker))
        XCTAssertFalse(String(decoding: secondScreen, as: UTF8.self).contains(firstMarker))

        first.close()
        XCTAssertEqual(second.state, .active)
        second.sendInput(Data("printf 'STILL=%s\\n' \"$value\"\n".utf8))
        try await waitForScreen(second.display, "STILL=second")
    }

    func testWorkspaceLimitsLocalAndRemoteTabsTogetherAndReusesAnOpenRemoteTab() async throws {
        let hostKeys = try isolatedIdentity()
        let clientKeys = try isolatedIdentity()
        try hostKeys.pair(with: clientKeys.pairingCode)
        try clientKeys.pair(with: hostKeys.pairingCode)
        let host = SessionModel(role: .mac, identityProvider: { hostKeys }, cloudPreferences: try isolatedPreferences())
        let client = SessionModel(role: .mac, identityProvider: { clientKeys }, cloudPreferences: try isolatedPreferences())
        host.setReceiverTerminalEnabled(true, for: clientKeys.fingerprint)

        let transportWindow = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 240, height: 120),
                                       styleMask: [.titled], backing: .buffered, defer: false)
        transportWindow.isReleasedWhenClosed = false
        let stun = try LoopbackSTUN()
        defer { transportWindow.close(); stun.stop() }
        for device in [client, host] {
            device.stunAddress = stun.url
            transportWindow.contentView?.addSubview(device.transport.webView)
        }
        transportWindow.orderBack(nil)
        await client.createOffer()
        host.inbound = client.outbound
        await host.createAnswer()
        client.inbound = host.outbound
        await client.acceptAnswer()
        try await waitFor(timeout: 20) { client.terminalChannelReady && host.allowRemoteTerminal }
        client.openTerminal(columns: 80, rows: 24)
        try await waitFor { client.remoteTerminalAllowed }

        let workspace = TerminalWorkspace(model: client)
        let frameName = "JIKA.TabLimitTest." + UUID().uuidString
        let window = UnifiedWorkspaceWindow(workspace: workspace, navigation: MacWorkspaceNavigation(), autosaveName: frameName) { EmptyView() }
        defer {
            workspace.closeAll()
            window.close()
            NSWindow.removeFrame(usingName: frameName + ".v2")
        }
        let context = try shellContext()
        var environment = context.environment
        environment["PS1"] = ""
        func createTab() -> UUID? { workspace.createLocalTerminalForPeer(in: context.directory, environment: environment) }
        for _ in 0..<20 { _ = try XCTUnwrap(createTab()) }
        let original = workspace.tabs.map(\.id)
        XCTAssertFalse(workspace.canAddTab)
        XCTAssertFalse(workspace.openRemote(client, name: "Test Mac"))
        XCTAssertNil(createTab())
        workspace.openLocal(in: context.directory)
        let shortcut = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                                                       timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                       characters: "t", charactersIgnoringModifiers: "t",
                                                       isARepeat: false, keyCode: 17))
        XCTAssertTrue(window.performKeyEquivalent(with: shortcut))
        XCTAssertEqual(workspace.tabs.map(\.id), original)
        XCTAssertEqual(workspace.selectedTabID, original.first)

        workspace.closeTab(try XCTUnwrap(original.last))
        XCTAssertTrue(workspace.canAddTab)
        XCTAssertTrue(workspace.openRemote(client, name: "Test Mac"))
        let remoteID = try XCTUnwrap(workspace.selectedTabID)
        XCTAssertEqual(workspace.localTerminals.count, 19)
        XCTAssertFalse(workspace.canAddTab)
        XCTAssertNil(createTab())
        workspace.selectTab(try XCTUnwrap(original.first))
        XCTAssertTrue(workspace.openRemote(client, name: "Test Mac"))
        XCTAssertEqual(workspace.selectedTabID, remoteID)
        XCTAssertEqual(workspace.tabs.count, 20)
        workspace.closeTab(remoteID)
        _ = try XCTUnwrap(createTab())
        XCTAssertEqual(workspace.localTerminals.count, 20)
    }

    func testWorkspaceRemovesOnlyTabsWhoseShellExited() async throws {
        let identity = try isolatedIdentity()
        let model = SessionModel(role: .mac, identityProvider: { identity }, cloudPreferences: try isolatedPreferences())
        let workspace = TerminalWorkspace(model: model)
        defer { workspace.closeAll() }
        let context = try shellContext(shell: "/bin/zsh")
        workspace.ensureLocalTerminalForPeer(in: context.directory, environment: context.environment)
        for _ in 0..<2 {
            _ = try XCTUnwrap(workspace.createLocalTerminalForPeer(in: context.directory, environment: context.environment))
        }
        let terminals = workspace.localTerminals
        guard terminals.count == 3 else { return XCTFail("Expected three independent shells") }
        let (first, selected, next) = (terminals[0], terminals[1], terminals[2])
        workspace.selectTab(selected.id)

        selected.sendInput(Data("/bin/sleep 2\n".utf8))
        try await waitFor { selected.title == "sleep" }
        try await waitFor { selected.title == "zsh" }
        XCTAssertEqual(selected.state, .active)
        XCTAssertEqual(workspace.tabs.map(\.id), [first.id, selected.id, next.id])
        XCTAssertEqual(workspace.selectedTabID, selected.id)

        selected.sendInput(Data("exit\n".utf8))
        try await waitFor { workspace.tabs.map(\.id) == [first.id, next.id] }
        XCTAssertEqual(workspace.selectedTabID, next.id)
        XCTAssertEqual(next.state, .active)

        first.sendInput(Data("exit\n".utf8))
        try await waitFor { workspace.tabs.map(\.id) == [next.id] }
        XCTAssertEqual(workspace.selectedTabID, next.id)
        XCTAssertEqual(next.state, .active)

        next.sendInput(Data("exit\n".utf8))
        try await waitFor { !workspace.hasTabs }
        XCTAssertNil(workspace.selectedTabID)
    }

    private func checkRemoteTerminal(initiatorRole: SessionModel.Role, exerciseOutputBurst: Bool = false) async throws {
        let macIdentity = try isolatedIdentity(), clientIdentity = try isolatedIdentity()
        let profiles = TerminalProfileStore(defaults: try isolatedPreferences())
        var hostProfile = profiles.profile
        hostProfile.selectTheme(.solarizedLight)
        profiles.save(hostProfile)
        let mac = SessionModel(role: .mac, identityProvider: { macIdentity }, cloudPreferences: try isolatedPreferences(),
                               terminalProfiles: profiles)
        let client = SessionModel(role: initiatorRole, identityProvider: { clientIdentity },
                                  cloudPreferences: try isolatedPreferences())
        mac.pairingInput = client.ownCode
        client.pairingInput = mac.ownCode
        mac.pair()
        client.pair()
        let person = try personID(for: clientIdentity.fingerprint, in: mac)
        let forgotten = try isolatedIdentity()
        try forgotten.pair(with: mac.ownCode)
        try mac.savePairingCode(forgotten.pairingCode)
        mac.moveTerminalDevice(forgotten.fingerprint, to: person)
        mac.forgetPeer()

        let otherPeer = try isolatedIdentity()
        try mac.savePairingCode(otherPeer.pairingCode)
        mac.setTerminalAllowed(true, for: try personID(for: otherPeer.fingerprint, in: mac))
        XCTAssertEqual(mac.peerFingerprint, otherPeer.fingerprint)
        XCTAssertTrue(mac.remoteTerminalPreference)
        mac.inbound = try forgotten.makeOffer(sdp: "test offer from forgotten device").token
        await mac.createAnswer()
        XCTAssertEqual(mac.phase, .idle)
        XCTAssertTrue(mac.outbound.isEmpty)
        XCTAssertNotNil(mac.error)
        XCTAssertEqual(mac.peerFingerprint, otherPeer.fingerprint)

        let context = try shellContext(shell: "/bin/zsh"), otherContext = try shellContext(shell: "/bin/zsh")
        var currentAttachment: UUID?
        let previousReceiver = mac.transport.onEvent
        mac.transport.onEvent = { event in
            if case let .terminal(.openTab(id, _, _, _, _, _)) = event { currentAttachment = id }
            previousReceiver?(event)
        }
        let local = LocalTerminalSession(directory: context.directory)
        let other = LocalTerminalSession(directory: otherContext.directory)
        mac.setLocalTerminals([local, other])
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1_440, height: 420),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        for (index, model) in [client, mac].enumerated() {
            let pane: NSView = model === mac
                ? NSHostingView(rootView: ShellTerminalPane(terminal: local, isSelected: true))
                : NSHostingView(rootView: RemoteTerminalPane(model: model, isSelected: true))
            pane.frame = NSRect(x: 480 * index, y: 0, width: 480, height: 360)
            window.contentView?.addSubview(pane)
            model.transport.webView.frame = NSRect(x: 120 * index, y: 365, width: 100, height: 50)
            window.contentView?.addSubview(model.transport.webView)
        }
        let otherPane = NSHostingView(rootView: ShellTerminalPane(terminal: other, isSelected: false))
        otherPane.frame = NSRect(x: 960, y: 0, width: 480, height: 360)
        window.contentView?.addSubview(otherPane)
        window.orderFront(nil)
        defer { local.close(); other.close(); window.close() }

        local.start(environment: context.environment)
        other.start(environment: otherContext.environment)
        try await waitFor { local.state == .active && other.state == .active }
        local.sendInput(Data("stty -echo; shared=before; printf '\\nLOCAL=%s\\n' \"$shared\"\n".utf8))
        other.sendInput(Data("stty -echo; shared=second; printf '\\nOTHER=%s\\n' \"$shared\"\n".utf8))
        try await waitForScreen(local.display, "LOCAL=before")
        try await waitForScreen(other.display, "OTHER=second")

        let stun = try LoopbackSTUN()
        defer { stun.stop() }
        for model in [client, mac] { model.stunAddress = stun.url }
        await client.createOffer()
        XCTAssertNil(client.error)
        mac.inbound = client.outbound
        await mac.createAnswer()
        XCTAssertNil(mac.error)
        XCTAssertEqual(mac.peerFingerprint, clientIdentity.fingerprint)
        client.inbound = mac.outbound
        await client.acceptAnswer()
        try await waitFor(timeout: 20) { client.terminalChannelReady && mac.terminalChannelReady }

        XCTAssertFalse(mac.remoteTerminalPreference)
        XCTAssertFalse(mac.allowRemoteTerminal)
        XCTAssertFalse(mac.remoteTerminalAttached)
        XCTAssertEqual(local.state, .active)
        client.openTerminal(columns: 80, rows: 24)
        try await waitFor {
            if case .closed = client.terminalState { return true }
            return false
        }
        XCTAssertTrue(client.remoteTerminalTabsAvailable)
        XCTAssertTrue(client.remoteTerminalTabs.isEmpty)
        XCTAssertNil(client.remoteTerminalAppearance)
        mac.setTerminalAllowed(true, for: person)
        try await waitFor {
            client.remoteTerminalTabs.map(\.id) == [local.id, other.id] &&
                client.remoteTerminalTabs.map(\.title) == ["zsh", "zsh"]
        }
        client.openTerminal(columns: 80, rows: 24)
        try await waitFor(timeout: 12) { client.terminalState == .active && mac.remoteTerminalAttached }
        XCTAssertEqual(client.selectedRemoteTerminalTabID, local.id)
        XCTAssertEqual(client.remoteTerminalAppearance, hostProfile)
        if exerciseOutputBurst {
            try await checkOutputBurst(client: client, local: local, attachment: try XCTUnwrap(currentAttachment))
            await client.reset()
            await mac.reset()
            return
        }
        hostProfile.selectTheme(.homebrew)
        hostProfile.scrollback = 1234
        profiles.save(hostProfile)
        try await waitFor { client.remoteTerminalAppearance == hostProfile }
        let staleID = UUID()
        var deliveredStaleStyle = false
        let receive = client.transport.onEvent
        client.transport.onEvent = { event in
            receive?(event)
            if case let .terminal(.appearance(id, _)) = event, id == staleID { deliveredStaleStyle = true }
        }
        try await mac.transport.sendTerminal(.appearance(id: staleID, profile: .standard))
        try await waitFor { deliveredStaleStyle }
        client.transport.onEvent = receive
        XCTAssertEqual(client.remoteTerminalAppearance, hostProfile)
        try await waitForScreen(client.terminalDisplay, "LOCAL=before")
        client.sendTerminalInput(Data("/bin/sleep 30\n".utf8))
        try await waitFor { client.remoteTerminalTabs.map(\.title) == ["sleep", "zsh"] }
        XCTAssertEqual(client.selectedRemoteTerminalTabID, local.id)
        XCTAssertEqual(client.terminalState, .active)
        client.sendTerminalInput(Data([0x03]))
        try await waitFor { client.remoteTerminalTabs.map(\.title) == ["zsh", "zsh"] }
        client.sendTerminalInput(Data("printf 'REMOTE=%s\\n' \"$shared\"; shared=after\n".utf8))
        try await waitForScreen(local.display, "REMOTE=before")
        try await waitForScreen(client.terminalDisplay, "REMOTE=before")

        mac.setReceiverTerminalInputAllowed(false, for: clientIdentity.fingerprint)
        try await waitFor { client.remoteTerminalAllowed && !client.remoteTerminalInputAllowed && !client.canCreateRemoteTerminalTab }
        XCTAssertTrue(mac.remoteTerminalAttached)
        let attachment = try XCTUnwrap(currentAttachment)
        let expectedGrid = local.localGrid
        try await client.transport.sendTerminal(.input(id: attachment, bytes: Data("shared=unexpected\n".utf8)))
        try await client.transport.sendTerminal(.resize(id: attachment, columns: 499, rows: 299))
        let readOnlyCreate = UUID()
        var rejected = false
        let previousClientReceiver = client.transport.onEvent
        client.transport.onEvent = { event in
            previousClientReceiver?(event)
            if case let .terminal(.tabCreated(request, nil)) = event, request == readOnlyCreate { rejected = true }
        }
        try await client.transport.sendTerminal(.createTab(requestID: readOnlyCreate))
        try await waitFor { rejected }
        client.transport.onEvent = previousClientReceiver
        local.sendInput(Data("printf 'READONLY=%s\\n' \"$shared\"; stty size\n".utf8))
        try await waitForScreen(client.terminalDisplay, "READONLY=after")
        try await waitForScreen(client.terminalDisplay, "\(expectedGrid.rows) \(expectedGrid.columns)")
        mac.setReceiverTerminalInputAllowed(true, for: clientIdentity.fingerprint)
        try await waitFor { client.remoteTerminalInputAllowed }

        client.selectRemoteTerminalTab(other.id)
        try await waitFor(timeout: 12) { client.terminalState == .active && mac.remoteTerminalAttached }
        XCTAssertEqual(client.selectedRemoteTerminalTabID, other.id)
        try await waitForScreen(client.terminalDisplay, "OTHER=second")
        client.sendTerminalInput(Data("printf 'SWITCHED=%s\\n' \"$shared\"\n".utf8))
        try await waitForScreen(other.display, "SWITCHED=second")
        let localScreen = try await local.display.snapshot()
        XCTAssertFalse(String(decoding: localScreen, as: UTF8.self).contains("SWITCHED=second"))

        other.close()
        try await waitFor(timeout: 12) {
            client.remoteTerminalTabs.map(\.id) == [local.id] && client.selectedRemoteTerminalTabID == local.id &&
                client.terminalState == .active && mac.remoteTerminalAttached
        }
        try await waitForScreen(client.terminalDisplay, "REMOTE=before")

        client.closeTerminal()
        XCTAssertNil(client.remoteTerminalAppearance)
        try await waitFor { !mac.remoteTerminalAttached }
        XCTAssertTrue(mac.allowRemoteTerminal)
        XCTAssertEqual(local.state, .active)
        local.sendInput(Data("printf 'DETACHED=%s\\n' \"$shared\"\n".utf8))
        try await waitForScreen(local.display, "DETACHED=after")
        client.openTerminal(columns: 88, rows: 26)
        try await waitFor(timeout: 12) { client.terminalState == .active && mac.remoteTerminalAttached }
        try await waitForScreen(client.terminalDisplay, "DETACHED=after")

        mac.setTerminalAllowed(false, for: person)
        XCTAssertFalse(mac.allowRemoteTerminal)
        XCTAssertFalse(mac.remoteTerminalAttached)
        try await waitFor { !mac.remoteTerminalAttached && client.remoteTerminalTabs.isEmpty }
        XCTAssertEqual(local.state, .active)
        mac.setTerminalAllowed(true, for: person)
        try await waitFor(timeout: 12) { client.terminalState == .active && mac.remoteTerminalAttached }

        await client.reset()
        try await waitFor(timeout: 15) { !mac.remoteTerminalAttached && !mac.allowRemoteTerminal }
        XCTAssertTrue(mac.remoteTerminalPreference)
        XCTAssertEqual(local.state, .active)
        local.sendInput(Data("printf 'OFFLINE=%s\\n' \"$shared\"\n".utf8))
        try await waitForScreen(local.display, "OFFLINE=after")
        await mac.reset()
    }

    private func personID(for fingerprint: String, in model: SessionModel) throws -> UUID {
        try XCTUnwrap(model.terminalPeople.first { person in
            person.devices.contains { $0.id == fingerprint }
        }?.id)
    }

    private func reloadableMac() throws -> @MainActor () throws -> SessionModel {
        let suite = "JIKA.test.terminal.preference." + UUID().uuidString
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let identityPreferences = try isolatedPreferences()
        let keys = Curve25519.Signing.PrivateKey().rawRepresentation + Curve25519.KeyAgreement.PrivateKey().rawRepresentation
        return {
            let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
            let identity = try PairingIdentity(keyMaterial: keys, defaults: identityPreferences, now: Date.init)
            return SessionModel(role: .mac, identityProvider: { identity }, cloudPreferences: preferences)
        }
    }

    private func shellContext(shell: String = "/bin/sh") throws -> (directory: URL, environment: [String: String]) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return (directory, ["SHELL": shell, "HOME": directory.path, "ZDOTDIR": directory.path, "PATH": "/usr/bin:/bin",
                            "ENV": "/dev/null", "HISTFILE": "/dev/null", "PS1": "> ", "LC_CTYPE": "UTF-8"])
    }

    private func isolatedPreferences() throws -> UserDefaults {
        let name = "JIKA.test." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: name) }
        return defaults
    }

    private func isolatedIdentity() throws -> PairingIdentity {
        let keys = Curve25519.Signing.PrivateKey().rawRepresentation + Curve25519.KeyAgreement.PrivateKey().rawRepresentation
        return try PairingIdentity(keyMaterial: keys, defaults: isolatedPreferences(), now: Date.init)
    }

    private func checkOutputBurst(client: SessionModel, local: LocalTerminalSession, attachment: UUID) async throws {
        try await waitForScreen(client.terminalDisplay, "LOCAL=before")
        let renderer = try XCTUnwrap(client.terminalDisplay.desktopWebView)
        _ = try await renderer.evaluateJavaScript("""
            (() => {
                const write = peerTerminal.write;
                let resume = null;
                peerTerminal.write = bytes => new Promise(resolve => {
                    resume = () => resolve(write(bytes));
                });
                window.resumeBurstRendering = () => {
                    peerTerminal.write = write;
                    resume?.();
                };
                return true;
            })()
            """)
        var bytes = Data()
        let receive = client.transport.onEvent
        client.transport.onEvent = { event in
            if case let .terminal(.output(id, chunk)) = event, id == attachment { bytes.append(chunk) }
            receive?(event)
        }
        defer { client.transport.onEvent = receive }

        let command = #"/usr/bin/awk 'BEGIN { for (i=1; i<=65000; i++) printf "JIKA-FLOOD-%07d-abcdefghijklmnop\n", i; print "JIKA-BURST-END" }'"#
        client.sendTerminalInput(Data((command + "\n").utf8))
        do {
            try await waitFor(timeout: 10) { bytes.count >= TerminalFrame.outputWindow - TerminalFrame.maxChunk }
        } catch {
            XCTFail("Received \(bytes.count) bytes while rendering was paused. Client: \(client.terminalState), shell: \(local.state). First output: \(String(decoding: bytes.prefix(120), as: UTF8.self))")
            throw error
        }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertLessThanOrEqual(bytes.count, TerminalFrame.outputWindow)
        XCTAssertEqual(client.terminalState, .active)

        _ = try await renderer.evaluateJavaScript("window.resumeBurstRendering()")
        let marker = Data("\r\nJIKA-BURST-END\r\n".utf8)
        try await waitFor(timeout: 30) { bytes.range(of: marker) != nil }
        let lines = String(decoding: bytes, as: UTF8.self).split(whereSeparator: \.isNewline)
            .filter { $0.hasPrefix("JIKA-FLOOD-") }
        XCTAssertEqual(lines.count, 65_000)
        XCTAssertTrue(lines.enumerated().allSatisfy { index, line in
            Int(line.dropFirst("JIKA-FLOOD-".count).prefix(7)) == index + 1
        })
        try await waitForScreen(client.terminalDisplay, "JIKA-BURST-END")
        XCTAssertNil(client.terminalDisplay.renderError)
        XCTAssertNil(local.display.renderError)
        XCTAssertEqual(local.state, .active)
        client.sendTerminalInput(Data("printf 'STILL-RESPONDING\\n'\n".utf8))
        try await waitForScreen(client.terminalDisplay, "STILL-RESPONDING")
    }

    private func waitForScreen(_ display: TerminalDisplay, _ marker: String) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while true {
            let snapshot = try await display.snapshot()
            let screen = String(decoding: snapshot, as: UTF8.self)
            if screen.contains(marker) { return }
            guard ContinuousClock.now < deadline else {
                XCTFail("Did not render \(marker): \(screen.debugDescription)")
                throw NSError(domain: "ShellHostTests.ScreenTimeout", code: 1)
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func waitFor(timeout: Int = 4, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(timeout)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                throw NSError(domain: "ShellHostTests.Timeout", code: 1)
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
#endif
