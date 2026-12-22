#if os(iOS)
import SwiftUI
import Vision
import XCTest
@testable import JIKA

@MainActor
final class PhoneViewerMenuTests: XCTestCase {
    func testUnpairedPhoneSettingsShowTheCompleteLocalFingerprint() async throws {
        let suite = "JIKA.PhoneSettingsFingerprint." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let identity = try PairingIdentity(keyMaterial: Data(repeating: 0, count: 64), defaults: defaults, now: Date.init)
        let model = SessionModel(role: .phone, identityProvider: { identity }, cloudPreferences: defaults)
        XCTAssertTrue(model.registeredPeerFingerprints.isEmpty)
        let connections = OutgoingConnections(setup: model, localDiscovery: nil)
        // The fingerprint moved from the settings root to the Connections page.
        let settings = NavigationStack { PhoneSettings(connections: connections).connectionSettings }
            .environmentObject(PhoneAppLock(defaults: defaults))
            .defaultAppStorage(defaults)
        let rows = try await renderedRows(settings, height: 560, named: "Unpaired phone settings")
        let text = rows.joined().filter { !$0.isWhitespace }
        XCTAssertTrue(text.contains(identity.fingerprint), rows.description)
    }

    func testConnectionMethodsSayWhatTheyAreForAndFoldTheWiFiList() async throws {
        let suite = "JIKA.PhoneRouteSettings." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let identity = try PairingIdentity(keyMaterial: Data(repeating: 0, count: 64), defaults: defaults, now: Date.init)
        let model = SessionModel(role: .phone, identityProvider: { identity }, cloudPreferences: defaults)
        func letters(_ rows: [String]) -> String { rows.joined().lowercased().filter(\.isLetter) }

        let connections = OutgoingConnections(setup: model, localDiscovery: nil)
        let methods = NavigationStack { PhoneSettings(connections: connections).connectionSettings }
            .environmentObject(PhoneAppLock(defaults: defaults))
            .tint(JIKAStyle.accentText)
            .defaultAppStorage(defaults)
        for exchangeEnabled in [true, false] {
            ConnectionRoute.signaling.setEnabled(exchangeEnabled, in: defaults)
            let methodRows = try await renderedRows(methods, height: exchangeEnabled ? 1430 : 1100,
                named: exchangeEnabled ? "Connection methods" : "Connection methods without exchange", width: 390)
            let text = letters(methodRows)
            for phrase in ["icloud", "pushnotifications", "exchangeserver", "guestconnection",
                           "appleaccount", "apns", "connectiontest"] {
                XCTAssertTrue(text.contains(phrase), methodRows.description)
            }
            XCTAssertEqual(text.contains("customexchangeserver"), exchangeEnabled, methodRows.description)
            XCTAssertFalse(text.contains("scanorpasteaninvitation"), methodRows.description)
            XCTAssertFalse(text.contains("preferredmethod"), methodRows.description)
        }

        let direct = Form { LANConnectionSettings { EmptyView() } }
        let directRows = try await renderedRows(direct, height: 420, named: "Direct connection on Wi-Fi")
        XCTAssertTrue(letters(directRows).contains("connectdirectlyonthesamewifi"), directRows.description)
        // The list follows the app-wide switch, which this test leaves as it found it.
        XCTAssertEqual(letters(directRows).contains("addwifi"), LANConnectionMonitor.shared.rules.isEnabled,
                       directRows.description)
        if !LANConnectionMonitor.shared.rules.isEnabled {
            XCTAssertFalse(letters(directRows).contains("ssid"), directRows.description)
        }
    }

