import AppKit
import CryptoKit
import SwiftUI
import Vision
import XCTest
@testable import JIKA

@MainActor
final class MacHomeTests: XCTestCase {
    func testScreenControlProtectionAndSwipeTogglesPersistWhenSettingsReopen() async throws {
        let suite = "JIKA.ScreenControlSettings." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let owner = try identity(defaults: defaults)
        let model = SessionModel(role: .mac, identityProvider: { owner }, cloudPreferences: defaults)
        let connections = OutgoingConnections(setup: model)
        let size = NSSize(width: 820, height: 800)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let key = MacScreenSharingPreferences.blockScreenControlOfJIKAKey
        for expected in [false, true] {
            // The audio switch starts opposite to the three controls under test.
            MacScreenSharingPreferences.setSharesAudio(!expected, in: defaults)
            let settings = MacPreferencesView(section: .constant(.screen), connections: connections)
            let controller = NSHostingController(rootView: settings.defaultAppStorage(defaults))
            controller.sizingOptions = []
            window.contentViewController = controller
            window.setContentSize(size)
            window.makeKeyAndOrderFront(nil)
            window.contentView?.layoutSubtreeIfNeeded()
            func visibleSwitches() -> [NSSwitch] {
                views(of: NSSwitch.self, in: window).filter { !$0.visibleRect.isEmpty }.sorted {
                    $0.convert($0.bounds, to: nil).midY > $1.convert($1.bounds, to: nil).midY
                }
            }
            // On macOS 14.2 and later JIKA also shows a microphone switch before the keyboard section.
            let count = if #available(macOS 14.2, *) { 5 } else { 4 }
            try await waitUntil { visibleSwitches().count == count }
            let audio = visibleSwitches()[1]
            XCTAssertEqual(audio.state, expected ? .off : .on)
            try click(audio.convert(NSPoint(x: audio.bounds.midX, y: audio.bounds.midY), to: nil), in: window)
            try await waitUntil { MacScreenSharingPreferences.sharesAudio(in: defaults) == expected }
            let toggle = try XCTUnwrap(visibleSwitches().first)
            XCTAssertEqual(toggle.state, expected ? .on : .off)
            XCTAssertEqual(defaults.bool(forKey: key), expected)
            try click(toggle.convert(NSPoint(x: toggle.bounds.midX, y: toggle.bounds.midY), to: nil), in: window)
            try await waitUntil { defaults.bool(forKey: key) == !expected }
            let forwarding = visibleSwitches()[count - 2]
            XCTAssertEqual(forwarding.state, expected ? .on : .off)
            try click(forwarding.convert(NSPoint(x: forwarding.bounds.midX, y: forwarding.bounds.midY), to: nil), in: window)
            try await waitUntil { defaults.bool(forKey: MacScreenSharingPreferences.sendShortcutsKey) == !expected }
            let swipes = visibleSwitches()[count - 1]
            XCTAssertEqual(swipes.state, expected ? .on : .off)
            func checkGuidance(visible: Bool) throws {
                let text = try visibleText(in: window, rect: NSRect(origin: .zero, size: size))
                let compact = text.lowercased().filter { $0.isLetter || $0.isNumber }
                XCTAssertEqual(compact.contains("4本指") || compact.contains("fourfingers"), visible, text)
                XCTAssertEqual(compact.contains("送信方法") || compact.contains("sendas"), visible, text)
                XCTAssertTrue((compact.contains("アクセシ") && compact.contains("許可")) || compact.contains("accessibility"), text)
                XCTAssertTrue(compact.contains("キーボードショートカット送信") || compact.contains("keyboardsendshortcuts"), text)
                XCTAssertTrue(compact.contains("トラックパッドのスワイプ3本指") || compact.contains("trackpadswipesusethreefinger"), text)
                XCTAssertTrue(compact.contains("ほかの端末からこのmacを操作するとき") ||
                              compact.contains("whenanotherdevicecontrolsthismac"), text)
            }
            try checkGuidance(visible: expected)
            try click(swipes.convert(NSPoint(x: swipes.bounds.midX, y: swipes.bounds.midY), to: nil), in: window)
            try await waitUntil {
                defaults.object(forKey: MacScreenSharingPreferences.threeFingerSwipesKey) as? Bool == !expected
            }
            try checkGuidance(visible: !expected)
            if !expected {
                let content = try XCTUnwrap(window.contentView)
                content.displayIfNeeded()
                let bitmap = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds))
                content.cacheDisplay(in: content.bounds, to: bitmap)
                let attachment = XCTAttachment(data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])),
                                               uniformTypeIdentifier: "public.png")
                attachment.name = "screen-sharing-preferences"
                attachment.lifetime = .keepAlways
                add(attachment)
            }
            window.contentViewController = nil
        }
    }

    func testRegistrationSheetWaitsForASelectionAndANotificationToken() async throws {
        let suite = "JIKA.RegistrationSheet.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        // Exchange server invitations can be issued without a notification token.
        ConnectionRoute.signaling.setEnabled(false, in: defaults)
        let host = try identity(defaults: defaults)
        let model = SessionModel(role: .mac, identityProvider: { host }, cloudPreferences: defaults)
        defer { model.cancelKeyRegistration() }

        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 400, height: 460),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        func showPicker() async throws {
            window.contentViewController = NSHostingController(rootView: MacDeviceRegistrationSheet(model: model))
            window.makeKeyAndOrderFront(nil)
            window.contentView?.layoutSubtreeIfNeeded()
            try await waitUntil { (window.contentView?.bounds.height ?? 0) < 300 }
            try await Task.sleep(for: .milliseconds(200))
        }
        func choose(_ method: KeyRegistrationMethod) throws {
            let content = try XCTUnwrap(window.contentView)
            // The two equal-width choices sit in the center of the sheet's 130-point action area.
            let point = NSPoint(x: content.bounds.width * (method == .qr ? 0.25 : 0.75), y: 65)
            try click(point, in: window)
        }
        try await showPicker()
        model.updatePushDeviceToken(Data(repeating: 0xA4, count: 32))
        XCTAssertNil(model.pushPairingQR)
        XCTAssertNil(model.registrationCode)
        try choose(.code)
        try await waitUntil { model.registrationCode != nil }
        XCTAssertNil(model.pushPairingQR)
        model.cancelKeyRegistration()

        model.reportPushRegistrationFailure(APNSGatewayError.invalidToken)
        try await showPicker()
        try choose(.qr)
        XCTAssertNil(model.pushPairingQR)
        model.updatePushDeviceToken(Data(repeating: 0xA4, count: 32))
        try await waitUntil { model.pushPairingQR != nil }
        XCTAssertNil(model.registrationCode)
        let token = try XCTUnwrap(model.pushPairingQR)
        let invite = try KeyExchangeBridge.readInvite(token, mode: .registration)
        XCTAssertEqual(invite.ownerCode, host.pairingCode)
        let frames = try SignalQR.frames(for: token, kind: .keyRegistration)
        let content = try XCTUnwrap(window.contentView)
        var renderedWidth: CGFloat = 0
        try await waitUntil {
            content.layoutSubtreeIfNeeded()
            content.displayIfNeeded()
            guard let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { return false }
            content.cacheDisplay(in: content.bounds, to: bitmap)
            guard let image = bitmap.cgImage else { return false }
            let request = makeQRBarcodeRequest()
            guard (try? VNImageRequestHandler(cgImage: image).perform([request])) != nil,
                  let qr = request.results?.first(where: { frames.contains($0.payloadStringValue ?? "") }) else { return false }
            renderedWidth = qr.boundingBox.width * content.bounds.width
            return true
        }
        if let screen = window.screen, screen.visibleFrame.width >= 750, screen.visibleFrame.height >= 650 {
            XCTAssertGreaterThan(renderedWidth, 300, "The QR symbol on a regular Mac display should be easily scannable.")
        }
    }

    func testGuestInvitationQRStaysScannableWhenTheSidebarAppears() async throws {
        try allowTestGateways("https://example.invalid")
        let suite = "JIKA.GuestInvitationLayout." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = try identity(defaults: defaults)
        let model = SessionModel(role: .mac, identityProvider: { host }, cloudPreferences: defaults,
                                 pushRouteStore: TestPushRoutes())
        let reception = MacGuestReception()
        let entry = try reception.open(.qr, stunURL: { nil })
        defer { reception.remove(entry) }
        try entry.model.issueGuestKeyInvitation { code in
            try KeyExchangeBridge.makeInvite(identity: host, token: String(repeating: "42", count: 32),
                                             environment: "sandbox", gatewayURL: "https://example.invalid",
                                             mode: .guest, guestCode: code)
        }
        let qr = try XCTUnwrap(entry.model.keyInvitation?.qr)
        let frames = try SignalQR.frames(for: qr, kind: .keyGuest)
        let connections = MacConnections(setup: model)
        let navigation = MacWorkspaceNavigation()
        navigation.show(.inviteGuest)
        let window = UnifiedWorkspaceWindow(workspace: connections.terminalWorkspace, navigation: navigation,
                                            autosaveName: suite, appearancePreferences: defaults) {
            MacUnifiedView(model: model, connections: connections, guestReception: reception,
                           navigation: navigation, openTerminal: { _, _ in })
        }
        defer {
            window.orderOut(nil)
            window.setFrameAutosaveName("")
            window.close()
            NSWindow.removeFrame(usingName: suite + ".v2")
        }
        let compactSize = NSSize(width: 540, height: 380)
        window.setContentSize(compactSize)
        window.orderBack(nil)
        try await Task.sleep(for: .milliseconds(350))
        // The first action in the compact invitation card continues the existing QR invitation.
        try click(NSPoint(x: 90, y: 130), in: window)
        let content = try XCTUnwrap(window.contentView)
        for size in [compactSize, NSSize(width: 600, height: 480), NSSize(width: 980, height: 620)] {
            window.setContentSize(size)
            try await Task.sleep(for: .milliseconds(250))
            var visibleFrames = Set<String>()
            try await waitUntil {
                content.layoutSubtreeIfNeeded()
                content.displayIfNeeded()
                guard let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { return false }
                content.cacheDisplay(in: content.bounds, to: bitmap)
                guard let image = bitmap.cgImage else { return false }
                let request = makeQRBarcodeRequest()
                try? VNImageRequestHandler(cgImage: image).perform([request])
                visibleFrames.formUnion((request.results ?? []).compactMap(\.payloadStringValue))
                return frames.allSatisfy(visibleFrames.contains)
            }
        }
    }

    func testPairedListTogglesOnlyExposureWithoutOpeningDetails() async throws {
        let suite = "JIKA.PairedMCP." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let owner = try identity(defaults: defaults)
        let first = try identity(defaults: defaults), second = try identity(defaults: defaults)
        for peer in [first, second] { try owner.pair(with: peer.pairingCode) }
        let model = SessionModel(role: .mac, identityProvider: { owner }, cloudPreferences: defaults)
        model.personalDevices = [PersonalDevice(id: first.fingerprint, name: "A Studio", kind: .mac),
                                 PersonalDevice(id: second.fingerprint, name: "B Air", kind: .mac)]
        let connections = OutgoingConnections(setup: model, localDiscovery: nil)
        let settings = MCPSettings(defaults: defaults)
        let firstID = try XCTUnwrap(model.mcpRegistration(for: first.fingerprint))
        let secondID = try XCTUnwrap(model.mcpRegistration(for: second.fingerprint))
        settings.set(.upload, enabled: true, for: firstID)
        var opened: String?
        let list = MacPairedDeviceList(connections: connections, settings: settings) { opened = $0 }
        let controller = NSHostingController(rootView: list)
        controller.sizingOptions = []
        let window = NSWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.setContentSize(NSSize(width: 820, height: 650))
        window.makeKeyAndOrderFront(nil)

        try await waitUntil {
            window.contentView?.layoutSubtreeIfNeeded()
            let toggles = self.views(of: NSSwitch.self, in: window)
            return toggles.count == 2 && toggles.allSatisfy { $0.convert($0.bounds, to: nil).midX > 500 }
        }
        XCTAssertTrue(views(of: NSSegmentedControl.self, in: window).isEmpty)
        XCTAssertFalse(views(of: NSButton.self, in: window).contains { $0.accessibilityRole() == .checkBox })
        let toggle = try XCTUnwrap(views(of: NSSwitch.self, in: window).max {
            $0.convert($0.bounds, to: nil).midY < $1.convert($1.bounds, to: nil).midY
        })
        try click(toggle.convert(NSPoint(x: toggle.bounds.midX, y: toggle.bounds.midY), to: nil), in: window)
        try await waitUntil { settings.config.enabledDevices.contains(firstID.uuidString) }
        XCTAssertEqual(settings.permissions(firstID), [.upload])
        XCTAssertEqual(settings.config.enabledDevices, [firstID.uuidString])
        XCTAssertTrue(settings.permissions(secondID).isEmpty)
        XCTAssertFalse(settings.config.enabled)
        XCTAssertNil(opened)

        func search(for text: String) async throws {
            let field: NSTextField = try await control(in: window) {
                $0.placeholderString == L("device.search") && window.makeFirstResponder($0) && $0.currentEditor() is NSTextView
            }
            let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
            editor.selectAll(nil)
            editor.insertText(text, replacementRange: editor.selectedRange())
        }
        try await search(for: "  b AIR  ")
        try await waitUntil { self.views(of: NSSwitch.self, in: window).count == 1 }
        let filtered = try XCTUnwrap(views(of: NSSwitch.self, in: window).first)
        XCTAssertEqual(filtered.state, .off)
        try click(filtered.convert(NSPoint(x: filtered.bounds.midX, y: filtered.bounds.midY), to: nil), in: window)
        try await waitUntil { settings.config.enabledDevices.contains(secondID.uuidString) }
        XCTAssertNil(opened)
        try await search(for: "no matching devices")
        try await waitUntil { self.views(of: NSSwitch.self, in: window).isEmpty }
        window.setContentSize(NSSize(width: 420, height: 480))
        try await search(for: first.fingerprint)
        try await waitUntil { self.views(of: NSSwitch.self, in: window).count == 1 }
        try await search(for: " ")
        try await waitUntil { self.views(of: NSSwitch.self, in: window).count == 2 }
    }

    func testPermissionSegmentsChangeRegisteredServicesWithoutCreatingAnOutgoingTarget() async throws {
        let suite = "JIKA.MacHome.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = try identity(defaults: defaults)
        let phone = try identity(defaults: defaults)
        let phoneQR = try APNSGateway.phoneQR(identity: phone, token: String(repeating: "11", count: 32),
                                              environment: "sandbox")
        let registered = try APNSGateway.acceptPhoneQR(phoneQR, identity: host, token: String(repeating: "22", count: 32),
                                                      environment: "sandbox", gatewayURL: "https://jika.example.com")
        try host.pair(with: registered.peerCode)
        let routes = TestPushRoutes()
        try routes.save(registered.route)
        let model = SessionModel(role: .mac, identityProvider: { host }, cloudPreferences: defaults, pushRouteStore: routes)
        let studio = try identity(defaults: defaults)
        let air = try identity(defaults: defaults)
        model.personalDevices = [
            PersonalDevice(id: phone.fingerprint, name: "Test iPhone", kind: .phone),
            PersonalDevice(id: studio.fingerprint, name: "Mac Studio", kind: .mac),
            PersonalDevice(id: air.fingerprint, name: "MacBook Air", kind: .mac)
        ]
        model.setReceiverTerminalEnabled(true, for: phone.fingerprint)
        model.setReceiverTerminalInputAllowed(false, for: phone.fingerprint)
        let connections = MacConnections(setup: model)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 720),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.configureMainWindowChrome()
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let root = MacUnifiedView(model: model, connections: connections,
                               guestReception: MacGuestReception(), navigation: MacWorkspaceNavigation(), openTerminal: { _, _ in })
            .environment(\.controlActiveState, .key)
        let autosave = "JIKA.HomeTest." + UUID().uuidString
        defer { NSWindow.removeFrame(usingName: autosave + ".v2") }
        window.configureContent(root, defaultSize: NSSize(width: 820, height: 540),
                                minimumSize: NSSize(width: 440, height: 480), autosaveName: autosave, appearancePreferences: defaults)
        window.makeKeyAndOrderFront(nil)
        window.contentView?.layoutSubtreeIfNeeded()
        func picker(_ interaction: String) async throws -> NSSegmentedControl {
            try await control(in: window) { $0.segmentCount == 3 && $0.label(forSegment: 2) == interaction }
        }
        let terminal = try await picker(L("terminal.input.title"))
        XCTAssertEqual(terminal.label(forSegment: 0), L("setting.off"))
        XCTAssertEqual(terminal.label(forSegment: 1), L("control.view"))
        XCTAssertEqual(terminal.selectedSegment, 1)
        func imageSwitch(enabled: Bool) async throws -> NSSwitch {
            try await control(in: window) { toggle in
                let segment = terminal.convert(terminal.bounds, to: nil)
                let frame = toggle.convert(toggle.bounds, to: nil)
                // The line describing the selected level sits between the picker and this switch.
                return toggle.isEnabled == enabled && frame.midX >= segment.minX && frame.midX <= segment.maxX &&
                    (0..<96).contains(segment.minY - frame.midY)
            }
        }
        let disabled = try await imageSwitch(enabled: false)
        XCTAssertEqual(disabled.state, .off)
        XCTAssertFalse(model.receiverServices(for: phone.fingerprint).terminalImagePasteAllowed)
        let screen = try await picker(L("control.title"))
        XCTAssertEqual(screen.selectedSegment, 0)
        window.makeKey()
        window.makeMain()
        let input = NSPoint(x: terminal.bounds.maxX - terminal.bounds.width / 6, y: terminal.bounds.midY)
        try click(terminal.convert(input, to: nil), in: window)
        try await waitUntil { model.receiverServices(for: phone.fingerprint).terminalInputAllowed }
        let enabled = try await imageSwitch(enabled: true)
        try click(enabled.convert(NSPoint(x: enabled.bounds.midX, y: enabled.bounds.midY), to: nil), in: window)
        try await waitUntil { model.receiverServices(for: phone.fingerprint).terminalImagePasteAllowed }
        XCTAssertFalse(model.receiverServices(for: studio.fingerprint).terminalImagePasteAllowed)
        window.makeFirstResponder(nil)
        let appAppearance = NSApp.appearance
        defer { NSApp.appearance = appAppearance }
        XCTAssertEqual(window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]),
                       NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]))
        let previewWindow = NSWindow(contentRect: .zero, styleMask: .titled, backing: .buffered, defer: false)
        previewWindow.isReleasedWhenClosed = false
        let secondAutosave = autosave + ".second"
        defer {
            previewWindow.close()
            NSWindow.removeFrame(usingName: secondAutosave + ".v2")
        }
        for (selected, system, expected) in [
            (JIKAAppearance.dark, NSAppearance.Name.aqua, NSAppearance.Name.darkAqua),
            (.light, .darkAqua, .aqua)
        ] {
            NSApp.appearance = NSAppearance(named: system)
            defaults.set(selected.rawValue, forKey: JIKAStyle.appearancePreferenceKey)
            try await waitUntil { window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == expected }
            previewWindow.configureContent(Text("JIKA"), defaultSize: NSSize(width: 300, height: 180),
                                           minimumSize: NSSize(width: 200, height: 100), autosaveName: secondAutosave,
                                           appearancePreferences: defaults)
            XCTAssertEqual(previewWindow.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]), expected)
            try await Task.sleep(for: .milliseconds(200))
            let content = try XCTUnwrap(window.contentView?.superview)
            content.layoutSubtreeIfNeeded()
            content.displayIfNeeded()
            let bitmap = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds))
            content.cacheDisplay(in: content.bounds, to: bitmap)
            let visibleTerminal = try await picker(L("terminal.input.title"))
            let visibleScreen = try await picker(L("control.title"))
            let terminalFrame = visibleTerminal.convert(visibleTerminal.bounds, to: content)
            let screenFrame = visibleScreen.convert(visibleScreen.bounds, to: content)
            XCTAssertEqual(visibleTerminal.selectedSegment, 2)
            XCTAssertEqual(visibleScreen.selectedSegment, 0)
            // A selected end segment must have the same outer rim as the unselected end of the neighboring picker.
            // Comparing within the same snapshot also catches the gray native bezel in a background test host.
            let scale = CGFloat(bitmap.pixelsWide) / content.bounds.width
            func green(_ x: CGFloat, _ y: CGFloat) throws -> CGFloat {
                try XCTUnwrap(bitmap.colorAt(x: Int(x * scale), y: Int(y * scale))?.usingColorSpace(.sRGB)).greenComponent
            }
            func corner(_ frame: NSRect, trailing: Bool) throws -> CGFloat {
                let x = trailing ? frame.maxX - 2 : frame.minX + 2
                let y = (content.isFlipped ? frame.minY : content.bounds.height - frame.maxY) + 2
                return try green(x, y)
            }
            for trailing in [false, true] {
                XCTAssertEqual(try corner(terminalFrame, trailing: trailing), try corner(screenFrame, trailing: trailing),
                               accuracy: 0.04, "\(selected) \(trailing ? "trailing" : "leading") permission picker rim")
            }
            let rows = try XCTUnwrap(visibleTerminal.enclosingScrollView)
            let rowsFrame = rows.convert(rows.bounds, to: content)
            let rowsTop = content.isFlipped ? rowsFrame.minY : content.bounds.height - rowsFrame.maxY
            // The header meets the first row along a straight line, including just inside both card edges.
            let headerFill = try green(rowsFrame.minX + 16, rowsTop - 3)
            let rowFill = try green(rowsFrame.minX + 16, rowsTop + 2)
            XCTAssertGreaterThan(abs(headerFill - rowFill), 0.02)
            for x in [rowsFrame.minX + 3, rowsFrame.maxX - 3] {
                XCTAssertEqual(try green(x, rowsTop - 3), headerFill, accuracy: 0.01, "\(selected) header above the first row")
            }
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            let screenshot = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
            screenshot.name = "mac-permissions-" + selected.rawValue
            screenshot.lifetime = .keepAlways
            add(screenshot)
        }
        var publishedLevels: [MacServiceLevel] = []
        let updates = model.$terminalPeople.dropFirst().sink { people in
            guard let device = people.flatMap(\.devices).first(where: { $0.id == phone.fingerprint }) else { return }
            publishedLevels.append(MacServiceLevel(enabled: device.terminalEnabled == true, input: device.terminalInputAllowed == true))
        }
        terminal.selectedSegment = 0
        XCTAssertTrue(terminal.sendAction(terminal.action, to: terminal.target))
        try await waitUntil { !model.receiverServices(for: phone.fingerprint).terminalEnabled }
        updates.cancel()
        XCTAssertEqual(publishedLevels, [.off])
        XCTAssertFalse(model.receiverServices(for: phone.fingerprint).terminalInputAllowed)
        XCTAssertFalse(model.receiverServices(for: phone.fingerprint).screenEnabled)

        let files = try await picker(L("files.access.read.write"))
        XCTAssertEqual(files.label(forSegment: 0), L("setting.off"))
        XCTAssertEqual(files.label(forSegment: 1), L("files.access.read"))
        XCTAssertEqual(files.selectedSegment, 0)
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("JIKA-Share-\(UUID())", isDirectory: true)
        let folder = scratch.appendingPathComponent("Samples", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        try model.setSharedFolder(folder, access: .readOnly, for: phone.fingerprint)
        let downloads: NSSegmentedControl = try await control(in: window) {
            $0.segmentCount == 3 && $0.label(forSegment: 2) == L("files.access.read.write") && $0.selectedSegment == 1
        }
        let pickerFrame = downloads.convert(downloads.bounds, to: nil)
        // Only the folder button: the note under it, cut off at the edge, confuses text recognition.
        let folderLine = NSRect(x: pickerFrame.minX, y: pickerFrame.minY - 24, width: pickerFrame.width, height: 24)
        let folderText = try visibleText(in: window, rect: folderLine)
        XCTAssertTrue(folderText.localizedCaseInsensitiveContains(folder.lastPathComponent), folderText)
        downloads.selectedSegment = 2
        XCTAssertTrue(downloads.sendAction(downloads.action, to: downloads.target))
        try await waitUntil { model.sharedFolder(for: phone.fingerprint)?.access == .readWrite }
        XCTAssertEqual(model.sharedFolder(for: phone.fingerprint)?.name, folder.lastPathComponent)

        let browser: NSSegmentedControl = try await control(in: window) {
            $0.segmentCount == 2 && $0.label(forSegment: 1) == L("setting.enabled")
        }
        XCTAssertEqual(browser.label(forSegment: 0), L("setting.off"))
        XCTAssertEqual(browser.selectedSegment, 0)
        browser.selectedSegment = 1
        XCTAssertTrue(browser.sendAction(browser.action, to: browser.target))
        try await waitUntil { model.browserAllowed(for: phone.fingerprint) }
        let uploads = try await picker(L("files.access.read.write"))
        uploads.selectedSegment = 0
        XCTAssertTrue(uploads.sendAction(uploads.action, to: uploads.target))
        try await waitUntil { model.sharedFolder(for: phone.fingerprint) == nil }
        XCTAssertTrue(model.browserAllowed(for: phone.fingerprint))
        XCTAssertFalse(connections.registered.targets.contains { $0.id == phone.fingerprint })
    }

    func testSettingsShowsBundleVersionAtBothWindowWidths() async throws {
        let suite = "JIKA.SettingsFooter.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let owner = try identity(defaults: defaults)
        let model = SessionModel(role: .mac, identityProvider: { owner }, cloudPreferences: defaults)
        let preferences = MacPreferencesView(section: .constant(.general), connections: OutgoingConnections(setup: model))
        let controller = NSHostingController(rootView: preferences.defaultAppStorage(defaults))
        controller.sizingOptions = []
        let window = NSWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let version = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
        let build = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String)
        for width in [820, 440] {
            window.setContentSize(NSSize(width: width, height: 520))
            window.orderFront(nil)
            let footer = try visibleText(in: window, rect: NSRect(x: 0, y: 0, width: width, height: 46))
            XCTAssertTrue(footer.contains(version), footer)
            XCTAssertTrue(footer.contains(build), footer)
        }
    }

    func testTURNEditorMasksCredentialsInAllModes() async throws {
        let secret = "NEVERDISPLAYME"
        let urls = ["turn:relay.example.org:3478?transport=udp", "turns:relay.example.org:5349?transport=tcp"]
        let examples: [MacTURNConfiguration] = [
            .cloudflare(keyID: "example-key", secret: secret),
            .sharedSecret(urls: urls, secret: secret),
            .fixed(TURNServer(urls: urls, username: "example-user", credential: secret))
        ]
        for (index, config) in examples.enumerated() {
            let editor = MacTURNEditor(draft: TURNSettingsDraft(configuration: config), enablesOnSave: true) { _ in
                XCTFail("Saved on open")
            }
            let controller = NSHostingController(rootView: editor)
            let window = NSWindow(contentViewController: controller)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let content = try XCTUnwrap(window.contentView)
            window.setContentSize(content.fittingSize)
            window.makeKeyAndOrderFront(nil)
            // AppKit may not have a backing bitmap yet when other tests are
            // closing their WebViews. Inspect and attach the same rendered frame.
            var rendered: NSBitmapImageRep?
            try await waitUntil {
                content.layoutSubtreeIfNeeded()
                content.displayIfNeeded()
                guard !content.bounds.isEmpty,
                      let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { return false }
                content.cacheDisplay(in: content.bounds, to: bitmap)
                rendered = bitmap
                return true
            }
            let bitmap = try XCTUnwrap(rendered)
            let text = try visibleText(in: bitmap)
            XCTAssertTrue(text.contains("TURN"), text)
            XCTAssertFalse(text.contains(secret))
            let attachment = XCTAttachment(data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])),
                                           uniformTypeIdentifier: "public.png")
            attachment.name = "turn-settings-\(index)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    func testConnectionSettingsProvideIndependentRouteSwitches() async throws {
        let suite = "JIKA.MacRouteSettings." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let owner = try identity(defaults: defaults)
        let model = SessionModel(role: .mac, identityProvider: { owner }, cloudPreferences: defaults)
        let connections = OutgoingConnections(setup: model, localDiscovery: nil)
        let controller = NSHostingController(rootView: MacPreferencesView(section: .constant(.connection), connections: connections)
            .defaultAppStorage(defaults))
        controller.sizingOptions = []
        let window = NSWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.setContentSize(NSSize(width: 760, height: 740))
        window.makeKeyAndOrderFront(nil)
        func switches() -> [NSSwitch] {
            views(of: NSSwitch.self, in: window).filter { !$0.visibleRect.isEmpty }.sorted {
                $0.convert($0.bounds, to: nil).midY > $1.convert($1.bounds, to: nil).midY
            }
        }
        try await waitUntil { switches().count == 6 }
        for (index, route) in [ConnectionRoute.icloud, .apns, .signaling, .guest, .hotspot].enumerated() {
            let toggle = switches()[index]
            XCTAssertEqual(toggle.state, .on)
            try click(toggle.convert(NSPoint(x: toggle.bounds.midX, y: toggle.bounds.midY), to: nil), in: window)
            try await waitUntil { !route.isEnabled(in: defaults) }
        }
        XCTAssertEqual(model.signalStatus, .off)
        XCTAssertNil(model.signalBook.host)
    }

    func testUnpairedConnectionSettingsShowTheCompleteLocalFingerprint() throws {
        let suite = "JIKA.MacSettingsFingerprint." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let identity = try PairingIdentity(keyMaterial: Data(repeating: 0, count: 64), defaults: defaults, now: Date.init)
        let model = SessionModel(role: .mac, identityProvider: { identity }, cloudPreferences: defaults)
        XCTAssertTrue(model.registeredPeerFingerprints.isEmpty)
        let connections = OutgoingConnections(setup: model, localDiscovery: nil)
        let settings = MacPreferencesView(section: .constant(.connection), connections: connections)
        let controller = NSHostingController(rootView: settings.defaultAppStorage(defaults))
        controller.sizingOptions = []
        let window = NSWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let size = NSSize(width: 440, height: 520)
        window.setContentSize(size)
        window.orderFront(nil)
        let text = try visibleText(in: window, rect: NSRect(origin: .zero, size: size))
        XCTAssertTrue(text.filter { !$0.isWhitespace }.contains(identity.fingerprint), text)
    }

    func testAppearancePickerUpdatesOpenWindowsAndAttachedSheet() async throws {
        let suite = "JIKA.Appearance." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let originalAppearance = NSApp.appearance
        defer { NSApp.appearance = originalAppearance }
        NSApp.appearance = NSAppearance(named: .darkAqua)
        let host = try identity(defaults: defaults)
        let model = SessionModel(role: .mac, identityProvider: { host }, cloudPreferences: defaults)
        let connections = MacConnections(setup: model)
        let navigation = MacWorkspaceNavigation()
        navigation.showPreferences(.general)
        let preferences = UnifiedWorkspaceWindow(workspace: connections.terminalWorkspace, navigation: navigation,
                                                 autosaveName: suite, appearancePreferences: defaults) {
            MacUnifiedView(model: model, connections: connections,
                           guestReception: MacGuestReception(), navigation: navigation, openTerminal: { _, _ in })
        }
        let viewer = NSWindow(contentRect: .zero, styleMask: .titled, backing: .buffered, defer: false)
        viewer.isReleasedWhenClosed = false
        var swiftUIScheme: ColorScheme?
        viewer.configureContent(AppearanceProbe { swiftUIScheme = $0 }, defaultSize: NSSize(width: 340, height: 200),
                                minimumSize: NSSize(width: 240, height: 120), autosaveName: suite + ".viewer",
                                appearancePreferences: defaults)
        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 180), styleMask: .titled,
                             backing: .buffered, defer: false)
        sheet.isReleasedWhenClosed = false
        viewer.orderFront(nil)
        viewer.beginSheet(sheet) { _ in }
        preferences.makeKeyAndOrderFront(nil)
        defer {
            viewer.endSheet(sheet)
            preferences.close()
            sheet.close()
            viewer.close()
            NSWindow.removeFrame(usingName: suite + ".v2")
            NSWindow.removeFrame(usingName: suite + ".viewer.v2")
        }
        func uses(_ expected: NSAppearance.Name) -> Bool {
            swiftUIScheme == (expected == .aqua ? .light : .dark) &&
                [viewer, sheet, preferences].allSatisfy { $0.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == expected }
        }
        let picker: NSSegmentedControl = try await control(in: preferences) { control in
            control.segmentCount == 3 && (0..<3).map(control.label(forSegment:)) == [L("appearance.auto"), L("appearance.light"), L("appearance.dark")]
        }
        XCTAssertEqual(picker.selectedSegment, 0)
        try await waitUntil { uses(.darkAqua) }
        for (index, selected, expected) in [(1, JIKAAppearance.light, NSAppearance.Name.aqua),
                                            (2, .dark, .darkAqua), (0, .system, .darkAqua)] {
            picker.selectedSegment = index
            XCTAssertTrue(picker.sendAction(picker.action, to: picker.target))
            try await waitUntil {
                defaults.string(forKey: JIKAStyle.appearancePreferenceKey) == selected.rawValue && uses(expected)
            }
        }
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            NSApp.appearance = NSAppearance(named: name)
            try await waitUntil { uses(name) }
        }
    }

    func testPairingAppearsOverTheCurrentShellAndClosingTheLastTabReturnsHome() async throws {
        let suite = "JIKA.UnifiedPairing." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = try identity(defaults: defaults)
        let model = SessionModel(role: .mac, identityProvider: { host }, cloudPreferences: defaults)
        let connections = MacConnections(setup: model)
        let workspace = connections.terminalWorkspace
        let navigation = MacWorkspaceNavigation()
        workspace.openLocal()
        let shell = try XCTUnwrap(workspace.localTerminals.first)
        navigation.page = .terminal
        let window = UnifiedWorkspaceWindow(workspace: workspace, navigation: navigation,
                                            autosaveName: suite, appearancePreferences: defaults) {
            MacUnifiedView(model: model, connections: connections,
                           guestReception: MacGuestReception(), navigation: navigation, openTerminal: { _, _ in })
        }
        defer {
            workspace.closeAll()
            window.close()
            NSWindow.removeFrame(usingName: suite + ".v2")
        }
        window.makeKeyAndOrderFront(nil)
        model.personalPairing = PersonalPairingPrompt(peerName: "Test iPhone", comparisonCode: "123456",
                                                     approved: false, isIncoming: true)
        try await waitUntil { window.attachedSheet != nil }
        XCTAssertEqual(navigation.page, .terminal)
        model.personalPairing = nil
        try await waitUntil { window.attachedSheet == nil }
        navigation.showPermissions()
        XCTAssertEqual(workspace.selectedTabID, shell.id)
        XCTAssertEqual(shell.state, .active)
        navigation.page = .terminal
        shell.sendInput(Data("exit\n".utf8))
        try await waitUntil { !workspace.hasTabs && navigation.page == .home }
        XCTAssertTrue(window.isVisible)
    }

    func testTwentyDevicesScrollAndSearchWithHeaderInPlace() async throws {
        let suite = "JIKA.DeviceList.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = try identity(defaults: defaults)
        let model = SessionModel(role: .mac, identityProvider: { host }, cloudPreferences: defaults)
        for number in 1...20 {
            let peer = try identity(defaults: defaults)
            try model.savePairingCode(peer.pairingCode)
            XCTAssertTrue(model.updateReceiverDevice(peer.fingerprint) {
                $0.name = "iPhone \(number)"
                $0.isListed = true
            })
        }
        let size = NSSize(width: 760, height: 480)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let hosting = NSHostingController(rootView: MacReceiveTab(model: model, connections: MacConnections(setup: model),
                                                                   guests: MacGuestReception(),
                                                                   expanded: .constant(nil)))
        hosting.sizingOptions = []
        window.contentViewController = hosting
        window.setContentSize(size)
        window.makeKeyAndOrderFront(nil)
        try await waitUntil {
            self.views(of: NSScrollView.self, in: window).contains {
                ($0.documentView?.bounds.height ?? 0) > $0.contentView.bounds.height + 100
            }
        }
        let scroll = try XCTUnwrap(views(of: NSScrollView.self, in: window).first {
            ($0.documentView?.bounds.height ?? 0) > $0.contentView.bounds.height + 100
        })
        let document = try XCTUnwrap(scroll.documentView)
        window.contentView?.layoutSubtreeIfNeeded()
        let search: NSTextField = try await control(in: window) {
            $0.window === window && $0.isEditable && $0.placeholderString == L("device.search") && $0.bounds.width > 80
        }
        let fieldFrame = search.convert(search.bounds, to: nil)
        scroll.contentView.scroll(to: CGPoint(x: 0, y: document.bounds.height - scroll.contentView.bounds.height))
        scroll.reflectScrolledClipView(scroll.contentView)
        XCTAssertEqual(search.convert(search.bounds, to: nil), fieldFrame)
        XCTAssertNil(search.enclosingScrollView)
        // SwiftUI may replace the field when the window first crosses the compact layout threshold.
        let focusedField: NSTextField = try await control(in: window) { field in
            guard field.window === window, field.placeholderString == L("device.search"),
                  field.bounds.width > 80, window.makeFirstResponder(field) else { return false }
            field.selectText(nil)
            return field.currentEditor() is NSTextView
        }
        let editor = try XCTUnwrap(focusedField.currentEditor() as? NSTextView)
        editor.insertText("iPhone 20", replacementRange: editor.selectedRange())
        try await waitUntil { document.bounds.height <= scroll.contentView.bounds.height + 1 }
        XCTAssertEqual(focusedField.convert(focusedField.bounds, to: nil).minY, fieldFrame.minY, accuracy: 1)

        // At minimum window width the search moves to a separate line so the localized header fits.
        window.setContentSize(NSSize(width: 440, height: 480))
        let compactSearch: NSTextField = try await control(in: window) { field in
            field.placeholderString == L("device.search") && field.bounds.width > 250
        }
        let content = try XCTUnwrap(window.contentView)
        let compactFrame = compactSearch.convert(compactSearch.bounds, to: content)
        XCTAssertTrue(content.bounds.contains(compactFrame))
        content.layoutSubtreeIfNeeded()
        content.displayIfNeeded()
        let bitmap = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds))
        content.cacheDisplay(in: content.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let screenshot = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        screenshot.name = "mac-permissions-compact"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    func testDevicePermissionCardsWrapWithoutClippingControls() async throws {
        let suite = "JIKA.DevicePermissionCards.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = try identity(defaults: defaults)
        let peer = try identity(defaults: defaults)
        let model = SessionModel(role: .mac, identityProvider: { host }, cloudPreferences: defaults)
        try model.savePairingCode(peer.pairingCode)
        XCTAssertTrue(model.updateReceiverDevice(peer.fingerprint) {
            $0.name = "iPhone Duo"
            $0.isListed = true
        })
        model.setReceiverTerminalPermissions(enabled: true, allowsInput: true, for: peer.fingerprint)
        model.setReceiverTerminalImagePasteAllowed(true, for: peer.fingerprint)
        model.setBrowserAllowed(true, for: peer.fingerprint)
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let folder = scratch.appendingPathComponent("Projects/work", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        // Tall enough for the four stacked cards.
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1_180, height: 720),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        defer { window.close() }
        let hosting = NSHostingController(rootView: MacReceiveTab(model: model, connections: MacConnections(setup: model),
                                                                   guests: MacGuestReception(preferences: defaults), focusedID: peer.fingerprint,
                                                                   expanded: .constant(nil)))
        hosting.sizingOptions = []
        window.contentViewController = hosting
        window.makeKeyAndOrderFront(nil)
        let content = try XCTUnwrap(window.contentView)

        func permissionFrames() -> [NSRect] {
            content.layoutSubtreeIfNeeded()
            return views(of: NSSegmentedControl.self, in: window)
                .filter { $0.segmentCount == 2 || $0.segmentCount == 3 }
                .map { $0.convert($0.bounds, to: content) }
        }

        for (width, columns, name) in [(1_180.0, 2, "wide"), (702.0, 2, "regular"),
                                       (504.0, 2, "medium"), (390.0, 1, "compact")] {
            if name == "regular" { try model.setSharedFolder(folder, access: .readWrite, for: peer.fingerprint) }
            window.setContentSize(NSSize(width: width, height: 720))
            try await waitUntil {
                let frames = permissionFrames()
                return frames.count == 4 && Set(frames.map { Int($0.midX.rounded()) }).count == columns
            }
            let frames = permissionFrames()
            XCTAssertTrue(frames.allSatisfy(content.bounds.contains))
            // Check the native hit areas, not just the colored overlays. The page is capped at
            // 632 points with 26-point margins, a 12-point gutter and 14-point card insets.
            let available = min(width - 52, 632)
            let pickerWidth = (columns == 2 ? (available - 12) / 2 : available) - 28
            for frame in frames { XCTAssertEqual(frame.width, pickerWidth, accuracy: 1) }
            if columns == 2 {
                let rows = frames.map(\.midY).sorted()
                XCTAssertEqual(rows[0], rows[1], accuracy: 1)
                XCTAssertEqual(rows[2], rows[3], accuracy: 1)
            }
            // Image paste and Gatekeeper line up with the trailing edge of the left column.
            let controls = views(of: NSSwitch.self, in: window)
            let switches = controls.map { $0.convert($0.bounds, to: content) }
            XCTAssertEqual(switches.count, 3)
            let trailingEdge = try XCTUnwrap(frames.map(\.maxX).min())
            let cardSwitches = switches.filter { abs($0.maxX - trailingEdge) <= 1 }
            XCTAssertEqual(cardSwitches.count, 2)
            if name == "medium" {
                let recipient = try XCTUnwrap(controls.first { $0.state == .off && $0.isEnabled })
                recipient.performClick(nil)
                try await waitUntil {
                    model.terminalPerson(for: peer.fingerprint)?.devices.first?.receivesTerminalNotifications == true
                }
                XCTAssertTrue(model.receiverServices(for: peer.fingerprint).terminalImagePasteAllowed)
                // Capture the recipient's actual state after the AppKit switch animation.
                try await waitUntil { recipient.state == .on }
                try await Task.sleep(for: .milliseconds(300))
            }
            XCTAssertTrue(switches.allSatisfy(content.bounds.contains))

            content.displayIfNeeded()
            let bitmap = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds))
            content.cacheDisplay(in: content.bounds, to: bitmap)
            if columns == 2 {
                // The right card must still cover the area opposite the last switch in the left card.
                let scale = CGFloat(bitmap.pixelsWide) / content.bounds.width
                let rightEdge = try XCTUnwrap(frames.map(\.maxX).max())
                for toggle in cardSwitches {
                    let y = Int((content.isFlipped ? toggle.midY : content.bounds.height - toggle.midY) * scale)
                    func background(at edge: CGFloat) throws -> CGFloat {
                        try XCTUnwrap(bitmap.colorAt(x: Int((edge + 6) * scale), y: y)?.usingColorSpace(.sRGB)).greenComponent
                    }
                    XCTAssertEqual(try background(at: trailingEdge), try background(at: rightEdge), accuracy: 0.01)
                }
            }
            let screenshot = XCTAttachment(data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])),
                                           uniformTypeIdentifier: "public.png")
            screenshot.name = "device-permission-cards-\(name)"
            screenshot.lifetime = .keepAlways
            add(screenshot)

            if name == "regular" || name == "compact" {
                for (index, access) in [(1, FileTransferAccess.readOnly), (2, .readWrite)] {
                    let files: NSSegmentedControl = try await control(in: window) {
                        $0.segmentCount == 3 && $0.label(forSegment: 2) == L("files.access.read.write")
                    }
                    let point = NSPoint(x: index == 1 ? files.bounds.midX : files.bounds.maxX - 10, y: files.bounds.midY)
                    try click(files.convert(point, to: nil), in: window)
                    try await waitUntil {
                        model.sharedFolder(for: peer.fingerprint)?.access == access && files.selectedSegment == index
                    }
                }
                for enabled in [false, true] {
                    let browser: NSSegmentedControl = try await control(in: window) { $0.segmentCount == 2 }
                    let edge = NSPoint(x: enabled ? browser.bounds.maxX - 10 : 10, y: browser.bounds.midY)
                    try click(browser.convert(edge, to: nil), in: window)
                    try await waitUntil {
                        model.browserAllowed(for: peer.fingerprint) == enabled && browser.selectedSegment == (enabled ? 1 : 0)
                    }
                }
            }
        }
    }

    func testSharedFolderIsShownAsAPathFromTheHomeFolder() {
        let home = "/Users/me"
        XCTAssertEqual(MacSharedFolderGrant.abbreviatingHome(in: "/Users/me/Documents/Shared", home: home), "~/Documents/Shared")
        XCTAssertEqual(MacSharedFolderGrant.abbreviatingHome(in: home, home: home), "~")
        XCTAssertEqual(MacSharedFolderGrant.lastComponents(of: "~/Documents/Shared"), "~/Documents/Shared")
        XCTAssertEqual(MacSharedFolderGrant.lastComponents(of: "~/Documents/Work/Shared"), "~/Documents/Work/Shared")
        XCTAssertEqual(MacSharedFolderGrant.lastComponents(of: "~/Documents/Projects/Work/Shared"), "…/Work/Shared")
        XCTAssertEqual(MacSharedFolderGrant.lastComponents(of: "/Volumes/Data/Shared"), "/Volumes/Data/Shared")
        XCTAssertEqual(MacSharedFolderGrant.lastComponents(of: "/private/var/folders/x/T/Samples"), "…/T/Samples")
        XCTAssertEqual(MacSharedFolderGrant.lastComponents(of: "/private/var/T/JIKA-Share-74D2A1C0-0000-4000-8000-000000000000/Samples"),
                       "…/Samples")
        // Only whole path components match, and folders outside the home folder keep their full path.
        XCTAssertEqual(MacSharedFolderGrant.abbreviatingHome(in: "/Users/me-work/Shared", home: home), "/Users/me-work/Shared")
        XCTAssertEqual(MacSharedFolderGrant.abbreviatingHome(in: "/Volumes/Data/Shared", home: home), "/Volumes/Data/Shared")
    }

    func testPendingGuestOffersAreScopedByMethodAndCanBeCancelledIndependently() throws {
        let guests = MacGuestReception()
        let qr = try guests.open(.qr) { nil }
        qr.model.startHost()
        defer { guests.remove(qr) }
        let manual = try guests.open(.manual) { nil }
        let code = try guests.open(.code) { nil }
        XCTAssertFalse(qr.model === manual.model)
        XCTAssertTrue(try guests.open(.qr) { nil }.model === qr.model)
        XCTAssertTrue(try guests.open(.code) { nil }.model === code.model)
        XCTAssertFalse(code.model === qr.model)
        XCTAssertFalse(code.model === manual.model)
        guests.remove(manual)
        XCTAssertEqual(Set(guests.entries.map(\.id)), [qr.id, code.id])
        guests.remove(code)
        XCTAssertEqual(guests.entries.map(\.id), [qr.id])
        XCTAssertEqual(qr.model.phase, .hostInvitation)
    }

    func testConnectedGuestJoinsReceiverListAndDisappearsOnRemoteDisconnect() async throws {
        let stun = try LoopbackSTUN()
        defer { stun.stop() }
        let preferencesKey = "JIKA.GuestHome.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: preferencesKey))
        defer { defaults.removePersistentDomain(forName: preferencesKey) }
        let owner = try identity(defaults: defaults)
        let setup = SessionModel(role: .mac, identityProvider: { owner }, cloudPreferences: defaults)
        let connections = MacConnections(setup: setup)
        // Exercise guest permissions independently of the developer's local guest and push settings.
        let guests = MacGuestReception(preferences: defaults)
        let manual = try guests.open(.manual) { stun.url }
        let entry = try guests.open(.qr) { stun.url }
        let viewer = GuestConnectionModel(qualityPreferences: defaults)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 720),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { guests.remove(manual); guests.remove(entry); viewer.stop(); window.close() }
        window.contentViewController = NSHostingController(rootView:
            MacReceiveTab(model: setup, connections: connections, guests: guests,
                          expanded: .constant(entry.rowID))
                .background {
                    ZStack {
                        MacReceivingGuestTransports(reception: guests)
                        TransportView(transport: viewer.transport)
                    }
                    .frame(width: 1, height: 1)
                })
        window.orderFront(nil)
        XCTAssertTrue(guests.connected.isEmpty)
        // No invitation carries permissions. The host grants them from this row after the guest connects.
        entry.model.startHost()
        await viewer.receive(entry.model.outboundCode, source: .directCamera, stunURL: stun.url)
        await entry.model.receive(viewer.outboundCode, source: .directCamera, stunURL: stun.url)
        await viewer.receive(entry.model.outboundCode, source: .directCamera, stunURL: stun.url)
        try await waitUntil { guests.connected.map(\.id) == [entry.id] && viewer.phase == .connected }
        try await waitUntil { guests.connected.first?.name == DeviceDisplayName.current }
        try await viewer.transport.sendDisplayName("Test Duo")
        try await waitUntil { guests.connected.first?.name == "Test Duo" }
        XCTAssertEqual(guests.connected.map(\.id), [entry.id])
        XCTAssertTrue(setup.registeredPeerFingerprints.isEmpty)
        XCTAssertTrue(setup.terminalPeople.isEmpty)
        let terminal = try XCTUnwrap(viewer.terminalSession)
        let hostTerminal = try XCTUnwrap(entry.model.terminalSession)
        try await waitUntil {
            self.views(of: NSSegmentedControl.self, in: window).filter { $0.segmentCount == 3 }.count == 2 &&
                terminal.terminalChannelReady && hostTerminal.terminalChannelReady
        }
        let terminalPicker: NSSegmentedControl = try await control(in: window) {
            $0.segmentCount == 3 && $0.label(forSegment: 2) == L("terminal.input.title") && $0.isEnabled
        }
        let screenPicker: NSSegmentedControl = try await control(in: window) {
            $0.segmentCount == 3 && $0.label(forSegment: 2) == L("control.title")
        }
        XCTAssertEqual(terminalPicker.selectedSegment, 0)
        XCTAssertEqual(screenPicker.selectedSegment, 0)
        XCTAssertFalse(hostTerminal.guestTerminalAllowed)
        XCTAssertFalse(terminal.remoteTerminalAllowed)
        XCTAssertFalse(entry.model.isSharing)
        terminalPicker.selectedSegment = 1
        XCTAssertTrue(terminalPicker.sendAction(terminalPicker.action, to: terminalPicker.target))
        try await waitUntil { terminal.remoteTerminalAllowed && !terminal.remoteTerminalInputAllowed }
        XCTAssertFalse(hostTerminal.allowRemoteTerminalInput)
        terminalPicker.selectedSegment = 0
        XCTAssertTrue(terminalPicker.sendAction(terminalPicker.action, to: terminalPicker.target))
        try await waitUntil { !terminal.remoteTerminalAllowed }
        hostTerminal.setGuestTerminalAllowed(true, acceptsInput: false)
        try await waitUntil { terminal.remoteTerminalAllowed && !terminal.remoteTerminalInputAllowed }
        XCTAssertFalse(terminal.canCreateRemoteTerminalTab)
        terminal.openTerminal(columns: 80, rows: 24)
        try await waitUntil { terminal.terminalState == .active }
        XCTAssertFalse(hostTerminal.allowRemoteTerminalInput)
        hostTerminal.setGuestTerminalInputAllowed(true)
        try await waitUntil { terminal.remoteTerminalInputAllowed }

        viewer.stop()
        try await waitUntil {
            guests.entries.map(\.id) == [manual.id] && self.views(of: NSSegmentedControl.self, in: window).filter { $0.segmentCount == 3 }.isEmpty
        }
        XCTAssertTrue(guests.connected.isEmpty)
        XCTAssertTrue(setup.terminalPeople.isEmpty)
    }

    func testStatusMenuListsAConnectedGuestAndDisconnectsIt() async throws {
        let stun = try LoopbackSTUN()
        defer { stun.stop() }
        let preferencesKey = "JIKA.GuestMenu.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: preferencesKey))
        defer { defaults.removePersistentDomain(forName: preferencesKey) }
        let owner = try identity(defaults: defaults)
        let setup = SessionModel(role: .mac, identityProvider: { owner }, cloudPreferences: defaults)
        let connections = MacConnections(setup: setup)
        let guests = MacGuestReception()
        let entry = try guests.open(.qr) { stun.url }
        let viewer = GuestConnectionModel()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { guests.remove(entry); viewer.stop(); window.close() }
        window.contentViewController = NSHostingController(rootView:
            ZStack {
                MacReceivingGuestTransports(reception: guests)
                TransportView(transport: viewer.transport)
            }
            .frame(width: 1, height: 1))
        window.orderFront(nil)
        XCTAssertTrue(connections.activeConnections(reception: guests).isEmpty)
        entry.model.startHost()
        await viewer.receive(entry.model.outboundCode, source: .directCamera, stunURL: stun.url)
        await entry.model.receive(viewer.outboundCode, source: .directCamera, stunURL: stun.url)
        await viewer.receive(entry.model.outboundCode, source: .directCamera, stunURL: stun.url)
        try await waitUntil { guests.connected.map(\.id) == [entry.id] && viewer.phase == .connected }

        let listed = connections.activeConnections(reception: guests)
        XCTAssertEqual(listed.map(\.id), [.receivedGuest(entry.id)])
        XCTAssertEqual(listed.first?.incoming, true)
        XCTAssertEqual(listed.first?.symbol, "person")

        // The menu's "Disconnect All" goes through the same per-device disconnect.
        await connections.disconnectAll(reception: guests)
        XCTAssertFalse(guests.entries.contains { $0.id == entry.id })
        XCTAssertTrue(connections.activeConnections(reception: guests).isEmpty)
        try await waitUntil { viewer.phase != .connected }
    }

    private func identity(defaults: UserDefaults) throws -> PairingIdentity {
        let material = Curve25519.Signing.PrivateKey().rawRepresentation + Curve25519.KeyAgreement.PrivateKey().rawRepresentation
        return try PairingIdentity(keyMaterial: material, defaults: defaults, now: Date.init)
    }

    private func click(_ point: NSPoint, in window: NSWindow) throws {
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                             timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                             context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }
        NSApp.postEvent(try event(.leftMouseUp), atStart: true)
        window.sendEvent(try event(.leftMouseDown))
    }

    private func views<T: NSView>(of type: T.Type, in window: NSWindow) -> [T] {
        guard let content = window.contentView else { return [] }
        var pending = [content]
        var result: [T] = []
        while let view = pending.popLast() {
            if let control = view as? T { result.append(control) }
            pending.append(contentsOf: view.subviews)
        }
        return result
    }

    private func control<T: NSControl>(in window: NSWindow, matching predicate: (T) -> Bool) async throws -> T {
        try await waitUntil { self.views(of: T.self, in: window).contains(where: predicate) }
        return try XCTUnwrap(views(of: T.self, in: window).first(where: predicate))
    }

    private func visibleText(in window: NSWindow, rect: NSRect) throws -> String {
        let content = try XCTUnwrap(window.contentView)
        content.layoutSubtreeIfNeeded()
        content.displayIfNeeded()
        let region = content.convert(rect, from: nil).intersection(content.bounds)
        let bitmap = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: region))
        content.cacheDisplay(in: region, to: bitmap)
        return try visibleText(in: bitmap)
    }

    private func visibleText(in bitmap: NSBitmapImageRep) throws -> String {
        let image = try XCTUnwrap(bitmap.cgImage)
        let recognition = VNRecognizeTextRequest()
        recognition.recognitionLanguages = ["ja-JP", "en-US"]
        try VNImageRequestHandler(cgImage: image).perform([recognition])
        return (recognition.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
    }

    private func waitUntil(file: StaticString = #filePath, line: UInt = #line, _ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while !predicate() {
            guard ContinuousClock.now < deadline else {
                XCTFail("The window did not reach its expected state", file: file, line: line)
                throw CocoaError(.userCancelled)
            }
            try await Task.sleep(for: .milliseconds(25))
        }
    }
}

private struct AppearanceProbe: View {
    @Environment(\.colorScheme) private var scheme
    let report: (ColorScheme) -> Void

    var body: some View {
        Color.clear.onChange(of: scheme, initial: true) { _, value in report(value) }
    }
}
