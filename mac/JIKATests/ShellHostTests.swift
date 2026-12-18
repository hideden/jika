#if os(macOS)
import XCTest
import CryptoKit
import Security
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

    func testCommandPathPreferenceAppliesToNewLoginShells() async throws {
        let defaults = try isolatedPreferences()
        let helpers = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers").path
        for enabled: Bool? in [nil, false, true] {
            if let enabled { defaults.set(enabled, forKey: MacLaunchPreferences.addCommandToPathKey) }
            let context = try shellContext(shell: "/bin/zsh")
            let existing = context.directory.appendingPathComponent("Existing Tools").path
            var environment = context.environment
            environment["PATH"] = existing + ":/usr/bin:/bin"
            if enabled == true {
                environment["PATH"] = helpers + "/:" + helpers + ":" + environment["PATH"]!
            }
            var exited = false
            let host = ShellHost()
            defer { host.stop() }
            host.onExit = { _, _ in exited = true }
            try host.launch(in: context.directory, environment: environment, enableSixel: enabled == true, preferences: defaults)
            try host.open(columns: 80, rows: 24)
            try host.write(Data("""
                print -r -- "$PATH" > shell-path
                command -v jika > resolved && jika --help > usage
                exit

                """.utf8))
            try await waitFor { exited }
            let path = try String(contentsOf: context.directory.appendingPathComponent("shell-path"), encoding: .utf8)
                .trimmingCharacters(in: .newlines).components(separatedBy: ":")
            let resolved = try String(contentsOf: context.directory.appendingPathComponent("resolved"), encoding: .utf8)
                .trimmingCharacters(in: .newlines)
            XCTAssertTrue(path.contains(existing))
            if enabled == false {
                XCTAssertFalse(path.contains(helpers))
                XCTAssertNotEqual(resolved, helpers + "/jika")
            } else {
                XCTAssertEqual(path.filter { $0 == helpers || $0 == helpers + "/" }.count, 1)
                XCTAssertEqual(resolved, helpers + "/jika")
                let usage = try String(contentsOf: context.directory.appendingPathComponent("usage"), encoding: .utf8)
                XCTAssertTrue(usage.contains("jika send"))
            }
        }
    }

    func testSixelShellUsesPackagedTerminalDefinition() async throws {
        let host = ShellHost()
        defer { host.stop() }
        let context = try shellContext()
        var environment = context.environment
        environment["TERM_PROGRAM"] = "Apple_Terminal"
        var bytes = Data()
        var exited = false
        host.onOutput = { bytes.append($0) }
        host.onExit = { _, _ in exited = true }
        try host.launch(in: context.directory, environment: environment, enableSixel: true)
        XCTAssertTrue(host.sixelEnabled)
        try host.open(columns: 80, rows: 24, pixels: CGSize(width: 640, height: 384))
        try host.write(Data("""
            stty -echo
            printf '\\nTERM=%s\\nPROGRAM=%s\\n' "$TERM" "${TERM_PROGRAM-unset}"
            /usr/bin/infocmp "$TERM" >/dev/null && printf '\\nTERMINFO_OK\\n'
            exit

            """.utf8))
        try await waitFor { exited }
        let transcript = String(decoding: bytes, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n")
        XCTAssertTrue(transcript.contains("\nTERM=jika-sixel\nPROGRAM=unset\n"), transcript)
        XCTAssertTrue(transcript.contains("\nTERMINFO_OK\n"), transcript)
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

    func testDefaultLanguageFillsOnlyAMissingLocale() {
        let japan = Locale(identifier: "ja_JP")
        func language(_ variables: [String: String], _ locale: Locale, _ preferred: [String]) -> String? {
            ShellHost.defaultLanguage(for: variables, locale: locale, preferredLanguages: preferred)
        }
        XCTAssertEqual(language([:], japan, ["ja-JP"]), "ja_JP.UTF-8")
        XCTAssertEqual(language(["LANG": "", "LC_MESSAGES": "C"], japan, ["ja-JP"]), "ja_JP.UTF-8")
        // macOS has no locale definition for this language together with this region.
        XCTAssertEqual(language([:], Locale(identifier: "en_JP"), ["en-JP", "ja-JP"]), "en_US.UTF-8")
        XCTAssertEqual(language([:], Locale(identifier: "en_JP"), []), "en_US.UTF-8")
        // The app has no German text, so its locale is English; the shell still gets the user's language.
        XCTAssertEqual(language([:], Locale(identifier: "en_DE"), ["de-DE", "en-DE"]), "de_DE.UTF-8")
        XCTAssertEqual(language([:], Locale(identifier: "en_JP"), ["de-DE"]), "de_DE.UTF-8")
        XCTAssertEqual(language([:], Locale(identifier: "en_TW"), ["zh-Hant-TW"]), "zh_TW.UTF-8")
        for name in ["LANG", "LC_ALL", "LC_CTYPE"] {
            XCTAssertNil(language([name: "C"], japan, ["ja-JP"]))
        }
        XCTAssertNil(ShellHost.defaultLanguage(for: ["LC_CTYPE": "UTF-8"]))
    }

    func testLargePasteWhileForegroundJobIsNotReadingKeepsTheShell() async throws {
        let host = ShellHost()
        defer { host.stop() }
        let context = try shellContext()
        var output = Data()
        var exits = 0
        host.onOutput = { output.append($0) }
        host.onExit = { _, _ in exits += 1 }
        try host.launch(in: context.directory, environment: context.environment)
        try host.open(columns: 80, rows: 24)
        try host.write(Data("stty -echo; printf '%s%s\\n' PASTE READY\n".utf8))
        try await waitFor { String(decoding: output, as: UTF8.self).contains("PASTEREADY") }

        // Nothing reads the terminal during the sleep, so the input waits in the host.
        try host.write(Data("sleep 1; wc -c; printf '%s%s\\n' PASTE DONE\n".utf8))
        let chunk = Data(String(repeating: String(repeating: "x", count: 255) + "\n", count: 32).utf8)
        for _ in 0..<75 { try host.write(chunk) }
        try host.write(Data([4]))
        XCTAssertTrue(host.isReady)

        try await waitFor(timeout: 20) { String(decoding: output, as: UTF8.self).contains("PASTEDONE") }
        let transcript = String(decoding: output, as: UTF8.self)
        XCTAssertTrue(transcript.contains("\(75 * chunk.count)\r\n"), transcript)
        XCTAssertTrue(host.isReady)
        XCTAssertEqual(exits, 0)
    }

    func testPhoneJoinsAnExistingLocalTerminalAndDetaches() async throws {
        try await checkRemoteTerminal(initiatorRole: .phone)
    }

    func testRichTabSubscriptionFollowsBackgroundShellAndStopsOnRevocation() async throws {
        try await checkRemoteTerminal(initiatorRole: .phone, exerciseTabDetails: true)
    }

    func testSplitPermissionsDecodeAcrossProtocolVersions() throws {
        enum Legacy: Codable, Equatable { case permission(Bool, allowsInput: Bool? = nil) }
        let old = Legacy.permission(true, allowsInput: false)
        enum SplitVersion: Codable, Equatable { case permission(Bool, allowsInput: Bool?, supportsSplit: Bool?) }
        let new = TerminalFrame.permission(true, allowsInput: false, supportsSplit: true, maximumAttachments: 20)
        let split = SplitVersion.permission(true, allowsInput: false, supportsSplit: true)
        XCTAssertEqual(try JSONDecoder().decode(SplitVersion.self, from: JSONEncoder().encode(new)), split)
        XCTAssertEqual(try JSONDecoder().decode(TerminalFrame.self, from: JSONEncoder().encode(split)),
                       .permission(true, allowsInput: false, supportsSplit: true))
        XCTAssertEqual(try JSONDecoder().decode(Legacy.self, from: JSONEncoder().encode(new)), old)
        XCTAssertEqual(try JSONDecoder().decode(TerminalFrame.self, from: JSONEncoder().encode(old)),
                       .permission(true, allowsInput: false))
    }

    func testSplitTerminalRoutesInputAndLetsOnePaneContinueWhenTheOtherIsStalled() async throws {
        try await checkRemoteTerminal(initiatorRole: .phone, exerciseSplit: true)
    }

    func testRemoteTerminalWaitsForRenderingDuringLargeOutputAndStaysOpen() async throws {
        try await checkRemoteTerminal(initiatorRole: .phone, exerciseOutputBurst: true)
    }

    func testViewOnlyDeviceThatStopsRenderingIsDroppedWithoutHoldingTheShell() async throws {
        try await checkRemoteTerminal(initiatorRole: .phone, viewOnlyBurst: .viewOnlyFromTheStart)
    }

    func testRevokingInputFromAStalledDeviceReleasesTheShell() async throws {
        try await checkRemoteTerminal(initiatorRole: .phone, viewOnlyBurst: .inputRevokedWhileStalled)
    }

    func testOnlyAForegroundCommandInAnyWindowCountsAsRunning() async throws {
        let identity = try isolatedIdentity()
        let model = SessionModel(role: .mac, identityProvider: { identity }, cloudPreferences: try isolatedPreferences())
        let workspace = TerminalWorkspace(model: model), other = workspace.makeSibling()
        defer { workspace.closeAll() }
        let context = try shellContext(shell: "/bin/zsh")
        _ = try XCTUnwrap(workspace.createLocalTerminalForPeer(in: context.directory, environment: context.environment))
        let id = try XCTUnwrap(other.createLocalTerminalForPeer(in: context.directory, environment: context.environment))
        let terminal = try XCTUnwrap(other.localTerminals.first { $0.id == id })
        XCTAssertFalse(LocalTerminalSession(directory: context.directory).isRunningCommand)

        terminal.sendInput(Data("/bin/sleep 30\n".utf8))
        try await waitFor { terminal.title == "sleep" }
        XCTAssertTrue(terminal.isRunningCommand)
        // Quitting closes every window, so the command in the other window counts here too.
        XCTAssertTrue(workspace.hasRunningCommand)
        XCTAssertTrue(other.hasRunningCommand)

        terminal.sendInput(Data([0x03]))
        try await waitFor { terminal.title == "zsh" }
        XCTAssertFalse(terminal.isRunningCommand)
        try await waitFor { !workspace.hasRunningCommand }

        terminal.sendInput(Data("/bin/sleep 30\n".utf8))
        try await waitFor { workspace.hasRunningCommand }
        terminal.close()
        XCTAssertFalse(terminal.isRunningCommand)
        try await waitFor { !workspace.hasRunningCommand }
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
        XCTAssertFalse(mac.receiverServices(for: phone.fingerprint).terminalInputAllowed)
        XCTAssertFalse(mac.receiverServices(for: phone.fingerprint).terminalImagePasteAllowed)
        mac.setReceiverTerminalImagePasteAllowed(true, for: phone.fingerprint)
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
                       ReceiverServices(terminalEnabled: true, terminalInputAllowed: false, terminalImagePasteAllowed: true, screenEnabled: true,
                                        screenDisplayID: display, screenControlAllowed: true))
        XCTAssertFalse(restarted.receiverServices(for: laptop.fingerprint).terminalEnabled)
        XCTAssertFalse(restarted.receiverServices(for: laptop.fingerprint).terminalImagePasteAllowed)
        XCTAssertNil(restarted.receiverServices(for: laptop.fingerprint).screenDisplayID)
        restarted.setReceiverScreenDisplay(nil, for: phone.fingerprint)
        restarted.setReceiverScreenControlAllowed(true, for: phone.fingerprint)
        XCTAssertFalse(restarted.receiverServices(for: phone.fingerprint).screenControlAllowed)
        XCTAssertNil(try load().receiverServices(for: phone.fingerprint).screenDisplayID)
    }

    func testProtectedReceiverGrantsPersistAndDoNotFollowAReplacementRegistration() throws {
        let defaults = try isolatedPreferences()
        let service = "JIKA.test.receiver-grants." + UUID().uuidString
        defer {
            SecItemDelete([kSecClass: kSecClassGenericPassword, kSecAttrService: service,
                           kSecUseDataProtectionKeychain: true] as CFDictionary)
        }
        let keys = Curve25519.Signing.PrivateKey().rawRepresentation + Curve25519.KeyAgreement.PrivateKey().rawRepresentation
        func loadIdentity() throws -> PairingIdentity {
            try PairingIdentity(keyMaterial: keys, defaults: defaults, now: Date.init,
                                trustStore: ProtectedTrustStore(service: service))
        }
        let host = try loadIdentity(), peer = try isolatedIdentity()
        try host.pair(with: peer.pairingCode)
        let id = peer.fingerprint
        let folder = try shellContext().directory
        let displayID = CGMainDisplayID()
        func reload() -> SessionModel {
            SessionModel(role: .mac, identityProvider: loadIdentity, cloudPreferences: defaults)
        }
        let settings = reload()
        settings.setReceiverTerminalPermissions(enabled: true, allowsInput: true, for: id)
        settings.setReceiverScreenDisplay(displayID, for: id)
        settings.setReceiverScreenControlAllowed(true, for: id)
        settings.setBrowserAllowed(true, for: id)
        try settings.setSharedFolder(folder, access: .readOnly, for: id)
        let originalGrant = try XCTUnwrap(settings.sharedFolder(for: id))
        let initial = reload()
        XCTAssertTrue(initial.receiverServices(for: id).terminalInputAllowed)
        XCTAssertTrue(initial.receiverServices(for: id).screenControlAllowed)
        XCTAssertEqual(initial.receiverServices(for: id).screenDisplayID, displayID)
        XCTAssertTrue(initial.browserAllowed(for: id))
        XCTAssertEqual(initial.sharedFolder(for: id), originalGrant)

        initial.setBrowserAllowed(false, for: id)
        initial.setReceiverTerminalInputAllowed(false, for: id)
        initial.setReceiverScreenControlAllowed(false, for: id)
        let restarted = reload()
        XCTAssertFalse(restarted.browserAllowed(for: id))
        XCTAssertFalse(restarted.receiverServices(for: id).terminalInputAllowed)
        XCTAssertFalse(restarted.receiverServices(for: id).screenControlAllowed)
        XCTAssertFalse(restarted.receiverServices(for: id).terminalImagePasteAllowed)
        XCTAssertEqual(restarted.sharedFolder(for: id), originalGrant)

        // Simulate an interruption after a peer was forgotten, before its grants were cleaned up.
        try host.forgetPeer(id, announceToAccount: false)
        try host.pair(with: peer.pairingCode)
        let replacement = reload()
        XCTAssertEqual(replacement.receiverServices(for: id), ReceiverServices())
        XCTAssertNil(replacement.sharedFolder(for: id))
        XCTAssertFalse(replacement.browserAllowed(for: id))
    }

    func testUnreadableProtectedPermissionsClosePreviouslyAvailableServices() throws {
        let defaults = try isolatedPreferences()
        let host = try isolatedIdentity(), peer = try isolatedIdentity()
        try host.pair(with: peer.pairingCode)
        let model = SessionModel(role: .mac, identityProvider: { host }, cloudPreferences: defaults)
        model.setReceiverTerminalEnabled(true, for: peer.fingerprint)
        model.setBrowserAllowed(true, for: peer.fingerprint)
        XCTAssertTrue(model.browserAllowed(for: peer.fingerprint))
        let store = TerminalPeopleStore(identity: host)
        _ = try host.trustStore.update(account: store.account, initial: { throw CocoaError(.fileNoSuchFile) }) { _ in Data([0xFF]) }
        model.setBrowserAllowed(false, for: peer.fingerprint)
        XCTAssertNotNil(model.error)
        XCTAssertEqual(model.receiverServices(for: peer.fingerprint), ReceiverServices())
        XCTAssertFalse(model.browserAllowed(for: peer.fingerprint))
        XCTAssertNil(model.sharedFolder(for: peer.fingerprint))
    }

    func testUnmarkedMacIgnoresUnsignedAndPreviouslyImportedReceiverGrantsOnEveryLaunch() throws {
        let defaults = try isolatedPreferences()
        let service = "JIKA.test.unmarked-receiver." + UUID().uuidString
        let keys = Curve25519.Signing.PrivateKey().rawRepresentation + Curve25519.KeyAgreement.PrivateKey().rawRepresentation
        let keyQuery: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                       kSecAttrAccount as String: "device"]
        var unmarkedKey = keyQuery
        unmarkedKey[kSecValueData as String] = keys
        unmarkedKey[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        XCTAssertEqual(SecItemAdd(unmarkedKey as CFDictionary, nil), errSecSuccess)
        defer { SecItemDelete(keyQuery as CFDictionary) }
        let host = try PairingIdentity(keychainService: service, defaults: defaults)
        let previousService = service + ".trust." + host.fingerprint
        defer {
            for name in [previousService, service + ".trust.v2." + host.fingerprint] {
                SecItemDelete([kSecClass: kSecClassGenericPassword, kSecAttrService: name,
                               kSecUseDataProtectionKeychain: true] as CFDictionary)
            }
        }
        let peer = try isolatedIdentity()
        try host.pair(with: peer.pairingCode)
        let id = peer.fingerprint, registration = try XCTUnwrap(host.browserDataStoreIdentifier(for: id))
        let displayUUID = try XCTUnwrap(CGDisplayCreateUUIDFromDisplayID(CGMainDisplayID())?.takeRetainedValue())
        let folder = try MacSharedFolderGrant(url: shellContext().directory, access: .readWrite)
        var person = TerminalPerson(device: .init(id: id, name: "Tablet", registrationID: registration, isListed: true,
                                                 terminalEnabled: true, terminalInputAllowed: true, terminalImagePasteAllowed: true,
                                                 screenDisplayUUID: CFUUIDCreateString(nil, displayUUID) as String,
                                                 screenControlAllowed: true, fileShare: folder, browserAllowed: true))
        person.setTerminalAllowed(true)
        let forged = try JSONEncoder().encode([person])
        let oldPreferencesKey = "terminal.people.v1.mac"
        defaults.set(forged, forKey: oldPreferencesKey)
        let previous = ProtectedTrustStore(service: previousService)
        _ = try previous.update(account: TerminalPeopleStore(identity: host).account, initial: { forged }) { _ in forged }

        func assertDenied(_ identity: PairingIdentity) {
            let model = SessionModel(role: .mac, identityProvider: { identity }, cloudPreferences: defaults)
            XCTAssertEqual(identity.registeredPeerFingerprints, [id])
            XCTAssertEqual(model.receiverServices(for: id), ReceiverServices())
            XCTAssertFalse(model.browserAllowed(for: id))
            XCTAssertNil(model.sharedFolder(for: id))
        }
        assertDenied(host)
        defaults.set(forged, forKey: oldPreferencesKey)
        assertDenied(try PairingIdentity(keychainService: service, defaults: defaults))
        XCTAssertNil(defaults.object(forKey: oldPreferencesKey))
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
        XCTAssertFalse(fresh.remoteTerminalPreference)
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
        XCTAssertFalse(cold.remoteTerminalPreference)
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

    func testNewGroupMembersNeedAnExplicitTerminalGrant() throws {
        let reload = try reloadableMac()
        let host = try reload()
        let original = try isolatedIdentity(), automatic = try isolatedIdentity(), moved = try isolatedIdentity()
        try host.savePairingCode(original.pairingCode)
        host.markTerminalDeviceAsSameAccount(original.fingerprint)
        let person = try personID(for: original.fingerprint, in: host)
        host.setTerminalAllowed(true, for: person)
        try host.savePairingCode(automatic.pairingCode)
        host.markTerminalDeviceAsSameAccount(automatic.fingerprint)
        try host.savePairingCode(moved.pairingCode)
        host.moveTerminalDevice(moved.fingerprint, to: person)
        let restarted = try reload()
        XCTAssertTrue(restarted.receiverServices(for: original.fingerprint).terminalInputAllowed)
        for device in [automatic, moved] {
            XCTAssertEqual(try personID(for: device.fingerprint, in: restarted), person)
            XCTAssertEqual(restarted.receiverServices(for: device.fingerprint), ReceiverServices())
            XCTAssertFalse(restarted.browserAllowed(for: device.fingerprint))
            XCTAssertNil(restarted.sharedFolder(for: device.fingerprint))
        }
        restarted.setReceiverTerminalInputAllowed(false, for: moved.fingerprint)
        restarted.setTerminalAllowed(true, for: person)
        XCTAssertTrue(restarted.receiverServices(for: automatic.fingerprint).terminalInputAllowed)
        XCTAssertTrue(restarted.receiverServices(for: moved.fingerprint).terminalEnabled)
        XCTAssertFalse(restarted.receiverServices(for: moved.fingerprint).terminalInputAllowed)
    }

    func testProtectedGroupGrantsWithoutMemberSnapshotsPreserveOnlyUnambiguousPermissions() throws {
        let defaults = try isolatedPreferences(), host = try isolatedIdentity()
        var groups: [TerminalPerson] = []
        var viewOnly: [String] = [], denied: [String] = []
        for sameAccount in [true, false] {
            let first = try isolatedIdentity(), moved = try isolatedIdentity()
            for device in [first, moved] { try host.pair(with: device.pairingCode) }
            let registrations = try host.registeredPeerDataStoreIdentifiers()
            var group = TerminalPerson(device: .init(id: first.fingerprint, name: "First",
                                                     registrationID: try XCTUnwrap(registrations[first.fingerprint]), terminalEnabled: true))
            group.devices.append(.init(id: moved.fingerprint, name: "Moved",
                                       registrationID: try XCTUnwrap(registrations[moved.fingerprint]), manuallyAssigned: true))
            group.isDefaultSelf = sameAccount
            group.permissionOverride = true
            groups.append(group)
            viewOnly.append(first.fingerprint)
            denied.append(moved.fingerprint)
        }
        // Other members may have been forgotten, leaving the newcomer alone in the group.
        for sameAccount in [true, false] {
            let last = try isolatedIdentity()
            try host.pair(with: last.pairingCode)
            let registration = try XCTUnwrap(host.browserDataStoreIdentifier(for: last.fingerprint))
            var group = TerminalPerson(device: .init(id: last.fingerprint, name: "Last", registrationID: registration,
                                                     manuallyAssigned: !sameAccount))
            group.isDefaultSelf = sameAccount
            group.permissionOverride = true
            groups.append(group)
            denied.append(last.fingerprint)
        }
        let single = try isolatedIdentity()
        try host.pair(with: single.pairingCode)
        let registration = try XCTUnwrap(host.browserDataStoreIdentifier(for: single.fingerprint))
        var explicitlyGranted = TerminalPerson(device: .init(id: single.fingerprint, name: "Single", registrationID: registration))
        explicitlyGranted.permissionOverride = true
        groups.append(explicitlyGranted)
        _ = try host.trustStore.read(account: TerminalPeopleStore(identity: host).account) { try JSONEncoder().encode(groups) }
        let model = SessionModel(role: .mac, identityProvider: { host }, cloudPreferences: defaults)
        XCTAssertTrue(model.receiverServices(for: single.fingerprint).terminalInputAllowed)
        for fingerprint in viewOnly {
            XCTAssertEqual(model.receiverServices(for: fingerprint), ReceiverServices(terminalEnabled: true))
        }
        for fingerprint in denied {
            XCTAssertEqual(model.receiverServices(for: fingerprint), ReceiverServices())
        }
    }

    func testAutomaticallyGroupedDevicesRequireManualTerminalPermissionAfterReload() async throws {
        let loadMac = try reloadableMac()
        let phone = try isolatedIdentity(), mac = try isolatedIdentity()
        let verified = try loadMac()
        try verified.savePairingCode(phone.pairingCode)
        verified.markTerminalDeviceAsSameAccount(phone.fingerprint)
        let person = try personID(for: phone.fingerprint, in: verified)
        try verified.savePairingCode(mac.pairingCode)
        verified.markTerminalDeviceAsSameAccount(mac.fingerprint)
        XCTAssertEqual(try personID(for: mac.fingerprint, in: verified), person)
        XCTAssertFalse(verified.remoteTerminalPreference)

        let cold = try loadMac()
        for device in [phone, mac] {
            XCTAssertEqual(try personID(for: device.fingerprint, in: cold), person)
            XCTAssertTrue(cold.selectRegisteredPeer(device.fingerprint))
            XCTAssertFalse(cold.remoteTerminalPreference)
        }
        XCTAssertTrue(cold.selectRegisteredPeer(phone.fingerprint))
        cold.markTerminalDeviceAsSameAccount(phone.fingerprint)
        XCTAssertFalse(cold.remoteTerminalPreference)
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
        XCTAssertFalse(mac.remoteTerminalPreference)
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

    func testWorkspaceMixesRemoteTabsAndSharesOnlyLocalShellsWithAnIncomingViewer() async throws {
        let localKeys = try isolatedIdentity()
        let firstKeys = try isolatedIdentity()
        let secondKeys = try isolatedIdentity()
        let viewerKeys = try isolatedIdentity()
        for peer in [firstKeys, secondKeys, viewerKeys] {
            try localKeys.pair(with: peer.pairingCode)
            try peer.pair(with: localKeys.pairingCode)
        }
        func session(_ keys: PairingIdentity) throws -> SessionModel {
            SessionModel(role: .mac, identityProvider: { keys }, cloudPreferences: try isolatedPreferences())
        }
        let local = try session(localKeys), viewer = try session(viewerKeys)
        let firstHost = try session(firstKeys), firstLink = try session(localKeys)
        let secondHost = try session(secondKeys), secondLink = try session(localKeys)
        firstHost.setReceiverTerminalEnabled(true, for: localKeys.fingerprint)
        secondHost.setReceiverTerminalPermissions(enabled: true, allowsInput: true, for: localKeys.fingerprint)
        local.setReceiverTerminalEnabled(true, for: viewerKeys.fingerprint)
        // A manual offer uses the active paired peer.
        try firstLink.savePairingCode(firstKeys.pairingCode)
        try secondLink.savePairingCode(secondKeys.pairingCode)

        let workspace = TerminalWorkspace(model: local)
        let firstWorkspace = TerminalWorkspace(model: firstHost)
        let secondWorkspace = TerminalWorkspace(model: secondHost)
        let context = try shellContext()
        func addShell(to workspace: TerminalWorkspace) -> UUID? {
            workspace.createLocalTerminalForPeer(in: context.directory, environment: context.environment)
        }
        secondHost.onCreateLocalTerminal = { addShell(to: secondWorkspace) }
        let localID = try XCTUnwrap(addShell(to: workspace))
        let firstIDs = try [XCTUnwrap(addShell(to: firstWorkspace)), XCTUnwrap(addShell(to: firstWorkspace))]
        let secondID = try XCTUnwrap(addShell(to: secondWorkspace))

        let stun = try LoopbackSTUN()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 160),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let sessions = [local, viewer, firstHost, firstLink, secondHost, secondLink]
        for (index, device) in sessions.enumerated() {
            device.stunAddress = stun.url
            device.transport.webView.frame = NSRect(x: 100 * index, y: 0, width: 100, height: 100)
            window.contentView?.addSubview(device.transport.webView)
        }
        window.orderBack(nil)
        defer {
            secondHost.onCreateLocalTerminal = nil
            for workspace in [workspace, firstWorkspace, secondWorkspace] { workspace.closeAll() }
            window.close()
            stun.stop()
        }
        func connect(_ client: SessionModel, to host: SessionModel) async throws {
            await client.createOffer()
            host.inbound = client.outbound
            await host.createAnswer()
            client.inbound = host.outbound
            await client.acceptAnswer()
            try await waitFor(timeout: 20) { client.remoteTerminalAllowed && client.terminalChannelReady }
        }
        let first = TerminalWorkspace.RemotePeer(session: firstLink, name: "macbook")
        let second = TerminalWorkspace.RemotePeer(session: secondLink, name: "macmini")
        workspace.setRemotePeers([first, second])
        try await connect(firstLink, to: firstHost)
        try await waitFor { workspace.remoteDestinations == [first] }
        XCTAssertFalse(workspace.canCreateOnRemote(first))
        XCTAssertTrue(workspace.openRemote(firstLink, name: first.name))
        try await waitFor { workspace.tabs.compactMap(\.remote?.shell?.id) == firstIDs }
        let firstTabs = workspace.tabs.compactMap(\.remote)
        XCTAssertNil(workspace.remoteNumber(first))
        for tab in firstTabs {
            let shell = try XCTUnwrap(tab.shell)
            XCTAssertEqual(workspace.remoteTitle(tab), "\(shell.number) \(shell.title)")
        }
        workspace.selectTab(localID)
        workspace.selectAdjacentTab(forward: true)
        XCTAssertEqual(workspace.selectedTabID, firstTabs[0].id)
        workspace.selectAdjacentTab(forward: true)
        XCTAssertEqual(firstLink.selectedRemoteTerminalTabID, firstIDs[1])

        try await connect(secondLink, to: secondHost)
        try await waitFor { workspace.remoteDestinations == [first, second] }
        let bar = NSHostingView(rootView: MacWorkspaceBar(
            workspace: workspace, page: .terminal, openHome: {}, openSettings: {},
            openTab: workspace.selectTab, newTab: workspace.openLocal
        ) { EmptyView() })
        bar.frame = NSRect(x: 0, y: 110, width: 600, height: 32)
        window.contentView?.addSubview(bar)
        window.makeKeyAndOrderFront(nil)
        let visibleWindows = Set(NSApp.windows.filter(\.isVisible).map(\.windowNumber))
        func pickerWindow() -> NSWindow? {
            NSApp.windows.first { $0.isVisible && !visibleWindows.contains($0.windowNumber) }
        }
        workspace.showingNewTabDestinations = true
        try await waitFor { pickerWindow()?.contentView?.bounds.height ?? 0 >= 124 }
        let popover = try XCTUnwrap(pickerWindow())
        let picker = try XCTUnwrap(popover.contentView)
        XCTAssertGreaterThanOrEqual(picker.bounds.width, 268)
        func attach(_ view: NSView, name: String) throws {
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let preview = XCTAttachment(data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])),
                                        uniformTypeIdentifier: "public.png")
            preview.name = name
            preview.lifetime = .keepAlways
            add(preview)
        }
        try attach(picker, name: "mac-terminal-tab-destinations")
        // Click the empty space at the end of the second remote row.
        let point = picker.convert(NSPoint(x: picker.bounds.maxX - 36,
                                          y: picker.isFlipped ? picker.bounds.maxY - 38 : picker.bounds.minY + 38), to: nil)
        func mouseEvent(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                             timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: popover.windowNumber, context: nil,
                                             eventNumber: 1, clickCount: 1, pressure: 1))
        }
        NSApp.postEvent(try mouseEvent(.leftMouseUp), atStart: true)
        popover.sendEvent(try mouseEvent(.leftMouseDown))
        try await waitFor { pickerWindow() == nil }
        try await waitFor(timeout: 15) {
            secondWorkspace.localTerminals.count == 2 &&
                workspace.selectedTab?.remote?.shell?.id == secondWorkspace.localTerminals.last?.id
        }
        XCTAssertEqual(workspace.tabs.compactMap(\.remote?.shell?.id),
                       firstIDs + [secondID] + secondWorkspace.localTerminals.dropFirst().map(\.id))
        XCTAssertEqual(workspace.remoteNumber(first), 1)
        XCTAssertEqual(workspace.remoteNumber(second), 2)
        let firstShell = try XCTUnwrap(firstTabs[0].shell)
        XCTAssertEqual(workspace.remoteTitle(firstTabs[0]), "1-\(firstShell.number) \(firstShell.title)")
        let current = try XCTUnwrap(workspace.selectedTab?.remote)
        let currentShell = try XCTUnwrap(current.shell)
        XCTAssertEqual(workspace.remoteTitle(current), "2-\(currentShell.number) \(currentShell.title)")
        bar.layoutSubtreeIfNeeded()
        try attach(bar, name: "mac-workspace-cloud-tabs")

        try await connect(viewer, to: local)
        viewer.openTerminal(columns: 80, rows: 24)
        try await waitFor { viewer.remoteTerminalTabsAvailable }
        XCTAssertEqual(viewer.remoteTerminalTabs.map(\.id), [localID])
        let anotherLocal = try XCTUnwrap(addShell(to: workspace))
        try await waitFor { viewer.remoteTerminalTabs.map(\.id) == [localID, anotherLocal] }
        XCTAssertEqual(workspace.selectedTabID, current.id)

        // Place a local tab and another peer between shells of the first Mac.
        XCTAssertTrue(workspace.moveTab(firstTabs[0].id, relativeTo: anotherLocal, after: true))
        XCTAssertTrue(workspace.moveTab(localID, relativeTo: firstTabs[1].id, after: true))
        XCTAssertEqual(workspace.selectedTabID, current.id)
        let arranged = workspace.tabs.map(\.id)
        let added = try XCTUnwrap(addShell(to: firstWorkspace))
        try await waitFor { workspace.tabs.contains { $0.remote?.shell?.id == added } }
        XCTAssertEqual(workspace.tabs.filter { $0.remote?.shell?.id != added }.map(\.id), arranged)

        workspace.closeTab(current.id)
        XCTAssertEqual(secondWorkspace.localTerminals.count, 2)
        XCTAssertFalse(workspace.tabs.contains(where: { $0.id == current.id }))
        await firstLink.reset()
        try await waitFor { workspace.remoteDestinations == [second] && workspace.openRemotes == [second] }
        XCTAssertEqual(workspace.localTerminals.map(\.id), [localID, anotherLocal])
        let remaining = try XCTUnwrap(workspace.tabs.compactMap(\.remote).first)
        let remainingShell = try XCTUnwrap(remaining.shell)
        XCTAssertNil(workspace.remoteNumber(second))
        XCTAssertEqual(workspace.remoteTitle(remaining), "\(remainingShell.number) \(remainingShell.title)")
        XCTAssertEqual(viewer.remoteTerminalTabs.map(\.id), [localID, anotherLocal])
        for device in sessions { await device.reset() }
    }

    func testThreeWindowsUseIndependentShellsOnOneConnection() async throws {
        let hostKeys = try isolatedIdentity(), viewerKeys = try isolatedIdentity()
        try hostKeys.pair(with: viewerKeys.pairingCode)
        try viewerKeys.pair(with: hostKeys.pairingCode)
        let host = SessionModel(role: .mac, identityProvider: { hostKeys }, cloudPreferences: try isolatedPreferences())
        let viewer = SessionModel(role: .mac, identityProvider: { viewerKeys }, cloudPreferences: try isolatedPreferences())
        host.setReceiverTerminalPermissions(enabled: true, allowsInput: true, for: viewerKeys.fingerprint)
        let hosted = TerminalWorkspace(model: host), otherHostWindow = hosted.makeSibling()
        let first = TerminalWorkspace(model: viewer), second = first.makeSibling(), third = first.makeSibling()
        let context = try shellContext()
        func addShell(_ window: TerminalWorkspace) throws -> UUID {
            try XCTUnwrap(window.createLocalTerminalForPeer(in: context.directory, environment: context.environment))
        }
        let a = try addShell(hosted), b = try addShell(otherHostWindow)
        host.onCreateLocalTerminal = { hosted.createLocalTerminalForPeer(in: context.directory, environment: context.environment) }
        host.onCloseLocalTerminal = hosted.closeHostedTab
        let stun = try LoopbackSTUN()
        let windows = [first, second, third].map { workspace in
            let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 500, height: 280),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let pane = NSHostingView(rootView: TerminalWorkspaceView(workspace: workspace))
            pane.frame = window.contentView?.bounds ?? .zero
            pane.autoresizingMask = [.width, .height]
            window.contentView?.addSubview(pane)
            window.orderBack(nil)
            return window
        }
        defer {
            host.onCloseLocalTerminal = nil
            host.onCreateLocalTerminal = nil
            first.closeAll()
            hosted.closeAll()
            windows.forEach { $0.close() }
            stun.stop()
        }
        for device in [host, viewer] {
            device.stunAddress = stun.url
            windows[0].contentView?.addSubview(device.transport.webView)
        }
        await viewer.createOffer()
        host.inbound = viewer.outbound
        await host.createAnswer()
        viewer.inbound = host.outbound
        await viewer.acceptAnswer()
        try await waitFor(timeout: 20) { viewer.terminalChannelReady && viewer.remoteTerminalInputAllowed }
        let peer = TerminalWorkspace.RemotePeer(session: viewer, name: "Host")
        XCTAssertTrue(first.openRemote(viewer, name: peer.name))
        try await waitFor { first.tabs.compactMap(\.remote?.shell?.id) == [a, b] }
        let tab = try XCTUnwrap(first.tabs.last)
        // Old hosts advertised either one pane or split view. Preserve both limits.
        try await host.transport.sendTerminal(.permission(true, allowsInput: true))
        try await waitFor { viewer.remoteAttachmentLimit == 1 }
        XCTAssertFalse(first.transferTab(tab.id, to: second, at: 0))
        XCTAssertFalse(second.canCreateOnRemote(peer))
        XCTAssertTrue(second.tabs.isEmpty)
        try await host.transport.sendTerminal(.permission(true, allowsInput: true, supportsSplit: true))
        try await waitFor { viewer.remoteAttachmentLimit == 2 }
        XCTAssertTrue(second.openRemote(viewer, name: peer.name))
        XCTAssertEqual(second.selectedTabID, tab.id)
        XCTAssertFalse(third.canCreateOnRemote(peer))
        try await host.transport.sendTerminal(.permission(true, allowsInput: true, supportsSplit: true,
                                                         maximumAttachments: TerminalTabInfo.maximumOpenTabs))
        try await waitFor { third.canCreateOnRemote(peer) }
        XCTAssertTrue(third.createOnRemote(peer))
        try await waitFor { third.selectedTab?.remote?.shell != nil }
        let c = try XCTUnwrap(third.selectedTab?.remote?.shell?.id)
        XCTAssertEqual(Set(viewer.remoteTerminalTabs.map(\.id)), [a, b, c])
        let workspaces = [first, second, third]
        let streams = try workspaces.map { try XCTUnwrap($0.attachment(for: peer)) }
        try await waitFor { streams.allSatisfy { $0.state == .active && $0.display.onInput != nil } }
        XCTAssertEqual(streams.compactMap(\.tabID), [a, b, c])
        let streamIDs = streams.compactMap(\.id)
        XCTAssertEqual(Set(streamIDs).count, 3)
        for (index, stream) in streams.enumerated() {
            stream.display.onInput?(Data("stty -echo; value=window\(index); printf '\\nPTY=%s\\n' \"$value\"\n".utf8))
        }
        for (index, stream) in streams.enumerated() {
            try await waitForScreen(stream.display, "PTY=window\(index)")
            let text = String(decoding: try await stream.display.snapshot(), as: UTF8.self)
            for other in streams.indices where other != index { XCTAssertFalse(text.contains("PTY=window\(other)")) }
        }

        for (index, stream) in streams.enumerated() {
            let columns = 72 + 4 * index, rows = 20 + index
            stream.display.onRemoteResize?(columns, rows, columns, rows)
            stream.display.onInput?(Data("printf 'GRID='; stty size\n".utf8))
            try await waitForScreen(stream.display, "GRID=\(rows) \(columns)")
        }

        // Moving the host's PTY between windows must not detach any incoming stream.
        XCTAssertTrue(otherHostWindow.transferTab(b, to: hosted, at: 0))
        try await waitFor { viewer.remoteTerminalTabs.map(\.id) == [b, a, c] }
        XCTAssertEqual(streams.compactMap(\.id), streamIDs)
        // Move the active viewer to a fourth window without replacing its live stream or renderer.
        let detached = first.makeSibling()
        XCTAssertTrue(second.transferTab(tab.id, to: detached, at: 0))
        XCTAssertTrue(detached.attachment(for: peer) === streams[1])
        XCTAssertTrue(detached.transferTab(tab.id, to: first, at: 1))
        XCTAssertTrue(first.attachment(for: peer) === streams[1])
        first.closeTab(tab.id)
        XCTAssertEqual(first.selectedTab?.remote?.shell?.id, a)
        XCTAssertEqual(Set(hosted.localTerminals.map(\.id)), [a, b, c])
        streams[2].display.onInput?(Data("printf 'AFTER_CLOSE=%s\\n' \"$value\"\n".utf8))
        try await waitForScreen(streams[2].display, "AFTER_CLOSE=window2")
        hosted.closeHostedTab(a)
        try await waitFor { first.tabs.isEmpty && viewer.remoteTerminalTabs.count == 2 }
        XCTAssertEqual(third.selectedTab?.remote?.shell?.id, c)
        XCTAssertEqual(streams[2].id, streamIDs[2])
        await viewer.reset()
        try await waitFor { third.tabs.isEmpty }
        await host.reset()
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

    private enum ViewOnlyBurst { case viewOnlyFromTheStart, inputRevokedWhileStalled }

    private func checkRemoteTerminal(initiatorRole: SessionModel.Role, exerciseOutputBurst: Bool = false, exerciseSplit: Bool = false,
                                     exerciseTabDetails: Bool = false,
                                     viewOnlyBurst: ViewOnlyBurst? = nil) async throws {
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
        var hints: [UUID: TerminalTabDetails] = [:]
        var snapshots = 0
        if exerciseTabDetails {
            let receive = client.transport.onEvent
            client.transport.onEvent = { event in
                receive?(event)
                if case let .terminal(.tabDetails(id, details)) = event { hints[id] = details }
                if case .terminal(.tabs) = event { snapshots += 1 }
            }
            // An unauthorized request must not survive a later grant.
            try await client.transport.sendTerminal(.requestPermission(wantsTabDetails: true))
        }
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
        if exerciseTabDetails {
            mac.setReceiverTerminalInputAllowed(false, for: clientIdentity.fingerprint)
            try await waitFor { client.remoteTerminalAllowed && !client.remoteTerminalInputAllowed }
            let beforeAlert = snapshots
            try await client.transport.sendTerminal(.requestAlertTabs)
            try await waitFor { snapshots > beforeAlert }
            XCTAssertTrue(hints.isEmpty)

            try await client.transport.sendTerminal(.requestPermission(wantsTabDetails: true))
            try await waitFor { hints[local.id] != nil && hints[other.id] != nil }
            other.sendInput(Data("mkdir 'Tab Test' && cd 'Tab Test' && echo updated\n".utf8))
            try await waitFor { hints[other.id]?.folderName == "Tab Test" }
            other.display.append(Data("\u{1b}]2;Review search results\u{7}".utf8))
            try await waitFor { hints[other.id]?.title == "Review search results" }
            other.display.append(Data("\u{1b}]2;Review changes\u{7}".utf8))
            try await waitFor { hints[other.id]?.title == "Review changes" }
            XCTAssertEqual(client.remoteTerminalTabs.map(\.title), ["zsh", "zsh"])
            XCTAssertEqual(client.selectedRemoteTerminalTabID, local.id)

            let title = Data("通知設定".utf8).base64EncodedString()
            other.display.append(Data("\u{1b}]7501;state=blocked:kind=permission:app=codex:title=\(title)\u{7}".utf8))
            try await waitFor {
                hints[other.id]?.title == "通知設定" && client.remoteTerminalTabs.last?.status == .permission
            }
            XCTAssertEqual(client.remoteTerminalTabs.last?.title, "zsh")
            XCTAssertEqual(client.selectedRemoteTerminalTabID, local.id)
            let waitingSince = try XCTUnwrap(other.statusStartedAt)
            XCTAssertEqual(client.remoteTerminalTabs.last?.statusStartedAt, waitingSince)
            let whileWaiting = snapshots
            // Cross two second boundaries. Neither local time nor a progress
            // update in the same state should trigger any more catalogs.
            try await Task.sleep(for: .milliseconds(2100))
            other.display.append(Data("\u{1b}]7501;state=blocked:kind=permission:app=codex:progress=65\u{7}".utf8))
            try await waitFor { hints[other.id]?.title == "Review changes" }
            XCTAssertEqual(other.statusStartedAt, waitingSince)
            XCTAssertEqual(snapshots, whileWaiting)
            try await client.transport.sendTerminal(.requestAlertTabs)
            try await waitFor { snapshots > whileWaiting }
            XCTAssertEqual(client.remoteTerminalTabs.last?.statusStartedAt, waitingSince)

            other.display.append(Data("\u{1b}]7501;state=working:app=codex\u{7}".utf8))
            try await waitFor { client.remoteTerminalTabs.last?.status == .working }
            let workingSince = try XCTUnwrap(client.remoteTerminalTabs.last?.statusStartedAt)
            XCTAssertEqual(workingSince, other.statusStartedAt)
            XCTAssertGreaterThan(workingSince, waitingSince)
            other.display.append(Data("\u{1b}]7501;state=done:app=codex\u{7}".utf8))
            try await waitFor { client.remoteTerminalTabs.last?.status == .done }
            let finished = try XCTUnwrap(client.remoteTerminalTabs.last)
            let result = try XCTUnwrap(finished.completion)
            let beforeViewing = snapshots
            other.markCompletionViewed(startedAt: try XCTUnwrap(result.startedAt))
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertTrue(other.completionViewed)
            XCTAssertFalse(client.viewedTerminalCompletions.contains(finished))
            XCTAssertEqual(snapshots, beforeViewing)
            client.viewedTerminalCompletions.markViewed(result)
            try await client.transport.sendTerminal(.requestAlertTabs)
            try await waitFor { snapshots > beforeViewing }
            XCTAssertTrue(client.viewedTerminalCompletions.contains(try XCTUnwrap(client.remoteTerminalTabs.last)))
            other.display.append(Data("\u{1b}]7501;state=clear\u{7}".utf8))
            try await waitFor { hints[other.id]?.title == "Review changes" && client.remoteTerminalTabs.last?.status == nil }
            XCTAssertNil(client.remoteTerminalTabs.last?.statusStartedAt)
            XCTAssertFalse(client.viewedTerminalCompletions.contains(finished))

            let beforeStop = snapshots
            try await client.transport.sendTerminal(.requestPermission(wantsTabDetails: false))
            try await client.transport.sendTerminal(.requestAlertTabs)
            try await waitFor { snapshots > beforeStop }
            other.display.append(Data("\u{1b}]2;After leaving\u{7}".utf8))
            try await waitFor { other.sidebarTitle == "After leaving" }
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(hints[other.id]?.title, "Review changes")

            try await client.transport.sendTerminal(.requestPermission(wantsTabDetails: true))
            try await waitFor { hints[other.id]?.title == "After leaving" }
            mac.setReceiverTerminalEnabled(false, for: clientIdentity.fingerprint)
            try await waitFor { !client.remoteTerminalAllowed && client.remoteTerminalTabs.isEmpty }
            hints.removeAll()
            other.display.append(Data("\u{1b}]2;After revocation\u{7}".utf8))
            try await waitFor { other.sidebarTitle == "After revocation" }
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertTrue(hints.isEmpty)
            await client.reset()
            await mac.reset()
            return
        }
        if exerciseSplit {
            try await checkSplitDelivery(client: client, mac: mac, other: other, person: person)
            await client.reset()
            await mac.reset()
            return
        }
        if exerciseOutputBurst {
            try await checkOutputBurst(client: client, local: local, attachment: try XCTUnwrap(currentAttachment))
            await client.reset()
            await mac.reset()
            return
        }
        if let viewOnlyBurst {
            try await checkViewOnlyBurst(viewOnlyBurst, client: client, mac: mac, local: local,
                                         attachment: try XCTUnwrap(currentAttachment))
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

    /// Hold all ACKs from the second viewer pane as if its renderer were stalled.
    private func checkSplitDelivery(client: SessionModel, mac: SessionModel, other: LocalTerminalSession, person: UUID) async throws {
        let right = UUID()
        let receiver = client.transport.onEvent
        var rightBytes = Data()
        var closed = Set<UUID>()
        var opened = Set<UUID>()
        client.transport.onEvent = { event in
            receiver?(event)
            switch event {
            case let .terminal(.output(id, bytes)) where id == right: rightBytes.append(bytes)
            case let .terminal(.ended(id, _)): closed.insert(id)
            case let .terminal(.opened(id)): opened.insert(id)
            default: break
            }
        }
        defer { client.transport.onEvent = receiver }

        try await client.transport.sendTerminal(.openTab(id: right, tabID: other.id, columns: 72, rows: 24,
                                                        supportsSharedSize: true, supportsOutputFlow: true))
        try await waitFor { opened.contains(right) && String(decoding: rightBytes, as: UTF8.self).contains("OTHER=second") }
        try await client.transport.sendTerminal(.input(id: right, bytes: Data("printf 'RIGHT=%s\\n' \"$shared\"\n".utf8)))
        try await waitFor { String(decoding: rightBytes, as: UTF8.self).contains("RIGHT=second") }
        try await client.transport.sendTerminal(.takeSizeControl(id: right, columns: 77, rows: 21))
        try await client.transport.sendTerminal(.resize(id: right, columns: 89, rows: 27))
        try await client.transport.sendTerminal(.input(id: right, bytes: Data("printf 'RIGHT_GRID='; stty size\n".utf8)))
        try await waitFor { String(decoding: rightBytes, as: UTF8.self).contains("RIGHT_GRID=27 89") }

        mac.setReceiverTerminalInputAllowed(false, for: try XCTUnwrap(mac.peerFingerprint))
        try await waitFor { !client.remoteTerminalInputAllowed }
        try await client.transport.sendTerminal(.input(id: right, bytes: Data("shared=unexpected\n".utf8)))
        let duplicate = UUID()
        try await client.transport.sendTerminal(.openTab(id: duplicate, tabID: other.id, columns: 72, rows: 24))
        try await waitFor { closed.contains(duplicate) }
        mac.setReceiverTerminalInputAllowed(true, for: try XCTUnwrap(mac.peerFingerprint))
        try await waitFor { client.remoteTerminalInputAllowed }
        try await client.transport.sendTerminal(.input(id: right, bytes: Data("printf 'AFTER_READONLY=%s\\n' \"$shared\"\n".utf8)))
        try await waitFor { String(decoding: rightBytes, as: UTF8.self).contains("AFTER_READONLY=second") }

        // Generate more than one receive window. The left terminal must still accept and echo input.
        other.sendInput(Data("head -c 300000 /dev/zero | base64; echo\n".utf8))
        try await waitFor(timeout: 12) { rightBytes.count > TerminalFrame.outputWindow - TerminalFrame.maxChunk }
        client.sendTerminalInput(Data("printf 'LEFT=%s\\n' \"$shared\"\n".utf8))
        try await waitForScreen(client.terminalDisplay, "LEFT=before")
        XCTAssertFalse(String(decoding: rightBytes, as: UTF8.self).contains("LEFT=before"))
        try await client.transport.sendTerminal(.close(id: right))
        client.sendTerminalInput(Data("printf 'AFTER_CLOSE=%s\\n' \"$shared\"\n".utf8))
        try await waitForScreen(client.terminalDisplay, "AFTER_CLOSE=before")
        XCTAssertTrue(mac.remoteTerminalAttached)
        XCTAssertEqual(other.state, .active)

        let rejoined = UUID()
        try await client.transport.sendTerminal(.openTab(id: rejoined, tabID: other.id, columns: 72, rows: 24,
                                                        supportsSharedSize: true, supportsOutputFlow: true))
        try await waitFor { opened.contains(rejoined) }
        mac.setTerminalAllowed(false, for: person)
        try await waitFor { closed.contains(rejoined) && !mac.remoteTerminalAttached && !client.remoteTerminalAllowed }
        XCTAssertEqual(other.state, .active)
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
        let resumeRendering = try await holdRendering(of: client.terminalDisplay)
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

        try await resumeRendering()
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

    /// A device that may only watch must not be able to hold the Mac's shell by falling behind.
    private func checkViewOnlyBurst(_ burst: ViewOnlyBurst, client: SessionModel, mac: SessionModel,
                                    local: LocalTerminalSession, attachment: UUID) async throws {
        let peer = try XCTUnwrap(mac.peerFingerprint)
        try await waitForScreen(client.terminalDisplay, "LOCAL=before")
        if burst == .viewOnlyFromTheStart {
            mac.setReceiverTerminalInputAllowed(false, for: peer)
            try await waitFor { !client.remoteTerminalInputAllowed }
        }
        let resumeRendering = try await holdRendering(of: client.terminalDisplay)
        var received = 0
        var endReason: String?
        let receive = client.transport.onEvent
        client.transport.onEvent = { event in
            switch event {
            case let .terminal(.output(id, chunk)) where id == attachment: received += chunk.count
            case let .terminal(.ended(id, reason)) where id == attachment: endReason = reason
            default: break
            }
            receive?(event)
        }
        defer { client.transport.onEvent = receive }

        // The end marker is split in the command, so only awk's output contains it.
        let command = #"/usr/bin/awk 'BEGIN { for (i=1; i<=65000; i++) printf "JIKA-FLOOD-%07d-abcdefghijklmnop\n", i; print "JIKA-VIEW" "-DONE" }'"#
        local.sendInput(Data((command + "\n").utf8))
        if burst == .inputRevokedWhileStalled {
            // While the device may type, the shell waits for it instead of dropping it.
            try await waitFor(timeout: 10) { received >= TerminalFrame.outputWindow - TerminalFrame.maxChunk }
            try await Task.sleep(for: .seconds(1))
            XCTAssertNil(endReason)
            XCTAssertEqual(client.terminalState, .active)
            let held = String(decoding: try await local.display.snapshot(), as: UTF8.self)
            XCTAssertFalse(held.contains("JIKA-VIEW-DONE"))
            mac.setReceiverTerminalInputAllowed(false, for: peer)
        }

        try await waitFor(timeout: 30) { endReason != nil }
        XCTAssertEqual(endReason, "screen.sharing.backpressure")
        XCTAssertLessThanOrEqual(received, TerminalFrame.outputWindow)
        try await waitFor { client.terminalState == .closed(TerminalFrame.localizedEndReason("screen.sharing.backpressure")) }
        XCTAssertFalse(mac.remoteTerminalAttached)
        try await waitForScreen(local.display, "JIKA-VIEW-DONE", timeout: 30)
        let finished = String(decoding: try await local.display.snapshot(), as: UTF8.self)
        XCTAssertTrue(finished.contains("JIKA-FLOOD-0065000-"))
        XCTAssertNil(local.display.renderError)
        XCTAssertEqual(local.state, .active)
        local.sendInput(Data("printf '%s%s\\n' STILL RESPONDING\n".utf8))
        try await waitForScreen(local.display, "STILLRESPONDING")

        // Nothing reopens the tab for the device. Selecting it again attaches a new stream.
        try await resumeRendering()
        XCTAssertFalse(client.remoteTerminalInputAllowed)
        client.selectRemoteTerminalTab(local.id)
        try await waitFor(timeout: 12) { client.terminalState == .active && mac.remoteTerminalAttached }
        try await waitForScreen(client.terminalDisplay, "STILLRESPONDING")
    }

    /// Holds the viewer's next write, as a device whose renderer has stalled would. Returns the way to let it go.
    private func holdRendering(of display: TerminalDisplay) async throws -> () async throws -> Void {
        let renderer = try XCTUnwrap(display.desktopWebView)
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
        return { _ = try await renderer.evaluateJavaScript("window.resumeBurstRendering(); true") }
    }

    private func waitForScreen(_ display: TerminalDisplay, _ marker: String, timeout: Int = 8) async throws {
        let deadline = ContinuousClock.now + .seconds(timeout)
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