    func testConnectButtonsKeepOneTrailingEdgeAcrossDifferentRoutes() async throws {
        let suite = "JIKA.PhoneRouteAlignment." + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        for route in ConnectionRoute.allCases { route.setEnabled(route == .lan || route == .apns, in: prefs) }
        func device(_ byte: UInt8) throws -> PairingIdentity {
            try PairingIdentity(keyMaterial: Data(repeating: byte, count: 64), defaults: prefs, now: Date.init)
        }
        let phone = try device(2), pushMac = try device(3), lanMac = try device(4)
        for (mac, name) in [(pushMac, "Home MacBook"), (lanMac, "Studio Mac Pro")] {
            try phone.pair(with: mac.pairingCode, handshakeDirection: .outgoing)
            prefs.set(name, forKey: "cloudConnection.v1.phone.deviceName." + mac.fingerprint)
        }
        let routes = TestPushRoutes()
        let model = SessionModel(role: .phone, identityProvider: { phone }, cloudStore: TestCloudMailbox(),
                                 cloudPreferences: prefs, pushRouteStore: routes)
        model.updatePushDeviceToken(Data(repeating: 5, count: 32))
        let setup = APNSGateway.ConnectedSetup(offer: UUID(), challenge: UUID(), request: UUID())
        let sealed = try setup.seal(by: pushMac, to: phone.pairingCode,
                                    local: (String(repeating: "06", count: 32), "sandbox", APNSGateway.macTopic),
                                    repliesOnly: false)
        try routes.save(setup.open(sealed, by: phone, from: pushMac.pairingCode,
                                   local: XCTUnwrap(model.registrationPushDestination), hosting: false))
        let connections = OutgoingConnections(setup: model, localDiscovery: .init(availableRoutes: { [] },
            connect: { _, _ in XCTFail("No network request while displaying the rows"); return false }))
        XCTAssertEqual(model.routeState(.apns, for: pushMac.fingerprint), .configured)
        XCTAssertEqual(model.routeState(.apns, for: lanMac.fingerprint), .notSetUp)
        let home = PhoneDeviceHome(connections: connections, guests: OutgoingGuests(preferences: prefs),
                                   addMac: { _ in }, openGuestExchange: { _ in }, showPeer: { _, _ in }, showGuest: { _, _ in })
            .defaultAppStorage(prefs)
        let language = Bundle.main.preferredLocalizations.first ?? "en"
        for (width, size) in [(320, DynamicTypeSize.large), (375, .large), (384, .large),
                              (430, .large), (384, .accessibility1)] {
            let title = "Mixed routes \(width)" + (size.isAccessibilitySize ? " large text" : "")
            let shot = try await capture(home, height: size.isAccessibilitySize ? 920 : 520, named: title,
                                         language: language, width: CGFloat(width), typeSize: size)
            let buttons = try primaryButtonFrames(shot)
            XCTAssertEqual(buttons.count, 2, "\(title): \(buttons)")
            if buttons.count == 2 {
                XCTAssertEqual(buttons[0].maxX, buttons[1].maxX, accuracy: 1, title)
                XCTAssertGreaterThan(buttons[0].maxX, CGFloat(width) - 100, title)
                if width >= 375 && !size.isAccessibilitySize {
                    XCTAssertLessThan(buttons[1].midY - buttons[0].midY, 100, title)
                }
            }
        }
    }

    func testRegistrationCodePanelsUseTheSameLayout() async throws {
        let deadline = Date().addingTimeInterval(290)
        let endpoint = try XCTUnwrap(URL(string: "wss://example.org/exchange"))
        func sheet(exchange: Bool, approved: Bool = false) -> some View {
            PhoneQRExchangeSheet(title: L("device.add.mac"), onClose: {}) {
                RegistrationFingerprintPanel(code: "4826 3597 6842 7236 4985 2476",
                    localFingerprint: String(repeating: "1A", count: 16),
                    peerFingerprint: String(repeating: "2B", count: 16),
                    hosting: false, deadline: deadline, approved: approved,
                    exchange: exchange ? .init(endpoint: endpoint, setsUpPush: true) : nil,
                    confirm: { XCTFail("Unexpected approval") }, cancel: {})
                    .foregroundStyle(JIKAStyle.ink)
            }
            .padding(.top, 12)
            .background(JIKAStyle.canvas)
            .tint(JIKAStyle.accent)
        }
        let language = Bundle.main.preferredLocalizations.first ?? "en"
        let legacy = try await capture(sheet(exchange: false), height: 750, named: "Legacy registration",
                                       language: language, width: 384)
        let server = try await capture(sheet(exchange: true), height: 750, named: "Exchange registration",
                                       language: language, width: 384)
        let actions = try primaryButtonFrames(server)
        XCTAssertEqual(actions.count, 1)
        XCTAssertEqual(actions, try primaryButtonFrames(legacy))
        XCTAssertGreaterThan(try XCTUnwrap(actions.first).width, 320)
        let waiting = try await capture(sheet(exchange: true, approved: true), height: 750, named: "Exchange waiting",
                                        language: language, width: 384)
        XCTAssertTrue(try primaryButtonFrames(waiting).isEmpty)
    }

    // Read solid accent-filled buttons at point resolution, ignoring text, dots and small icons.
    private func primaryButtonFrames(_ image: UIImage) throws -> [CGRect] {
        let cg = try XCTUnwrap(image.cgImage)
        let (width, height) = (Int(image.size.width), Int(image.size.height))
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        try pixels.withUnsafeMutableBytes { data in
            let context = try XCTUnwrap(CGContext(data: data.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        var frames = [CGRect](), frame = CGRect.null
        for y in 0..<height {
            var count = 0, first = width, last = 0
            for x in 0..<width {
                let i = (y * width + x) * 4
                if pixels[i + 1] > 185 && pixels[i] < 160 && pixels[i + 2] < 170 {
                    count += 1
                    first = min(first, x)
                    last = x
                }
            }
            if count > 16 {
                frame = frame.union(CGRect(x: first, y: y, width: last - first + 1, height: 1))
            } else if !frame.isNull {
                if frame.height > 20 { frames.append(frame) }
                frame = .null
            }
        }
        return frames
    }

    func testRegisteredMacKeepsItsConnectButtonAndExplainsUnconfiguredPush() async throws {
        let name = "JIKA.PhonePairedRoutes." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        for route in ConnectionRoute.allCases { route.setEnabled(route == .apns || route == .lan, in: defaults) }
        var rules = LANConnectionRules.load(from: defaults)
        XCTAssertTrue(rules.addSSID("Example"))
        rules.save(in: defaults)
        let phone = try PairingIdentity(keyMaterial: Data(repeating: 5, count: 64), defaults: defaults, now: Date.init)
        let host = try PairingIdentity(keyMaterial: Data(repeating: 6, count: 64), defaults: defaults, now: Date.init)
        try phone.pair(with: host.pairingCode, handshakeDirection: .outgoing)
        defaults.set("Studio Mac", forKey: "cloudConnection.v1.phone.deviceName." + host.fingerprint)
        let model = SessionModel(role: .phone, identityProvider: { phone }, cloudStore: TestCloudMailbox(),
                                 cloudPreferences: defaults, pushRouteStore: TestPushRoutes())
        let discovery = OutgoingConnections.LocalDiscovery(availableRoutes: { [] }, connect: { _, _ in
            XCTFail("Rendering the list must not browse the network")
            return false
        })
        let connections = OutgoingConnections(setup: model, localDiscovery: discovery)
        let home = NavigationStack {
            PhoneDeviceHome(connections: connections, guests: OutgoingGuests(preferences: defaults),
                            addMac: { _ in }, openGuestExchange: { _ in }, showPeer: { _, _ in }, showGuest: { _, _ in })
        }.defaultAppStorage(defaults)
        let rows = try await renderedRows(home, height: 580, named: "Paired phone LAN recheck")
        XCTAssertTrue(rows.joined().lowercased().filter(\.isLetter).contains("studiomac"), rows.description)
        XCTAssertTrue(rows.contains { $0.trimmingCharacters(in: .whitespaces).lowercased() == "connect" }, rows.description)
        XCTAssertFalse(rows.joined().lowercased().contains("offline"))
        XCTAssertTrue(connections.canConnect(to: host.fingerprint))
        let details = NavigationStack {
            PhoneRegisteredDeviceSettings(connections: connections, name: "Studio Mac", fingerprint: host.fingerprint)
        }.defaultAppStorage(defaults)
        let settings = try await renderedRows(details, height: 780, named: "Paired phone connection methods")
        let words = settings.joined().lowercased().filter(\.isLetter)
        for expected in ["exchangeserver", "pushnotifications", "icloud", "localnetwork"] {
            XCTAssertTrue(words.contains(expected), settings.description)
        }
        XCTAssertTrue(words.contains("automatically"), settings.description)

        ConnectionRoute.apns.setEnabled(false, in: defaults)
        ConnectionRoute.lan.setEnabled(false, in: defaults)
        let disabled = try await renderedRows(home, height: 580, named: "Paired phone all methods off")
        XCTAssertTrue(disabled.joined().lowercased().filter(\.isLetter).contains("studiomac"), disabled.description)
        XCTAssertFalse(disabled.joined().lowercased().contains("offline"))
        XCTAssertFalse(disabled.contains { $0.trimmingCharacters(in: .whitespaces).lowercased() == "connect" }, disabled.description)
        XCTAssertEqual(connections.targets.filter(\.registered).map(\.id), [host.fingerprint])
        XCTAssertFalse(connections.canConnect(to: host.fingerprint))
        ConnectionRoute.lan.setEnabled(true, in: defaults)
        XCTAssertTrue(connections.canConnect(to: host.fingerprint))
    }

    func testUnpairedPhoneCanSelectAHandshakeServerWithAppleRoutesOff() async throws {
        let name = "JIKA.PhoneHandshakeSettings." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        for route in ConnectionRoute.allCases { route.setEnabled(route == .signaling, in: defaults) }
        let phone = try PairingIdentity(keyMaterial: Data(repeating: 3, count: 64), defaults: defaults, now: Date.init)
        let model = SessionModel(role: .phone, identityProvider: { phone }, cloudStore: TestCloudMailbox(),
                                 cloudPreferences: defaults, pushRouteStore: TestPushRoutes())
        try model.selectExchangeServer(.custom)
        XCTAssertTrue(model.canRegisterByHandshake)
        XCTAssertFalse(model.canSetUpPush)
        let view = Form { SignalingSettings(model: model) }.defaultAppStorage(defaults)
        let rows = try await renderedRows(view, height: 600, named: "First pairing on phone")
        let labels = rows.joined().lowercased().filter(\.isLetter)
        XCTAssertTrue(labels.contains("jikaexchangeserver"), rows.description)
        XCTAssertTrue(labels.contains("customexchangeserver"), rows.description)
        XCTAssertTrue(labels.contains("serverurl"), rows.description)
        XCTAssertTrue(labels.contains("saveurl"), rows.description)
        XCTAssertFalse(labels.contains("scanorpasteaninvitation"), rows.description)
        try model.saveCustomExchangeServer(SignalingServer.endpoint("home.example.org"))
        let configured = try await renderedRows(view, height: 600, named: "Saved custom URL on phone")
        XCTAssertTrue(configured.joined().lowercased().filter(\.isLetter).contains("homeexampleorg"), configured.description)
        let home = PhoneDeviceHome(connections: OutgoingConnections(setup: model, localDiscovery: nil),
                                   guests: OutgoingGuests(preferences: defaults), addMac: { _ in },
                                   openGuestExchange: { _ in }, showPeer: { _, _ in }, showGuest: { _, _ in })
            .defaultAppStorage(defaults)
        let homeRows = try await renderedRows(home, height: 850, named: "First pairing from Home")
        let actions = homeRows.joined().lowercased().filter(\.isLetter)
        XCTAssertTrue(actions.contains("scanqrcode"), homeRows.description)
        XCTAssertTrue(actions.contains("enterinvitationcode"), homeRows.description)
        let sheet = PhonePushRegistration(model: model, initialMethod: .code).defaultAppStorage(defaults)
        let join = try await renderedRows(sheet, height: 620, named: "Join private Mac on phone")
        let text = join.joined().lowercased().filter(\.isLetter)
        XCTAssertTrue(text.contains("homeexampleorg"), join.description)
        XCTAssertTrue(text.contains("scan"), join.description)
        XCTAssertTrue(phone.registeredPeerFingerprints.isEmpty)
        XCTAssertNil(model.handshakeRegistration)
    }

    func testSignalingSettingsShowSavedServerAndAddAction() async throws {
        let name = "JIKA.PhoneServerSettings." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        XCTAssertTrue(ConnectionRoute.signaling.isEnabled(in: defaults))
        let phone = try PairingIdentity(keyMaterial: Data(repeating: 1, count: 64), defaults: defaults, now: Date.init)
        let mac = try PairingIdentity(keyMaterial: Data(repeating: 2, count: 64), defaults: defaults, now: Date.init)
        try phone.pair(with: mac.pairingCode)
        let model = SessionModel(role: .phone, identityProvider: { phone }, cloudStore: TestCloudMailbox(),
                                 cloudPreferences: defaults, pushRouteStore: TestPushRoutes())
        XCTAssertTrue(model.signalBook.usesOfficial)
        let privacy = Form { SignalingSettings(model: model, showsPrivacy: true) }.defaultAppStorage(defaults)
        let details = try await renderedRows(privacy, height: 920, named: "Exchange privacy on phone")
        let text = details.joined().lowercased().filter(\.isLetter)
        XCTAssertTrue(text.contains("jikaexchangeserver"), details.description)
        XCTAssertTrue(text.contains("cloudflare"), details.description)
        XCTAssertTrue(text.contains("privacypolicy"), details.description)
        let card = try SignalingCard(identity: mac, endpoint: SignalingServer.endpoint("signal.example.org"), key: .init())
        try model.saveCustomExchangeServer(card.endpoint)
        try model.saveSignalDestination(code: card.encode(by: mac))
        model.personalDevices = [PersonalDevice(id: mac.fingerprint, name: "Studio Mac", kind: .mac)]
        let saved = Form { SignalingSettings(model: model) }.defaultAppStorage(defaults)
        let rows = try await renderedRows(saved, height: 820, named: "Exchange server on phone")
        let labels = rows.joined().lowercased().filter(\.isLetter)
        XCTAssertTrue(labels.contains("studiomac"), rows.description)
        XCTAssertTrue(labels.contains("exampleorg"), rows.description)
        XCTAssertTrue(labels.contains("addamac"), rows.description)
    }

    func testDirectStatusNamesTheWiFiThatQualifies() {
        var rules = LANConnectionRules()
        rules.isEnabled = true
        rules.addSSID("home-5G")
        XCTAssertEqual(LANDirectStatus(allowed: true, currentSSIDs: ["home-5G"], rules: rules), .wifi("home-5G"))
        XCTAssertEqual(LANDirectStatus(allowed: false, currentSSIDs: ["cafe"], rules: rules), .unlistedWiFi("cafe"))
        XCTAssertEqual(LANDirectStatus(allowed: false, currentSSIDs: [], rules: rules), .unavailable)
        XCTAssertTrue(LANDirectStatus.wifi("home-5G").qualifies)
        XCTAssertFalse(LANDirectStatus.unlistedWiFi("cafe").qualifies)
    }

    func testScreenSharingSettingsSplitQualityAndControlWithoutRepeatingThePageTitle() async throws {
        let suite = "JIKA.ScreenSettingsPage." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let page = Form { ScreenQualitySettings() }.defaultAppStorage(defaults)
        let rows = try await renderedRows(page, height: 560, named: "Screen sharing settings page")
        try assertOrder(["Quality", "Minimum frame rate", "Control", "Cursor", "swipes"], in: rows)
        let text = rows.joined().lowercased().filter(\.isLetter)
        XCTAssertFalse(text.contains("screensharing"), rows.description)
        for phrase in ["sharpertext", "smoothermotion", "maccursor"] {
            XCTAssertTrue(text.contains(phrase), rows.description)
        }
        XCTAssertFalse(text.contains("usethemaccursor"), rows.description)
    }

    func testTerminalMenuShowsSettingsConnectionDetailsAndReturn() async throws {
        let model = SessionModel(role: .phone)
        let terminal = TerminalPage(model: model, peerName: "hideden-macbook")
        let rows = try await renderedRows(terminal.menu, height: 270, named: "Terminal menu")
        try assertOrder(["Terminal", "Terminal settings", "Connected to", "Round-trip time",
                         "Back to connection"], in: rows)
        XCTAssertFalse(rows.contains { $0.localizedCaseInsensitiveContains("Dictation") }, rows.description)
        XCTAssertTrue(rows.contains { $0.contains("hideden-macbook") }, rows.description)
        XCTAssertFalse(rows.contains { $0.localizedCaseInsensitiveContains("Open Screen Sharing") })
        XCTAssertFalse(rows.contains { $0.localizedCaseInsensitiveContains("Paste History") }, rows.description)
    }

    func testTerminalAndScreenKeepCustomKeyboardSettingsWithoutKeyboardOnTap() async throws {
        let suite = "jika.test.keyboard-on-tap." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let terminal = CustomKeyboardSettings(scope: .terminal, session: KeyboardLayoutSession(.terminal)).defaultAppStorage(defaults)
        let terminalRows = try await renderedRows(terminal, height: 440, named: "Terminal keyboard settings")
        let screen = CustomKeyboardSettings(scope: .screen, session: KeyboardLayoutSession(.screen)).defaultAppStorage(defaults)
        let screenRows = try await renderedRows(screen, height: 440, named: "Screen sharing keyboard settings")
        for (rows, layout) in [(terminalRows, "Terminal Standard"), (screenRows, "Screen Sharing Standard")] {
            let text = rows.joined(separator: " ")
            XCTAssertFalse(rows.contains { $0.localizedCaseInsensitiveContains("Keyboard on tap") }, rows.description)
            XCTAssertTrue(rows.contains { $0.localizedCaseInsensitiveContains("JIKA Keyboard") }, rows.description)
            // The row names the layout in use, and the note says a choice here lasts only for this connection.
            XCTAssertTrue(text.localizedCaseInsensitiveContains(layout), rows.description)
            XCTAssertTrue(text.localizedCaseInsensitiveContains("only for this connection"), rows.description)
        }
    }

    func testKeyboardLayoutDownloadLinkIsShownBeforeAndAfterImport() async throws {
        let suite = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let library = KeyboardLayoutLibrary(directory: directory, preferences: defaults)
        let view = NavigationStack { KeyboardLayoutLibraryView(library: library) }
        let empty = try await renderedRows(view, height: 560, named: "Empty keyboard layout library")

        let url = try XCTUnwrap(Bundle(for: type(of: self)).url(forResource: "jika-standard-terminal.jikakey", withExtension: "json"))
        try await library.importFile(at: url)
        let populated = try await renderedRows(view, height: 560, named: "Populated keyboard layout library")

        for rows in [empty, populated] {
            let text = rows.joined().lowercased().filter(\.isLetter)
            XCTAssertTrue(text.contains("importalayout"), rows.description)
            XCTAssertTrue(text.contains("browseofficiallayouts"), rows.description)
        }
    }

    func testThreeFingerSwitchShowsSendMethodOnlyWhenEnabled() async throws {
        let suite = "JIKA.SwipeSettingsMenu." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for enabled in [false, true] {
            defaults.set(enabled, forKey: ThreeFingerSwipePreferences.enabledKey)
            let settings = ScreenViewerSettings(receivedSize: nil, directSwipeFingerCounts: [3])
                .defaultAppStorage(defaults)
            // The slider's two end labels add a line to this panel.
            let rows = try await renderedRows(settings, height: 440, named: "Three-finger swipes \(enabled)")
            let text = rows.joined().lowercased().filter(\.isLetter)
            XCTAssertTrue(text.contains("usethreefingerswipes"), rows.description)
            XCTAssertEqual(text.contains("sendas"), enabled, rows.description)
            XCTAssertEqual(text.contains("keyboard") && text.contains("shortcuts"), enabled, rows.description)
            XCTAssertFalse(text.contains("fourfinger"), rows.description)
        }
    }

    func testViewOnlyScreenMenuCanToggleAudioAndShowsSettingsMetricsAndReturn() async throws {
        let session = SessionModel(role: .phone)
        let viewer = GuestConnectionModel(registeredSession: session, id: UUID(), isHost: false,
                                          preference: ScreenVideoPreference(), qualityPreferences: .standard, onEnd: {})
        defer { viewer.stop() }
        XCTAssertFalse(viewer.canSendRemoteControl)
        let screen = ScreenFloatingMenu(page: .constant(.main), screen: viewer,
                                        receivedSize: nil, onReturn: {})
        let rows = try await renderedRows(screen.menu, height: 394, named: "Screen sharing menu") { view in
            let switches = self.switches(in: view).sorted {
                $0.convert($0.bounds, to: view).midY < $1.convert($1.bounds, to: view).midY
            }
            XCTAssertEqual(switches.count, 2)
            let control = try XCTUnwrap(switches.first)
            let mic = try XCTUnwrap(switches.last)
            XCTAssertTrue(control.isEnabled)
            XCTAssertFalse(control.isOn)
            XCTAssertFalse(viewer.screenAudioEnabled)
            for enabled in [true, false] {
                control.setOn(enabled, animated: false)
                control.sendActions(for: .valueChanged)
                XCTAssertEqual(viewer.screenAudioEnabled, enabled)
                XCTAssertEqual(viewer.microphone.state, .off)
            }
            XCTAssertTrue(mic.isEnabled)
            XCTAssertFalse(mic.isOn)
            // A request can be cancelled before any host accepts or iOS starts recording.
            mic.setOn(true, animated: false)
            mic.sendActions(for: .valueChanged)
            XCTAssertEqual(viewer.microphone.state, .requesting)
            XCTAssertFalse(viewer.screenAudioEnabled)
            mic.setOn(false, animated: false)
            mic.sendActions(for: .valueChanged)
            XCTAssertEqual(viewer.microphone.state, .off)
        }
        // The four stream metrics share one unlabelled monospaced line.
        // The microphone label can wrap onto two OCR lines at phone widths.
        XCTAssertTrue(rows.joined(separator: " ").contains("Send Microphone to Mac"), rows.description)
        try assertOrder(["Screen Sharing", "Listen to Mac Audio", "Send Microphone",
                         "Screen sharing settings", "Back to connection"], in: rows)
        XCTAssertFalse(rows.contains { $0.localizedCaseInsensitiveContains("Dictation") }, rows.description)
        XCTAssertFalse(rows.contains { $0.localizedCaseInsensitiveContains("Open Terminal") })
        XCTAssertFalse(rows.contains { $0.localizedCaseInsensitiveContains("Paste") }, rows.description)
    }

    func testControllableScreenMenuShowsClipboardAndHistoryActions() async throws {
        let screen = ScreenFloatingMenu(page: .constant(.main), screen: GuestConnectionModel(),
                                        receivedSize: CGSize(width: 1280, height: 800), inputTarget: UUID(), onReturn: {})
        try await assertPasteButtonsSideBySide(in: screen.menu, height: 398, named: "Screen sharing paste menu")
    }

    func testPasteActionsLayOutWithoutReadingTheClipboard() {
        let actions = ViewerMenuPasteActions(menuID: "test.menu", readClipboard: {
            XCTFail("Displaying paste actions must not access the clipboard")
            return []
        }, onPaste: { _ in XCTFail("Unexpected paste") }, openHistory: {})
        func height(_ size: DynamicTypeSize) -> CGFloat {
            let host = UIHostingController(rootView: actions.dynamicTypeSize(size))
            return host.sizeThatFits(in: CGSize(width: 308, height: 400)).height
        }
        XCTAssertEqual(height(.large), ViewerMenuPasteActions.idealHeight, accuracy: 1)
        XCTAssertGreaterThanOrEqual(height(.accessibility2), 2 * 44 + 8, "Both actions need full tap targets")
    }

    private func switches(in view: UIView) -> [UISwitch] {
        if let control = view as? UISwitch { return [control] }
        return view.subviews.flatMap { switches(in: $0) }
    }
}

@MainActor
extension XCTestCase {
    func assertPasteButtonsSideBySide(in menu: some View, height: CGFloat, named name: String,
                                      file: StaticString = #filePath, line: UInt = #line) async throws {
        for (language, paste, history) in [("en", "Paste", "Paste History"), ("ja", "ペースト", "貼り付け履歴")] {
            let image = try await capture(menu, height: height, named: name, language: language)
            let cgImage = try XCTUnwrap(image.cgImage)
            func labelBounds(_ label: String, inHalfStartingAt x: CGFloat) throws -> CGRect {
                let request = VNRecognizeTextRequest()
                request.recognitionLanguages = [language == "ja" ? "ja-JP" : "en-US"]
                request.regionOfInterest = CGRect(x: x, y: 0, width: 0.5, height: 1)
                try VNImageRequestHandler(cgImage: cgImage).perform([request])
                let match = request.results?.first {
                    let text = $0.topCandidates(1).first?.string.filter { !$0.isWhitespace } ?? ""
                    return text.contains(label.filter { !$0.isWhitespace })
                }
                return try XCTUnwrap(match?.boundingBox, "Missing \(label) in \(name)", file: file, line: line)
            }
            let left = try labelBounds(paste, inHalfStartingAt: 0)
            let right = try labelBounds(history, inHalfStartingAt: 0.5)
            XCTAssertEqual(left.midY, right.midY, accuracy: min(left.height, right.height) / 2, file: file, line: line)
        }
    }

    func assertOrder(_ labels: [String], in lines: [String], file: StaticString = #filePath,
                     line: UInt = #line) throws {
        var remaining = lines[...]
        for label in labels {
            let index = try XCTUnwrap(remaining.firstIndex { $0.localizedCaseInsensitiveContains(label) },
                                      "Missing or out of order: \(label) in \(lines)", file: file, line: line)
            remaining = remaining.suffix(from: remaining.index(after: index))
        }
    }

    func renderedRows(_ menu: some View, height: CGFloat, named name: String, width: CGFloat = 320,
                      inspect: (@MainActor (UIView) throws -> Void)? = nil) async throws -> [String] {
        let image = try await capture(menu, height: height, named: name, language: "en", width: width, inspect: inspect)
        _ = try await capture(menu, height: height, named: name, language: "ja", width: width)
        let request = VNRecognizeTextRequest()
        request.recognitionLanguages = ["en-US"]
        let cgImage = try XCTUnwrap(image.cgImage)
        try VNImageRequestHandler(cgImage: cgImage).perform([request])
        return (request.results ?? []).sorted { $0.boundingBox.midY > $1.boundingBox.midY }
            .compactMap { $0.topCandidates(1).first?.string }
    }

    fileprivate func capture(_ menu: some View, height: CGFloat, named name: String, language: String,
                             width: CGFloat = 320, typeSize: DynamicTypeSize = .large,
                             inspect: (@MainActor (UIView) throws -> Void)? = nil) async throws -> UIImage {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let container = UIViewController()
        window.rootViewController = container
        window.isHidden = false
        defer { window.isHidden = true }
        let size = CGSize(width: width, height: height)
        let host = UIHostingController(rootView: menu
            .frame(width: size.width, height: size.height)
            .background(Color.black)
            .environment(\.locale, Locale(identifier: language))
            .environment(\.colorScheme, .dark)
            .dynamicTypeSize(typeSize)
            .ignoresSafeArea())
        container.addChild(host)
        container.view.layoutIfNeeded()
        let available = container.view.safeAreaLayoutGuide.layoutFrame
        host.view.bounds.size = size
        // A popover lives inside the safe area. Under the status bar UIKit
        // applies a scroll-edge blur to the header in the rendered image.
        host.view.center = CGPoint(x: available.midX, y: available.midY)
        container.view.addSubview(host.view)
        host.didMove(toParent: container)
        host.view.layoutIfNeeded()
        await Task.yield()
        try inspect?(host.view)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        let image = UIGraphicsImageRenderer(bounds: host.view.bounds, format: format).image { _ in
            host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = "\(name) (\(language))"
        attachment.lifetime = .keepAlways
        add(attachment)

        return image
    }
}
#endif
