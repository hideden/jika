import XCTest
import WebKit
#if os(macOS)
import AppKit
#else
import CryptoKit
import SwiftUI
import UIKit
#endif
@testable import JIKA

@MainActor
private final class TerminalTestEvents: NSObject, WKScriptMessageHandler {
    let loaded: XCTestExpectation
    private(set) var grid: (columns: Int, rows: Int)?
    var input: (Data) -> Void = { _ in }
    var receive: ([String: Any]) -> Void = { _ in }

    init(loaded: XCTestExpectation) { self.loaded = loaded }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
        if type == "ready" { loaded.fulfill() }
        if type == "input", let text = body["value"] as? String, let bytes = Data(base64Encoded: text) { input(bytes) }
        if type == "resize", let columns = body["cols"] as? Int, let rows = body["rows"] as? Int {
            grid = (columns, rows)
        }
        receive(body)
    }
}

final class TerminalRendererTests: XCTestCase {
    @MainActor
    private func withBundledTerminal(makeKeyWindow: Bool = false, inspectOptions: Bool = false,
                                     _ test: (WKWebView, TerminalTestEvents) async throws -> Void) async throws {
        let assets = try XCTUnwrap(Bundle.main.url(forResource: "TerminalAssets", withExtension: "bundle"))
        let loaded = expectation(description: "Terminal and fit addon loaded from app bundle")
        let events = TerminalTestEvents(loaded: loaded)
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.addUserScript(ProgrammingAccessory.terminalScript)
        if inspectOptions {
            // WK test windows can be inactive even after focusing the textarea. Capture
            // xterm's actual option model to distinguish that state from its configured cursor.
            config.userContentController.addUserScript(WKUserScript(source: """
                let constructor;
                Object.defineProperty(window, 'Terminal', {
                    get: () => constructor,
                    set: cls => { constructor = new Proxy(cls, {construct(target, args) {
                        const instance = Reflect.construct(target, args);
                        window.observedTerminalOptions = instance.options;
                        return instance;
                    }}); },
                    configurable: true
                });
                """, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        config.userContentController.add(events, name: "terminalEvents")
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 360, height: 500), configuration: config)
        #if os(macOS)
        let window = NSWindow(contentRect: web.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(web)
        window.orderFront(nil)
        defer { window.close() }
        #else
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.rootViewController?.view.addSubview(web)
        let previousKeyWindow = scene.keyWindow
        if makeKeyWindow { window.makeKeyAndVisible() }
        else { window.isHidden = false }
        defer {
            window.isHidden = true
            if makeKeyWindow { previousKeyWindow?.makeKey() }
        }
        #endif

        web.loadFileURL(assets.appendingPathComponent("terminal.html"), allowingReadAccessTo: assets)
        await fulfillment(of: [loaded], timeout: 30)
        try await test(web, events)
    }

    @MainActor
    func testBundledTerminalPreservesSplitUTF8AndApplicationCursorMode() async throws {
        try await withBundledTerminal(checkBundledTerminalOutputAndKeys)
    }

    @MainActor
    func testTerminalWebLinksMarkOnlyVisibleWebAddressesAcrossSoftWraps() async throws {
        try await withBundledTerminal { web, events in
            var opened = [String]()
            events.receive = { if $0["type"] as? String == "openURL", let url = $0["url"] as? String { opened.append(url) } }
            let result = try await web.callAsyncJavaScript(#"""
                peerTerminal.setHost(false, true);
                peerTerminal.setGrid(32, 12);
                peerTerminal.setActive(false);
                const marks = () => [...document.querySelectorAll('.terminal-web-links span')];
                const text = '文 https://localhost:3000/settings?x=1。\r\n'
                    + '\x1b]8;;https://hidden.invalid\x07display label\x1b]8;;\x07\r\n'
                    + 'https://u:p@host.test/   file:///tmp/test';
                await peerTerminal.write(btoa(String.fromCharCode(...new TextEncoder().encode(text))));
                const disabled = marks().length;
                peerTerminal.setWebLinksEnabled(true);
                const links = marks();
                const first = links[0].getBoundingClientRect();
                const point = {clientX: first.left + 2, clientY: first.top - 2, button: 0, detail: 1, bubbles: true};
                for (const type of ['mousedown', 'click']) {
                    document.getElementById('terminal').dispatchEvent(new MouseEvent(type, point));
                }
                const cell = parseFloat(links[1].style.width);
                const start = parseFloat(links[0].style.left);
                const width = parseFloat(links[0].style.width);
                peerTerminal.setWebLinksEnabled(false);
                return [disabled, links.length, Math.round(start / (width / 29)), marks().length, cell > 0 ? 1 : 0];
                """#, arguments: [:], in: nil, contentWorld: .page)
            XCTAssertEqual(result as? [Int], [0, 2, 3, 0, 1])
            XCTAssertTrue(opened.isEmpty, "Output and untrusted DOM clicks must never launch a browser")
        }
    }

    @MainActor
    func testTerminalSharedPathLinksRespectTheRootAndDoNotRequireWebLinks() async throws {
        try await withBundledTerminal { web, events in
            var opened = false
            events.receive = { if $0["type"] as? String == "openSharedPath" { opened = true } }
            let result = try await web.callAsyncJavaScript(#"""
                peerTerminal.setHost(false, true);
                peerTerminal.setGrid(72, 20);
                const marks = () => [...document.querySelectorAll('.terminal-web-links span')];
                const escape = String.fromCharCode(27), bell = String.fromCharCode(7);
                const text = [
                    '/Users/me/shared/',
                    '/Users/me/shared/docs/image.png',
                    '"/Users/me/shared/写真 1.png"',
                    'file:///Users/me/shared/first%20draft.pdf',
                    '/Users/me/shared/escaped\\ name.png',
                    '/Users/me/shared-other/image.png',
                    '/Users/me/shared/../secret',
                    'https://example.test/Users/me/shared/image.png',
                    'file://elsewhere/Users/me/shared/image.png',
                    '/private/var/shared/alias.png',
                    '~/shared/docs/image.png',
                    '"~/shared/写真 1.png"',
                    '~/shared/escaped\\ name.png',
                    '\x60~/shared/docs/image.png\x60',
                    '~/shared-other/image.png',
                    '~/shared/../secret',
                    '~other/shared/docs/image.png',
                    '~/',
                    escape + ']8;;file:///Users/me/shared/hidden.png' + bell + 'label' + escape + ']8;;' + bell
                ].join('\r\n');
                await peerTerminal.write(btoa(String.fromCharCode(...new TextEncoder().encode(text))));
                const disabled = marks().length;
                peerTerminal.setSharedPathRoots(['/Users/me/shared', '/private/var/shared']);
                const absolute = marks().length;
                peerTerminal.setSharedPathRoots(['/Users/me/shared', '/private/var/shared'], '/Users/me');
                const links = marks();
                const first = links[0].getBoundingClientRect();
                const point = {clientX: first.left + 2, clientY: first.top - 2, button: 0, detail: 1, bubbles: true};
                for (const type of ['mousedown', 'click']) {
                    document.getElementById('terminal').dispatchEvent(new MouseEvent(type, point));
                }
                peerTerminal.setSharedPathRoots([]);
                return [disabled, absolute, links.length, marks().length];
                """#, arguments: [:], in: nil, contentWorld: .page)
            XCTAssertEqual(result as? [Int], [0, 6, 10, 0])
            XCTAssertFalse(opened)
        }
    }

    @MainActor
    func testBundledTerminalDisplaysSixelOnlyWhileEnabledAndOnlyHostAnswersQueries() async throws {
        try await withBundledTerminal { web, events in
            var replies = [String]()
            events.receive = { message in
                if message["type"] as? String == "reply", let value = message["value"] as? String,
                   let bytes = Data(base64Encoded: value) {
                    replies.append(String(decoding: bytes, as: UTF8.self))
                }
            }
            let result = try await web.callAsyncJavaScript(#"""
                const esc = '\x1b';
                const write = text => peerTerminal.write(btoa(text));
                const sixel = esc + 'P0;1q"1;1;12;6#1;2;100;0;0!12~' + esc + '\\';
                const layer = () => document.querySelector('.xterm-image-layer');
                const paint = () => new Promise(done => requestAnimationFrame(() => requestAnimationFrame(done)));
                const paintedRed = () => {
                    const canvas = layer();
                    if (!canvas) return false;
                    const pixels = canvas.getContext('2d').getImageData(0, 0, 1, 1).data;
                    return pixels[0] === 255 && pixels[1] === 0 && pixels[3] === 255;
                };
                peerTerminal.setHost(true, false);
                peerTerminal.setGrid(32, 12);
                peerTerminal.setActive(false, true);
                await write(sixel);
                await paint();
                const initiallyOff = !layer();
                peerTerminal.setInlineImages(true);
                const deadline = performance.now() + 2000;
                while (!paintedRed() && performance.now() < deadline) {
                    await write(esc + '[H' + sixel);
                    await paint();
                }
                const enabled = paintedRed();
                await write(esc + '[c');
                peerTerminal.setHost(false, true);
                peerTerminal.setActive(true);
                await write(esc + '[c' + esc + '[?1;1S');
                peerTerminal.setInlineImages(false);
                await write(esc + '[H' + sixel);
                await paint();
                return [initiallyOff, enabled, !layer()];
                """#, arguments: [:], in: nil, contentWorld: .page)
            XCTAssertEqual(result as? [Bool], [true, true, true])
            XCTAssertEqual(replies, ["\u{1b}[?62;4;9;22c"])
        }
    }

    @MainActor
    func testTerminalTouchSelectionCopiesOnReleaseAndAfterEachHandleAdjustment() async throws {
        try await withBundledTerminal { web, events in
            let finished = expectation(description: "All selection events arrived")
            var copied: [String] = []
            var copyHistory: [String: [String]] = [:]
            var unintendedActions: [String] = []
            events.receive = { message in
                switch message["type"] as? String {
                case "copySelection":
                    if let text = message["text"] as? String { copied.append(text) }
                case "selectionTestStep":
                    if let step = message["step"] as? String {
                        copyHistory[step] = copied
                        if step == "done" { finished.fulfill() }
                    }
                case "input", "switchTab", "keyboardPreference":
                    unintendedActions.append(message["type"] as? String ?? "")
                default: break
                }
            }
            let value = try await web.callAsyncJavaScript(#"""
                peerTerminal.setHost(false, true);
                peerTerminal.setGrid(30, 12);
                peerTerminal.setActive(false);
                const write = text => peerTerminal.write(btoa(String.fromCharCode(...new TextEncoder().encode(text))));
                const report = step => window.webkit.messageHandlers.terminalEvents.postMessage({
                    type:'selectionTestStep', step
                });
                const paint = () => new Promise(done => requestAnimationFrame(() => requestAnimationFrame(done)));
                // Thirty cells fill the next row, pushing 折 to a soft-wrapped row.
                await write('\r\n\r\nAあ beta gamma\r\n12345678901234567890123456789X折');
                await paint();
                const screen = document.querySelector('.xterm-screen');
                const rect = screen.getBoundingClientRect();
                const pitch = rect.width / 30;
                const point = col => ({x:rect.left + (col + 0.5) * pitch, y:rect.top + 2.5 * rect.height / 12});
                function touch(target, type, {x, y}) {
                    const p = {target, identifier:1, clientX:x, clientY:y, pageX:x, pageY:y};
                    const list = items => Object.assign(items, {item:i => items[i]});
                    const event = new Event(type, {bubbles:true, cancelable:true});
                    Object.defineProperties(event, {
                        touches:{value:list(type === 'touchend' || type === 'touchcancel' ? [] : [p])},
                        changedTouches:{value:list([p])}
                    });
                    target.dispatchEvent(event);
                }
                touch(screen, 'touchstart', point(4));
                await new Promise(done => setTimeout(done, 550));
                touch(screen, 'touchmove', point(7));
                report('dragging');
                touch(screen, 'touchend', point(7));
                await paint();
                const states = [peerTerminal.selectedText()];
                report('firstRelease');
                async function adjust(end, delta, action, rows = 0) {
                    const handle = document.querySelector('[data-selection-handle="' + end + '"]');
                    const bounds = handle?.getBoundingClientRect();
                    if (handle?.hidden || !bounds?.width || !bounds.height) throw new Error('Missing ' + end + ' handle');
                    const start = {x:bounds.left + bounds.width / 2, y:bounds.top + bounds.height / 2};
                    if (document.elementFromPoint(start.x, start.y) !== handle) throw new Error(end + ' handle is covered');
                    const finish = {x:start.x + delta * pitch, y:start.y + rows * rect.height / 12};
                    touch(handle, 'touchstart', start);
                    touch(handle, 'touchmove', finish);
                    touch(handle, action, finish);
                    await paint();
                    states.push(peerTerminal.selectedText());
                }
                await adjust('start', -3, 'touchend');
                await adjust('end', 2, 'touchcancel');
                report('cancelledAdjustment');
                await adjust('end', 6, 'touchend');
                await adjust('end', -12, 'touchend', 2);
                // Output and menu selections can both change xterm's selection without a touch.
                await write('\r\noutput\x1b]52;c;bm90LWNvcGllZA==\x07');
                peerTerminal.selectAll();
                await paint();
                report('done');
                return states;
                """#, arguments: [:], in: nil, contentWorld: .page)
            await fulfillment(of: [finished], timeout: 4)
            let multiline = "あ beta gamma\n12345678901234567890123456789X折"
            XCTAssertEqual(value as? [String], ["beta", "あ beta", "あ beta", "あ beta gamma", multiline])
            XCTAssertEqual(copyHistory["dragging"], [])
            XCTAssertEqual(copyHistory["firstRelease"], ["beta"])
            XCTAssertEqual(copyHistory["cancelledAdjustment"], ["beta", "あ beta"])
            XCTAssertEqual(copyHistory["done"], ["beta", "あ beta", "あ beta gamma", multiline])
            XCTAssertEqual(unintendedActions, [])
        }
    }

    @MainActor
    func testTerminalPastePreservesBracketedModeAndInputPermission() async throws {
        try await withBundledTerminal { web, events in
            let finished = expectation(description: "Paste bytes reached the renderer bridge")
            var bytes = Data()
            events.input = { bytes.append($0) }
            events.receive = { if $0["type"] as? String == "pasteTestDone" { finished.fulfill() } }
            _ = try await web.callAsyncJavaScript(#"""
                peerTerminal.setHost(false, true);
                peerTerminal.setActive(true);
                await peerTerminal.write(btoa('\x1b[?2004h'));
                peerTerminal.paste('一\n二');
                peerTerminal.setActive(false);
                peerTerminal.paste('read-only');
                peerTerminal.setActive(true);
                await peerTerminal.write(btoa('\x1b[?2004l'));
                peerTerminal.paste('plain');
                window.webkit.messageHandlers.terminalEvents.postMessage({type:'pasteTestDone'});
                """#, arguments: [:], in: nil, contentWorld: .page)
            await fulfillment(of: [finished], timeout: 4)
            XCTAssertEqual(String(decoding: bytes, as: UTF8.self), "\u{1b}[200~一\r二\u{1b}[201~plain")
        }
    }

    @MainActor
    func testTerminalTapsKeepKeyboardClosedUntilAnOpenButtonIsPressed() async throws {
        try await withBundledTerminal { web, events in
            var keyboardRequests: [String] = []
            let done = expectation(description: "All tap events reached the bridge")
            events.receive = { message in
                if message["type"] as? String == "keyboardPreference", let mode = message["mode"] as? String {
                    keyboardRequests.append(mode)
                }
                if message["type"] as? String == "tapTestDone" { done.fulfill() }
            }
            let result = try await web.callAsyncJavaScript("""
                const panel = document.getElementById('terminal');
                const textarea = panel.querySelector('.xterm-helper-textarea');
                const waitForSingleTap = () => new Promise(resolve => setTimeout(resolve, 450));
                function tap(time) {
                    const point = {identifier: 1, clientX: 120, clientY: 80};
                    function dispatch(type, touches, changedTouches, stamp) {
                        const event = new Event(type, {bubbles: true, cancelable: true});
                        Object.defineProperties(event, {
                            touches: {value: touches}, changedTouches: {value: changedTouches},
                            timeStamp: {value: stamp}
                        });
                        panel.dispatchEvent(event);
                    }
                    dispatch('touchstart', [point], [], time);
                    dispatch('touchend', [], [point], time + 30);
                }
                peerTerminal.setHost(false, true);
                peerTerminal.setActive(true);
                peerTerminal.restorePhoneKeyboard('closed');
                tap(50);
                panel.dispatchEvent(new PointerEvent('click', {pointerType: 'touch', detail: 1}));
                await waitForSingleTap();
                const stayedClosed = () => document.activeElement !== textarea && textarea.inputMode === 'none' &&
                    document.getElementById('terminal-custom-keys').hidden;
                const afterSingle = stayedClosed();
                tap(1000);
                tap(1100);
                await waitForSingleTap();
                const afterDouble = stayedClosed();
                document.querySelector('#terminal-closed-keys [data-key=OpenSystem]').click();
                const system = textarea.inputMode !== 'none';
                peerTerminal.restorePhoneKeyboard('closed');
                document.querySelector('#terminal-closed-keys [data-key=OpenCustom]').click();
                const custom = textarea.inputMode === 'none' && !document.getElementById('terminal-custom-keys').hidden;
                window.webkit.messageHandlers.terminalEvents.postMessage({type: 'tapTestDone'});
                return {afterSingle, afterDouble, system, custom};
                """, arguments: [:], in: nil, contentWorld: .page)
            await fulfillment(of: [done], timeout: 3)
            XCTAssertEqual(result as? [String: Bool], ["afterSingle": true, "afterDouble": true, "system": true, "custom": true])
            XCTAssertEqual(keyboardRequests, ["system", "custom"])
        }
    }

    @MainActor
    func testTerminalReportsTouchAndDesktopClicksToMouseTrackingApps() async throws {
        try await withBundledTerminal { web, events in
            let done = expectation(description: "Mouse input reached the terminal bridge")
            var input = Data()
            events.input = { input.append($0) }
            events.receive = { if $0["type"] as? String == "clickTestDone" { done.fulfill() } }
            let result = try await web.callAsyncJavaScript(#"""
                const screen = document.querySelector('.xterm-screen');
                function tap() {
                    const rect = screen.getBoundingClientRect();
                    const point = {identifier: 1, clientX: rect.left + 2, clientY: rect.top + 2};
                    for (const type of ['touchstart', 'touchend']) {
                        const event = new Event(type, {bubbles: true, cancelable: true});
                        Object.defineProperties(event, {
                            touches: {value: type === 'touchstart' ? [point] : []},
                            changedTouches: {value: [point]}
                        });
                        screen.dispatchEvent(event);
                    }
                }
                function click() {
                    const rect = screen.getBoundingClientRect();
                    for (const type of ['mousedown', 'mouseup', 'click']) {
                        screen.dispatchEvent(new MouseEvent(type, {bubbles: true, cancelable: true,
                            clientX: rect.left + 2, clientY: rect.top + 2, button: 0,
                            buttons: type === 'mousedown' ? 1 : 0, detail: 1}));
                    }
                }
                peerTerminal.setHost(false, true);
                peerTerminal.setActive(true);
                await peerTerminal.write(btoa('\x1b[?1000h\x1b[?1006h'));
                await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
                tap();
                click(); // Compatibility mouse events must not resend the touch click.
                peerTerminal.setActive(false);
                tap();
                peerTerminal.setActive(true);
                peerTerminal.setDraftOpen(true);
                tap();
                peerTerminal.setDraftOpen(false);
                peerTerminal.setPaneFocused(false, true);
                tap();
                peerTerminal.setPaneFocused(true, true);
                const closed = document.querySelector('.xterm-helper-textarea').inputMode === 'none';
                peerTerminal.setHost(false, false);
                click();
                peerTerminal.setHost(true, false);
                click();
                await peerTerminal.write(btoa('\x1b[?1000l'));
                click();
                window.webkit.messageHandlers.terminalEvents.postMessage({type: 'clickTestDone'});
                return closed;
                """#, arguments: [:], in: nil, contentWorld: .page)
            await fulfillment(of: [done], timeout: 3)
            XCTAssertEqual(result as? Bool, true)
            XCTAssertEqual(String(decoding: input, as: UTF8.self), String(repeating: "\u{1b}[<0;1;1M\u{1b}[<0;1;1m", count: 3))
        }
    }

    #if os(macOS)
    @MainActor
    func testMacCommandClickOpensSharedPathWithoutSendingMouseInput() async throws {
        try await withBundledTerminal { web, events in
            let window = try XCTUnwrap(web.window)
            window.makeKeyAndOrderFront(nil)
            window.makeFirstResponder(web)
            var input = Data()
            events.input = { input.append($0) }
            var opened: [String] = []
            let pathOpened = expectation(description: "Command-click opened the shared path")
            events.receive = { message in
                if message["type"] as? String == "openSharedPath", let path = message["path"] as? String {
                    opened.append(path)
                    pathOpened.fulfill()
                }
            }
            let point = try await web.callAsyncJavaScript(#"""
                peerTerminal.setHost(false, false);
                peerTerminal.setActive(true);
                peerTerminal.setSharedPathRoots(['/Users/me/shared'], '/Users/me');
                await peerTerminal.write(btoa('\x1b[?1000h\x1b[?1006h~/shared/image.png'));
                peerTerminal.showKeyboard();
                await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
                const rect = document.querySelector('.xterm-screen').getBoundingClientRect();
                return [rect.left + 2, rect.top + 2];
                """#, arguments: [:], in: nil, contentWorld: .page)
            let coordinates = try XCTUnwrap(point as? [CGFloat])
            let y = web.isFlipped ? coordinates[1] : web.bounds.height - coordinates[1]
            let location = web.convert(NSPoint(x: coordinates[0], y: y), to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: .command,
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                window.sendEvent(event)
            }
            await fulfillment(of: [pathOpened], timeout: 3)
            XCTAssertEqual(opened, ["/Users/me/shared/image.png"])
            XCTAssertTrue(input.isEmpty)
        }
    }
    #endif

    @MainActor
    func testSharedKeyboardUsesFocusedTerminalModesAndShortcuts() async throws {
        try await withBundledTerminal { web, events in
            var input = Data()
            events.input = { input.append($0) }
            let finished = expectation(description: "Shared keyboard events reached xterm")
            events.receive = { if $0["type"] as? String == "sharedKeysDone" { finished.fulfill() } }
            let state = try await web.callAsyncJavaScript(#"""
                peerTerminal.setHost(false, true);
                peerTerminal.setActive(true);
                peerTerminal.setViewportActive(true);
                peerTerminal.setPaneFocused(true, true);
                peerTerminal.restorePhoneKeyboard('custom');
                const key = peerTerminal.sendSharedKeyboardKey;
                key('d', 'd', ['control']);
                key('leftArrow', null, []);
                await peerTerminal.write(btoa('\x1b[?1h'));
                key('leftArrow', null, []);
                key('tab', null, ['shift']);
                key('', '!', []);
                const hidden = document.getElementById('terminal-keyboard').hidden;
                peerTerminal.toggleSharedKeyboardShortcuts();
                const popup = document.getElementById('shortcut-overlay');
                const visible = !popup.hidden && popup.getBoundingClientRect().height > 0;
                peerTerminal.setDraftOpen(true);
                key('', 'draft', []);
                peerTerminal.setDraftOpen(false);
                peerTerminal.setPaneFocused(false, true);
                key('', 'inactive', []);
                peerTerminal.setPaneFocused(true, false);
                peerTerminal.restorePhoneKeyboard('custom');
                key('', 'single', []);
                const embedded = !document.getElementById('terminal-keyboard').hidden;
                window.webkit.messageHandlers.terminalEvents.postMessage({type: 'sharedKeysDone'});
                return [hidden, visible, embedded];
                """#, arguments: [:], in: nil, contentWorld: .page)
            await fulfillment(of: [finished], timeout: 3)
            XCTAssertEqual(state as? [Bool], [true, true, true])
            XCTAssertEqual(String(decoding: input, as: UTF8.self), "\u{04}\u{1b}[D\u{1b}OD\u{1b}[Z!")
        }
    }

    @MainActor
    func testTerminalPasteKeyUsesTheVisibleSlotBesideTheMicrophone() async throws {
        try await withBundledTerminal { web, events in
            var frames = [String: [String: CGFloat]]()
            var lastFrame: [String: CGFloat]?
            let complete = expectation(description: "Keyboard paste slot updates reached the native bridge")
            events.receive = { message in
                switch message["type"] as? String {
                case "pasteKeyFrame":
                    lastFrame = message.compactMapValues { ($0 as? NSNumber).map { CGFloat($0.doubleValue) } }
                case "checkPasteFrame":
                    guard let step = message["step"] as? String else { return }
                    frames[step] = lastFrame
                    if step == "readOnly" { complete.fulfill() }
                default: break
                }
            }
            let positions = try await web.callAsyncJavaScript(#"""
                const paint = () => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
                const check = async (step, row) => {
                    await paint();
                    window.webkit.messageHandlers.terminalEvents.postMessage({type:'checkPasteFrame', step});
                    if (!row) return {};
                    const mic = row.querySelector('[data-key="Dictation"]');
                    const slot = mic.nextElementSibling;
                    if (slot.dataset.key !== 'Paste') throw new Error('Missing paste beside microphone');
                    const box = slot.getBoundingClientRect();
                    return {x:box.x, y:box.y, width:box.width, height:box.height};
                };
                peerTerminal.setHost(false, true);
                peerTerminal.setActive(true);
                peerTerminal.setKeyboardGeometry(375, 812, 0, 0, 34);
                const closed = document.getElementById('terminal-closed-keys');
                const accessory = document.getElementById('keys');
                const first = await check('closed', closed);
                closed.querySelector('[data-key="OpenSystem"]').click();
                peerTerminal.setKeyboardVisible(true);
                const system = await check('system', accessory);
                peerTerminal.setActive(false);
                await check('readOnly');
                return {closed:first, system};
                """#, arguments: [:], in: nil, contentWorld: .page)
            await fulfillment(of: [complete], timeout: 3)
            let expected = try XCTUnwrap(positions as? [String: [String: CGFloat]])
            for step in ["closed", "system"] {
                let frame = try XCTUnwrap(frames[step], step)
                for key in ["x", "y", "width", "height"] {
                    XCTAssertEqual(try XCTUnwrap(frame[key]), try XCTUnwrap(expected[step]?[key]), accuracy: 1, step + " " + key)
                }
                XCTAssertGreaterThan(try XCTUnwrap(frame["width"]), 16)
            }
            XCTAssertEqual(frames["readOnly"]?["width"], 0)
            XCTAssertEqual(frames["readOnly"]?["height"], 0)
        }
    }

    @MainActor
    func testOversizedSharedGridKeepsItsFontAndCanPanToTheBottomRight() async throws {
        try await withBundledTerminal { web, _ in
            let result = try await web.callAsyncJavaScript(#"""
                const viewport = document.querySelector('.terminal-viewport');
                const panel = document.getElementById('terminal');
                const lines = document.querySelector('.xterm-rows');
                const nextPaint = () => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
                peerTerminal.setHost(false, false);
                peerTerminal.setAppearance(15, '#e3e9e8', '#101416');
                peerTerminal.setGrid(96, 36, true);
                await peerTerminal.write(btoa('\x1b[36;86HBOTTOMRIGHT'));
                await nextPaint();
                const gridBefore = peerTerminal.serialize();
                viewport.scrollLeft = viewport.scrollTop = 0;
                const pan = (x, y) => viewport.dispatchEvent(new WheelEvent('wheel', {deltaX:x, deltaY:y, cancelable:true}));
                pan(10000, 0);
                pan(0, 10000);
                const panned = viewport.scrollLeft > 0 && viewport.scrollTop > 0;
                const edge = lines.lastElementChild.getBoundingClientRect();
                const visible = viewport.getBoundingClientRect();
                const lastRowVisible = edge.bottom <= visible.bottom + 1 && edge.top >= visible.top - 1;
                const noReflow = gridBefore === peerTerminal.serialize();
                return {
                    shared: panel.classList.contains('shared-viewport'), panned, lastRowVisible, noReflow,
                    font: parseFloat(getComputedStyle(lines).fontSize), rows: lines.childElementCount,
                    hasLastValue: lines.lastElementChild.textContent.includes('BOTTOMRIGHT')
                };
                """#, arguments: [:], in: nil, contentWorld: .page)
            let state = try XCTUnwrap(result as? [String: Any])
            for key in ["shared", "panned", "lastRowVisible", "noReflow", "hasLastValue"] {
                XCTAssertEqual(state[key] as? Bool, true, key)
            }
            XCTAssertEqual(state["font"] as? Double, 15)
            XCTAssertEqual(state["rows"] as? Int, 36)
        }
    }

    @MainActor
    func testTouchTerminalScrollsHistoryInRegularAndSharedViews() async throws {
        try await withBundledTerminal { web, events in
            #if os(iOS)
            web.scrollView.isScrollEnabled = false
            #endif
            var unintendedActions = [String]()
            events.receive = { message in
                if let type = message["type"] as? String, ["input", "switchTab", "keyboardPreference", "copySelection"].contains(type) {
                    unintendedActions.append(type)
                }
            }
            let result = try await web.callAsyncJavaScript(#"""
                const panel = document.getElementById('terminal');
                const lines = panel.querySelector('.xterm-rows');
                const nextPaint = () => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
                const firstLine = () => parseInt(lines.firstElementChild.textContent.replace(/^line /, ''), 10);
                function drag(distance) {
                    const start = {identifier: 1, clientX: 120, clientY: 180, pageX: 120, pageY: 180};
                    const end = {...start, clientY: 180 + distance, pageY: 180 + distance};
                    const time = performance.now();
                    function touch(type, points, changed, elapsed) {
                        const event = new Event(type, {bubbles: true, cancelable: true});
                        const list = values => Object.assign(values, {item: index => values[index]});
                        Object.defineProperties(event, {
                            touches: {value: list(points)}, changedTouches: {value: list(changed)},
                            timeStamp: {value: time + elapsed}
                        });
                        panel.dispatchEvent(event);
                        return event.defaultPrevented;
                    }
                    touch('touchstart', [start], [start], 0);
                    const handled = touch('touchmove', [end], [end], 200);
                    touch('touchend', [], [end], 320);
                    return handled;
                }
                peerTerminal.setHost(false, true);
                const results = [];
                for (const shared of [false, true]) {
                    peerTerminal.setActive(!shared);
                    peerTerminal.setGrid(30, 10, shared);
                    await peerTerminal.write(btoa('\x1b[2J\x1b[H' + Array.from({length: 80}, (_, i) => `line ${i + 1}`).join('\r\n')));
                    await nextPaint();
                    const latest = firstLine();
                    const handledDown = drag(132);
                    await nextPaint();
                    const older = firstLine();
                    const handledUp = drag(-132);
                    await nextPaint();
                    results.push({latest, older, returned: firstLine(), handledDown, handledUp});
                }
                return results;
                """#, arguments: [:], in: nil, contentWorld: .page)
            let states = try XCTUnwrap(result as? [[String: Any]])
            XCTAssertEqual(states.count, 2)
            for state in states {
                XCTAssertEqual(state["handledDown"] as? Bool, true)
                XCTAssertEqual(state["handledUp"] as? Bool, true)
                XCTAssertLessThan(try XCTUnwrap(state["older"] as? Int), try XCTUnwrap(state["latest"] as? Int))
                XCTAssertEqual(state["returned"] as? Int, state["latest"] as? Int)
            }
            XCTAssertTrue(unintendedActions.isEmpty)
        }
    }

    @MainActor
    func testTouchTerminalInertiaUsesSwipeSpeedAndStopsOnNewTouch() async throws {
        try await withBundledTerminal { web, events in
            #if os(iOS)
            web.scrollView.isScrollEnabled = false
            #endif
            let complete = expectation(description: "All inertia touch events crossed the script message bridge")
            var unintendedActions: [String] = []
            events.receive = { message in
                guard let type = message["type"] as? String else { return }
                if type == "inertiaTestComplete" { complete.fulfill() }
                if ["input", "switchTab", "keyboardPreference", "copySelection"].contains(type) { unintendedActions.append(type) }
            }
            let result = try await web.callAsyncJavaScript(#"""
                const panel = document.getElementById('terminal');
                const lines = panel.querySelector('.xterm-rows');
                const position = () => {
                    const line = /^line (\d+)/.exec(lines.firstElementChild?.textContent ?? '');
                    if (!line) throw Error('The fixture has no visible numbered terminal history');
                    return Number(line[1]);
                };
                async function paint(count) {
                    for (let i = 0; i < count; i++) await new Promise(requestAnimationFrame);
                }
                function touch(type, points, changed, time) {
                    const event = new Event(type, {bubbles: true, cancelable: true});
                    const list = values => Object.assign(values, {item: index => values[index]});
                    Object.defineProperties(event, {
                        touches: {value: list(points)}, changedTouches: {value: list(changed)}, timeStamp: {value: time}
                    });
                    panel.dispatchEvent(event);
                    return event.defaultPrevented;
                }
                const start = {identifier: 1, clientX: 120, clientY: 180, pageX: 120, pageY: 180};
                function touchToBrake() {
                    const point = {...start, identifier: 2};
                    touch('touchstart', [point], [point], performance.now());
                    return type => touch(type, [], [point], performance.now());
                }
                async function swipe(interval, stopAfterRelease = false) {
                    touchToBrake()('touchcancel');
                    peerTerminal.scrollToBottom();
                    await paint(2);
                    const before = position(), time = Math.max(0, performance.now() - 4 * interval);
                    touch('touchstart', [start], [start], time);
                    let end;
                    for (let i = 1; i <= 4; i++) {
                        end = {...start, clientY: start.clientY + 33 * i, pageY: start.pageY + 33 * i};
                        touch('touchmove', [end], [end], time + interval * i);
                    }
                    await paint(2);
                    const atRelease = position();
                    touch('touchend', [], [end], time + 4 * interval + 4);
                    await paint(5);
                    const afterRelease = position();
                    const endBrake = stopAfterRelease ? touchToBrake() : null;
                    await paint(2);
                    const afterTouch = position();
                    await paint(7);
                    const afterGlide = position();
                    const releaseConsumed = endBrake?.('touchend');
                    if (endBrake) panel.dispatchEvent(new MouseEvent('click', {bubbles: true, detail: 1}));
                    return {dragLines: before - atRelease, glideLines: atRelease - afterGlide,
                            movedBeforeTouch: afterRelease < atRelease,
                            stopped: afterTouch === afterGlide && releaseConsumed};
                }

                peerTerminal.setHost(false, true);
                const results = [];
                for (const shared of [false, true]) {
                    peerTerminal.setActive(!shared);
                    peerTerminal.setGrid(30, 10, shared);
                    const history = Array.from({length: 240}, (_, i) => `line ${i + 1}`).join('\r\n');
                    await peerTerminal.write(btoa('\x1b[2J\x1b[H' + history));
                    const slow = await swipe(180);
                    const fast = await swipe(16);
                    const interrupted = await swipe(16, true);
                    results.push({sameDrag: slow.dragLines > 0 && slow.dragLines === fast.dragLines,
                                  fasterGlide: fast.glideLines > slow.glideLines,
                                  stopsOnTouch: interrupted.movedBeforeTouch && interrupted.stopped});
                }
                window.webkit.messageHandlers.terminalEvents.postMessage({type: 'inertiaTestComplete'});
                return results;
                """#, arguments: [:], in: nil, contentWorld: .page)
            await fulfillment(of: [complete], timeout: 3)
            let states = try XCTUnwrap(result as? [[String: Bool]])
            XCTAssertEqual(states.count, 2)
            for (index, state) in states.enumerated() {
                let mode = index == 0 ? "Regular viewport" : "Shared viewport"
                for key in ["sameDrag", "fasterGlide", "stopsOnTouch"] {
                    XCTAssertEqual(state[key], true, "\(mode): \(key)")
                }
            }
            XCTAssertTrue(unintendedActions.isEmpty)
        }
    }

    @MainActor
    func testTouchDeliversTUIWheelAtOriginalCellOnlyWhileInputIsAllowed() async throws {
        try await withBundledTerminal { web, events in
            let done = expectation(description: "All wheel input crossed the WebKit bridge")
            var phase = ""
            var inputByPhase: [String: Data] = [:]
            events.receive = { message in
                if let next = message["wheelPhase"] as? String {
                    phase = next
                    if next == "done" { done.fulfill() }
                }
            }
            events.input = { bytes in inputByPhase[phase, default: Data()].append(bytes) }
            _ = try await web.callAsyncJavaScript(#"""
                peerTerminal.setHost(false, true);
                peerTerminal.setActive(true);
                peerTerminal.setGrid(30, 16);
                const write = text => peerTerminal.write(btoa(text));
                const mouseApp = '\x1b[?1049h\x1b[?1000h\x1b[?1006h';
                const shell = '\x1b[?1006l\x1b[?1000l\x1b[?1049l';
                const phase = name => window.webkit.messageHandlers.terminalEvents.postMessage({type:'test', wheelPhase:name});
                async function paint(count) {
                    for (let i = 0; i < count; i++) await new Promise(requestAnimationFrame);
                }
                await write(mouseApp);
                await paint(2);
                const screen = document.querySelector('.xterm-screen');
                const rect = screen.getBoundingClientRect();
                const rowHeight = rect.height / 16;
                const x = rect.left + 8.5 * rect.width / 30;
                const y = rect.top + 6.5 * rowHeight;
                function swipe(direction, fast = false) {
                    const time = performance.now();
                    const interval = fast ? 16 : 90;
                    function touch(type, step, elapsed) {
                        const clientY = y + direction * step * rowHeight;
                        const point = {identifier: 1, clientX: x, clientY, pageX: x, pageY: clientY};
                        const list = points => Object.assign(points, {item: i => points[i]});
                        const event = new Event(type, {bubbles:true, cancelable:true});
                        Object.defineProperties(event, {
                            touches: {value:list(type === 'touchend' ? [] : [point])},
                            changedTouches: {value:list([point])},
                            timeStamp: {value:time + elapsed}
                        });
                        screen.dispatchEvent(event);
                    }
                    touch('touchstart', 0, 0);
                    for (let step = 1; step <= 4; step++) touch('touchmove', step, step * interval);
                    touch('touchend', 4, 4 * interval + (fast ? 2 : 140));
                }
                phase('wheelUp'); swipe(1);
                phase('wheelDown'); swipe(-1);
                phase('fling'); swipe(1, true);
                phase('coast'); await paint(7);
                await write(shell);
                phase('shell'); await paint(8); swipe(1);
                peerTerminal.setAppearance(13, '#e3e9e8', '#101416', {scrollback:0});
                phase('noHistory'); swipe(1); swipe(-1);
                await write('\x1b[?1049h');
                phase('physicalWheel'); screen.dispatchEvent(new WheelEvent('wheel', {
                    bubbles:true, cancelable:true, deltaMode:WheelEvent.DOM_DELTA_LINE, deltaY:-1, clientX:x, clientY:y
                }));
                phase('alternateFlick'); swipe(1);
                await write('\x1b[?1049l');
                await write(mouseApp);
                peerTerminal.setActive(false);
                phase('readOnly'); swipe(-1, true); await paint(8);
                phase('done');
                return true;
                """#, arguments: [:], in: nil, contentWorld: .page)
            await fulfillment(of: [done], timeout: 3)
            for (phase, direction) in [("wheelUp", 64), ("wheelDown", 65), ("fling", 64), ("coast", 64)] {
                let text = String(decoding: inputByPhase[phase] ?? Data(), as: UTF8.self)
                let wheel = "\u{1b}[<\(direction);9;7M"
                XCTAssertFalse(text.isEmpty, phase)
                XCTAssertEqual(text.replacingOccurrences(of: wheel, with: ""), "", phase)
            }
            XCTAssertNil(inputByPhase["shell"], "A finished TUI's flick must not send input to the shell")
            XCTAssertNil(inputByPhase["noHistory"], "Disabling shell history must not turn a flick into arrow keys")
            for phase in ["physicalWheel", "alternateFlick"] {
                let text = String(decoding: inputByPhase[phase] ?? Data(), as: UTF8.self)
                XCTAssertFalse(text.isEmpty, phase)
                XCTAssertEqual(text.replacingOccurrences(of: "\u{1b}[A", with: ""), "", phase)
            }
            XCTAssertNil(inputByPhase["readOnly"], "A viewer without input access can only scroll locally")
        }
    }

    @MainActor
    func testTerminalKeyboardSwitchesKeepOneInputEditorAndUseTheSameClosedRow() async throws {
        try await withBundledTerminal { web, events in
            var bytes = Data()
            let returnKey = expectation(description: "Return completes input from the closed row")
            events.input = { input in
                bytes.append(input)
                if input.last == 0x0d { returnKey.fulfill() }
            }
            let result = try await web.callAsyncJavaScript("""
                peerTerminal.setHost(false, true);
                peerTerminal.setActive(true);
                peerTerminal.setKeyboardGeometry(390, 844, 0, 0, 34);
                const field = document.querySelector('.xterm-helper-textarea');
                const accessory = document.getElementById('keys');
                const closed = document.getElementById('terminal-closed-keys');
                const custom = document.getElementById('terminal-custom-keys');
                const click = (root, name) => root.querySelector('[data-key="' + name + '"]').click();
                const closedKeys = () => [...closed.querySelectorAll('button')].map(key => key.dataset.key).join();
                const before = closedKeys();
                const visible = item => getComputedStyle(item).display !== 'none' && item.getClientRects().length > 0;
                click(closed, 'OpenCustom');
                const customFocus = document.activeElement === field && field.inputMode === 'none';
                const customOnly = visible(custom) && !visible(closed) && !visible(accessory);
                const keyFont = element => {
                    const style = getComputedStyle(element);
                    return style.fontFamily + '/' + style.fontWeight;
                };
                const customFont = keyFont(custom.querySelector('[data-key="q"]'));
                const matchingKeyFonts = [closed, accessory].every(
                    row => keyFont(row.querySelector('button')) === customFont);
                const portraitCompact = custom.dataset.full === 'false';
                peerTerminal.setKeyboardVisible(false); // delayed hide from UIKit
                peerTerminal.setKeyboardGeometry(844, 390, 44, 44, 21);
                const rotated = visible(custom) && custom.dataset.full === 'false';
                peerTerminal.setCustomKeyboardPreferences(true, true);
                const liveSettings = visible(custom) && custom.dataset.full === 'true';
                // A hardware key still reaches xterm with the custom rows visible.
                field.dispatchEvent(new InputEvent('input', {inputType:'insertText', data:'b', bubbles:true}));
                // The custom layout already owns the focused editor; keep it
                // focused until System replaces its inputmode on pointerup.
                const system = custom.querySelector('[data-key="System"]');
                const switchTouch = {pointerId:20, pointerType:'touch', bubbles:true, cancelable:true};
                const keptEditor = !system.dispatchEvent(new PointerEvent('pointerdown', switchTouch)) &&
                    document.activeElement === field;
                system.dispatchEvent(new PointerEvent('pointerup', switchTouch));
                peerTerminal.setKeyboardVisible(true);
                const systemOnly = visible(accessory) && !visible(custom) && !visible(closed) &&
                    document.activeElement === field && field.inputMode !== 'none';
                const prefix = field.value;
                field.dispatchEvent(new CompositionEvent('compositionstart', {bubbles:true}));
                field.dispatchEvent(new CompositionEvent('compositionupdate', {data:sample, bubbles:true}));
                field.value = prefix + sample;
                field.dispatchEvent(new InputEvent('input', {
                    inputType:'insertText', data:sample, isComposing:true, bubbles:true
                }));
                await new Promise(done => setTimeout(done, 10));
                field.dispatchEvent(new CompositionEvent('compositionend', {data:sample, bubbles:true}));
                await new Promise(done => setTimeout(done, 10));
                click(accessory, 'keyboard');
                peerTerminal.setKeyboardVisible(false);
                const closedFromSystem = visible(closed) && !visible(custom) && !visible(accessory);
                click(closed, 'OpenCustom');
                click(custom, 'Hide');
                const sameClosed = visible(closed) && !visible(custom) && !visible(accessory) && before === closedKeys();
                // Reopening the IME after a blur requires the default click. A
                // prevented pointerdown can leave a focused editor and no keyboard.
                const openIME = closed.querySelector('[data-key="OpenSystem"]');
                const pointer = {pointerId:21, pointerType:'touch', bubbles:true, cancelable:true};
                const defaultAllowed = openIME.dispatchEvent(new PointerEvent('pointerdown', pointer));
                openIME.dispatchEvent(new PointerEvent('pointerup', pointer));
                const waitedForClick = document.activeElement !== field;
                openIME.dispatchEvent(new PointerEvent('click', {...pointer, detail:1}));
                const reopened = document.activeElement === field && field.inputMode !== 'none';
                peerTerminal.setKeyboardVisible(true);
                const customSwitch = accessory.querySelector('[data-key="OpenCustom"]');
                const adjacentSwitch = customSwitch.previousElementSibling?.dataset.key === 'keyboard';
                customSwitch.click();
                peerTerminal.setKeyboardVisible(false);
                const directlySwitched = visible(custom) && !visible(accessory) && !visible(closed) &&
                    document.activeElement === field && field.inputMode === 'none';
                const globeIcons = [system, openIME].every(key => key.querySelector('svg[aria-hidden="true"]'));
                click(custom, 'System');
                peerTerminal.setKeyboardVisible(true);
                click(accessory, 'keyboard');
                peerTerminal.setKeyboardVisible(false);
                click(closed, 'Tab');
                click(closed, 'ShiftTab');
                click(closed, 'Enter');
                const terminalDefaults = before ===
                    'OpenCustom,OpenSystem,Dictation,Paste,Esc,Tab,ShiftTab,Left,Down,Up,Right,Enter';
                return {customFocus, customOnly, matchingKeyFonts, portraitCompact, rotated, liveSettings, terminalDefaults,
                        keptEditor, systemOnly, closedFromSystem, sameClosed, defaultAllowed, waitedForClick,
                        reopened, adjacentSwitch, directlySwitched, globeIcons};
                """, arguments: ["sample": JapaneseSample.text("country.language")], in: nil, contentWorld: .page)
            await fulfillment(of: [returnKey], timeout: 3)
            let states = try XCTUnwrap(result as? [String: Bool])
            for (check, passed) in states { XCTAssertTrue(passed, check) }
            XCTAssertEqual(String(decoding: bytes, as: UTF8.self), "b" + JapaneseSample.text("country.language") + "\t\u{1b}[Z\r")
        }
    }

    #if os(macOS)
    @MainActor
    func testPhoneAccessoryKeystrokesReachCatVOnMacPTY() async throws {
        try await withBundledTerminal { web, events in
            let shell = ShellHost()
            defer { shell.stop() }
            let ready = expectation(description: "Shell ready for cat -v")
            let printed = expectation(description: "cat -v printed Shift+Tab, Meta+B and two Ctrl chords on one line")
            var output = Data()
            var awaitingReady = true, awaitingLine = true
            shell.onOutput = { chunk in
                output.append(chunk)
                let text = String(decoding: output, as: UTF8.self)
                if awaitingReady && text.contains("CATREADY\r\n") {
                    awaitingReady = false
                    ready.fulfill()
                }
                if awaitingLine && text.contains("^[[Z^[b^A^E\r\n") {
                    awaitingLine = false
                    printed.fulfill()
                }
            }
            try shell.launch(in: FileManager.default.temporaryDirectory, environment: [
                "SHELL": "/bin/sh", "PATH": "/usr/bin:/bin", "ENV": "/dev/null", "HISTFILE": "/dev/null"
            ])
            try shell.open(columns: 80, rows: 24)
            try shell.write(Data("stty -echo; printf '\\n%s%s\\n' CAT READY; exec /bin/cat -v\n".utf8))
            await fulfillment(of: [ready], timeout: 5)
            events.input = { bytes in
                do { try shell.write(bytes) } catch { XCTFail("Writing to PTY: \(error)") }
            }
            _ = try await web.evaluateJavaScript("""
                (() => {
                    peerTerminal.setHost(false, true);
                    peerTerminal.setActive(true);
                    peerTerminal.setKeyboardVisible(false);
                    const key = name => document.querySelector('[data-key="' + name + '"]');
                    const type = data => document.querySelector('.xterm-helper-textarea').dispatchEvent(
                        new InputEvent('input', {data, inputType: 'insertText', bubbles: true}));
                    key('backtab').click();
                    key('alt').click(); type('b');
                    key('ctrl').click(); key('ctrl').click(); type('a'); type('e');
                    key('ctrl').click();
                    document.querySelector('button[data-pinned]:not([hidden])').click();
                    return true;
                })()
                """)
            await fulfillment(of: [printed], timeout: 5)
        }
    }

    @MainActor
    func testFindInScrollbackSearchesOffscreenAndKeepsShellInputUntouched() async throws {
        try await withBundledTerminal { web, events in
            var shellInput = Data()
            events.input = { shellInput.append($0) }
            let lines = ["Start of café sample"] + (0..<150).map { "line " + String($0) } + ["JIKA last line"]
            let report: Any? = try await web.callAsyncJavaScript("""
                await peerTerminal.write(output);
                return [peerTerminal.findText("café sample", false, true),
                        peerTerminal.findText("JIKA last line", true, false),
                        peerTerminal.findText("no such row", false, false)];
                """, arguments: ["output": Data(lines.joined(separator: "\r\n").utf8).base64EncodedString()],
                in: nil, contentWorld: .page)
            XCTAssertEqual(report as? [Bool], [true, true, false])
            XCTAssertTrue(shellInput.isEmpty)
        }
    }
    #endif

    @MainActor
    func testCustomKeyboardGesturesReachTerminalAndCatV() async throws {
        try await withBundledTerminal(makeKeyWindow: true) { web, events in
            var stages = [String: Data]()
            var received = Data()
            let allInputs = expectation(description: "All key events were processed")
            #if os(macOS)
            let shell = ShellHost()
            defer { shell.stop() }
            let ready = expectation(description: "cat -v is ready")
            let gesturesPrinted = expectation(description: "cat -v prints the custom keyboard chords and flicks")
            var output = Data()
            var awaitsReady = true, awaitsLine = true
            shell.onOutput = { chunk in
                output.append(chunk)
                let text = String(decoding: output, as: UTF8.self)
                if awaitsReady && text.contains("CATREADY\r\n") {
                    awaitsReady = false
                    ready.fulfill()
                }
                if awaitsLine && text.contains("^[[Z^[b^Ab^A^A^E1!!!,\r\n") {
                    awaitsLine = false
                    gesturesPrinted.fulfill()
                }
            }
            try shell.launch(in: FileManager.default.temporaryDirectory, environment: [
                "SHELL": "/bin/sh", "PATH": "/usr/bin:/bin", "ENV": "/dev/null", "HISTFILE": "/dev/null"
            ])
            try shell.open(columns: 90, rows: 24)
            try shell.write(Data("stty -echo; printf '\\n%s%s\\n' CAT READY; exec /bin/cat -v\n".utf8))
            await fulfillment(of: [ready], timeout: 5)
            #endif
            events.input = { bytes in
                received.append(bytes)
                #if os(macOS)
                do { try shell.write(bytes) } catch { XCTFail("Writing to PTY: \(error)") }
                #endif
            }
            events.receive = { body in
                if let stage = body["customKeyboardStage"] as? String {
                    stages[stage] = received
                    received.removeAll()
                    if stage == "end" { allInputs.fulfill() }
                }
            }
            let result = try await web.callAsyncJavaScript(#"""
                peerTerminal.setHost(false, true);
                peerTerminal.setActive(true);
                peerTerminal.setKeyboardGeometry(390, 844, 0, 0, 34);
                peerTerminal.setCustomKeyboardPreferences(false, false);
                document.querySelector('#terminal-closed-keys [data-key=OpenCustom]').click();
                const custom = document.getElementById('terminal-custom-keys');
                const key = name => [...custom.querySelectorAll('button')].find(b => b.dataset.key === name);
                const click = name => key(name).click();
                const pause = ms => new Promise(resolve => setTimeout(resolve, ms));
                const mark = stage => window.webkit.messageHandlers.terminalEvents.postMessage(
                    {type: 'test', customKeyboardStage: stage});
                function pointer(name, type, id = 1, dy = 0) {
                    key(name).dispatchEvent(new PointerEvent(type, {
                        button: 0, pointerId: id, pointerType: 'touch', clientY: 80 + dy, bubbles: true, cancelable: true
                    }));
                }
                function flick(name, dy) {
                    pointer(name, 'pointerdown');
                    pointer(name, 'pointermove', 1, dy);
                    pointer(name, 'pointerup', 1, dy);
                }
                flick('Tab', -30);
                flick('Ctrl', -30); click('b');
                pointer('Ctrl', 'pointerdown', 5);
                pointer('a', 'pointerdown', 6);
                pointer('Ctrl', 'pointerup', 5);
                pointer('a', 'pointerup', 6); click('b');
                click('Ctrl'); click('a');
                click('Ctrl'); click('Ctrl'); click('a'); click('e');
                const didLock = key('Ctrl').dataset.locked === 'true';
                click('Ctrl');
                flick('q', -30); flick('q', 30);
                peerTerminal.setCustomKeyboardPreferences(true, false);
                flick('q', -30);
                click('Shift'); click('1'); flick('k', -30);
                click('Shift'); click('Enter');
                mark('line');
                click('Shift'); click('Tab'); click('Shift'); click('z');
                await peerTerminal.write(btoa('\x1b[?1h'));
                flick('Left', 30); click('Right'); flick('Down', 30);
                mark('navigation');
                pointer('a', 'pointerdown'); await pause(650); mark('beforeDefaultDelay');
                await pause(650); pointer('a', 'pointerup');
                await pause(120); mark('repeat');
                peerTerminal.setCustomKeyboardPreferences(true, false, 100);
                pointer('Shift', 'pointerdown', 4); pointer('a', 'pointerdown');
                await pause(300); mark('heldRepeat');
                pointer('Shift', 'pointerup', 4);
                await pause(180); pointer('a', 'pointerup'); mark('releasedShift');
                pointer('Enter', 'pointerdown'); await pause(470); pointer('Enter', 'pointerup');
                mark('single');
                pointer('Ctrl', 'pointerdown'); pointer('a', 'pointerdown', 2);
                peerTerminal.setActive(false); peerTerminal.setActive(true);
                await pause(460); pointer('Ctrl', 'pointerup'); pointer('a', 'pointerup', 2);
                click('a'); mark('end');
                return didLock;
                """#, arguments: [:], in: nil, contentWorld: .page)
            await fulfillment(of: [allInputs], timeout: 5)
            XCTAssertEqual(result as? Bool, true)
            XCTAssertEqual(stages["line"], Data("\u{1b}[Z\u{1b}b\u{01}b\u{01}\u{01}\u{05}1!!!,\n".utf8))
            XCTAssertEqual(stages["navigation"], Data("\u{1b}[ZZ\u{1b}OH\u{1b}OC\u{1b}[6~".utf8))
            XCTAssertEqual(stages["beforeDefaultDelay"], Data())
            let repeated = try XCTUnwrap(stages["repeat"])
            XCTAssertGreaterThan(repeated.count, 1)
            XCTAssertTrue(repeated.allSatisfy { $0 == 0x61 })
            for (stage, byte) in [("heldRepeat", UInt8(0x41)), ("releasedShift", UInt8(0x61))] {
                let inputs = try XCTUnwrap(stages[stage], stage)
                XCTAssertFalse(inputs.isEmpty, stage)
                XCTAssertTrue(inputs.allSatisfy { $0 == byte }, stage)
            }
            XCTAssertEqual(stages["single"], Data([0x0d]))
            XCTAssertEqual(stages["end"], Data([0x61]))
            #if os(macOS)
            await fulfillment(of: [gesturesPrinted], timeout: 5)
            #endif
        }
    }

    @MainActor
    func testCompactCursorAndPagePadsSendNavigationToTerminal() async throws {
        try await withBundledTerminal(makeKeyWindow: true) { web, events in
            var received = Data()
            var stages = [String: Data]()
            let complete = expectation(description: "Navigation input reached the terminal bridge")
            events.input = { received.append($0) }
            events.receive = { body in
                guard let stage = body["padStage"] as? String else { return }
                stages[stage] = received
                received.removeAll()
                if stage == "released" { complete.fulfill() }
            }
            let report = try await web.callAsyncJavaScript(#"""
                peerTerminal.setHost(false, true);
                peerTerminal.setActive(true);
                peerTerminal.setKeyboardGeometry(390, 844, 0, 0, 34);
                peerTerminal.setCustomKeyboardPreferences(false, false, 100);
                document.querySelector('#terminal-closed-keys [data-key=OpenCustom]').click();
                const custom = document.getElementById('terminal-custom-keys');
                const find = key => custom.querySelector('[data-key="' + key + '"]');
                const cursor = find('CursorPad'), page = find('PagePad'), enter = find('Enter');
                const pause = ms => new Promise(resolve => setTimeout(resolve, ms));
                const mark = padStage => window.webkit.messageHandlers.terminalEvents.postMessage({type:'test', padStage});
                let origin;
                function pointer(key, type, dx = 0, dy = 0) {
                    if (type === 'pointerdown') {
                        const rect = key.getBoundingClientRect();
                        origin = {x:rect.left + rect.width / 2, y:rect.top + rect.height / 2};
                    }
                    key.dispatchEvent(new PointerEvent(type, {
                        pointerId:1, pointerType:'touch', button:0, bubbles:true, cancelable:true,
                        clientX:origin.x + dx, clientY:origin.y + dy
                    }));
                }
                function flick(key, dx, dy) {
                    pointer(key, 'pointerdown');
                    pointer(key, 'pointermove', dx, dy);
                    pointer(key, 'pointerup', dx, dy);
                }
                flick(cursor, 2, 1); flick(page, 0, 0); mark('neutral');
                for (const [x,y] of [[0,-30], [0,30], [-30,0], [30,0]]) flick(cursor, x, y);
                mark('normal');
                await peerTerminal.write(btoa('\x1b[?1h'));
                find('Ctrl').click();
                flick(cursor, -30, 0);
                flick(cursor, 0, -30);
                for (const [x,y] of [[0,-30], [0,30], [-30,0], [30,0]]) flick(page, x, y);
                mark('application');
                pointer(cursor, 'pointerdown'); pointer(cursor, 'pointermove', 30);
                const preview = cursor.dataset.preview === '→' && enter.dataset.flickPreview === '→';
                const previewWidth = cursor.querySelector('.key-flick-preview')?.getBoundingClientRect().width;
                const oneKey = Math.abs(previewWidth - cursor.getBoundingClientRect().width) < 1 &&
                    enter.getBoundingClientRect().width > previewWidth * 1.9;
                await pause(300);
                mark('repeat');
                pointer(cursor, 'pointermove'); // Back to the neutral zone while still touching.
                const cleared = !cursor.dataset.preview && !enter.dataset.flickPreview;
                await pause(120);
                pointer(cursor, 'pointerup');
                pointer(cursor, 'pointerdown'); pointer(cursor, 'pointermove', 30);
                pointer(cursor, 'pointercancel');
                await pause(500);
                mark('cancelled');
                const letter = find('w');
                pointer(letter, 'pointerdown'); pointer(letter, 'pointermove', 0, 30);
                await pause(300); mark('symbolRepeat');
                pointer(letter, 'pointermove', 0, -30);
                await pause(300); mark('numberRepeat');
                pointer(letter, 'pointerup', 0, -30);
                await pause(160); mark('afterLetter');
                pointer(page, 'pointerdown'); pointer(page, 'pointermove', 0, -30);
                await pause(300); mark('pageRepeat');
                pointer(page, 'pointerup', 0, -30);
                await pause(160);
                mark('released');
                return {preview, oneKey, cleared};
                """#, arguments: [:], in: nil, contentWorld: .page)
            await fulfillment(of: [complete], timeout: 5)
            XCTAssertEqual(report as? [String: Bool], ["preview": true, "oneKey": true, "cleared": true])
            XCTAssertEqual(stages["neutral"], Data())
            XCTAssertEqual(stages["normal"], Data("\u{1b}[A\u{1b}[B\u{1b}[D\u{1b}[C".utf8))
            XCTAssertEqual(stages["application"], Data("\u{1b}[1;5D\u{1b}OA\u{1b}[5~\u{1b}[6~\u{1b}OH\u{1b}OF".utf8))
            let repeats = try XCTUnwrap(stages["repeat"])
            let right = "\u{1b}OC"
            XCTAssertGreaterThanOrEqual(repeats.count, 2 * right.utf8.count)
            XCTAssertEqual(repeats, Data(String(repeating: right, count: repeats.count / right.utf8.count).utf8))
            for (stage, token) in [("symbolRepeat", "@"), ("numberRepeat", "2"), ("pageRepeat", "\u{1b}[5~")] {
                let bytes = try XCTUnwrap(stages[stage], stage)
                let count = bytes.count / token.utf8.count
                XCTAssertGreaterThanOrEqual(count, 2, stage)
                XCTAssertEqual(bytes, Data(String(repeating: token, count: count).utf8), stage)
            }
            XCTAssertEqual(stages["afterLetter"], Data())
            XCTAssertEqual(stages["cancelled"], Data())
            XCTAssertEqual(stages["released"], Data())
        }
    }

    @MainActor
    func testCustomShiftLabelsFollowOneShotLockAndHeldInput() async throws {
        try await withBundledTerminal(makeKeyWindow: true) { web, events in
            var received = Data()
            events.input = { received.append($0) }
            let done = expectation(description: "Shifted inputs received")
            events.receive = { if $0["type"] as? String == "shiftLabelsDone" { done.fulfill() } }
            let labels = try await web.callAsyncJavaScript(#"""
                peerTerminal.setHost(false, true);
                peerTerminal.setActive(true);
                peerTerminal.setKeyboardGeometry(390, 844, 0, 0, 34);
                peerTerminal.setCustomKeyboardPreferences(true, false);
                document.querySelector('#terminal-closed-keys [data-key=OpenCustom]').click();
                const root = document.getElementById('terminal-custom-keys');
                const key = name => root.querySelector('[data-key="' + name + '"]');
                const labels = () => ['a', '2', '-', '/'].map(name => key(name).querySelector('.key-label').textContent).join('');
                const seen = [labels()];
                const contact = type => key('Shift').dispatchEvent(new PointerEvent(type, {
                    pointerId:2, button:0, pointerType:'touch', bubbles:true, cancelable:true
                }));
                contact('pointerdown');
                const changes = new MutationObserver(() => {});
                changes.observe(key('a').querySelector('.key-label'), {childList:true});
                contact('pointerup');
                if (changes.takeRecords().length) throw Error('Shift release rewrote the uppercase label');
                changes.disconnect();
                seen.push(labels());
                key('2').click(); seen.push(labels());
                key('Shift').click(); key('Shift').click();
                key('-').click(); seen.push(labels());
                key('Shift').click(); seen.push(labels());
                contact('pointerdown'); seen.push(labels());
                key('a').click(); contact('pointerup'); seen.push(labels()); key('a').click();
                key('Space').click();
                window.webkit.messageHandlers.terminalEvents.postMessage({type:'shiftLabelsDone'});
                return seen;
                """#, arguments: [:], in: nil, contentWorld: .page)
            await fulfillment(of: [done], timeout: 5)
            XCTAssertEqual(labels as? [String], ["a2-/", "A@_?", "a2-/", "A@_?", "a2-/", "A@_?", "a2-/"])
            XCTAssertEqual(received, Data("@_Aa ".utf8))
        }
    }

    #if os(iOS)
    @MainActor
    func testTerminalKeyboardDistinguishesSpecialKeysInLightAndDarkAppearance() async throws {
        try await withBundledTerminal(makeKeyWindow: true) { web, _ in
            _ = try await web.evaluateJavaScript("""
                peerTerminal.setHost(false, true);
                peerTerminal.setActive(true);
                peerTerminal.setKeyboardGeometry(390, 844, 0, 0, 34);
                document.querySelector('#terminal-closed-keys [data-key=OpenCustom]').click();
                """)
            try await assertKeyboardKeyColors(in: web)
        }
    }
    #endif

    @MainActor
    func testAssignedFlicksPreviewTheirActionAcrossKeyboardLayouts() async throws {
        try await withBundledTerminal { web, events in
            var received = Data()
            events.input = { received.append($0) }
            let done = expectation(description: "Flick selections reached the terminal")
            events.receive = { if $0["flickPreviewsDone"] as? Bool == true { done.fulfill() } }
            let issues = try await web.callAsyncJavaScript(#"""
                peerTerminal.setHost(false, true);
                peerTerminal.setActive(true);
                document.querySelector('#terminal-closed-keys [data-key=OpenCustom]').click();
                const custom = document.getElementById('terminal-custom-keys');
                const closed = document.getElementById('terminal-closed-keys');
                const spec = window.jikaKeyboardSpec;
                const failures = [];
                const names = {ShiftTab:'⇧Tab', PageUp:'PgUp', PageDown:'PgDn',
                               Left:'←', Down:'↓', Up:'↑', Right:'→'};
                function point(button, type, dx = 0, dy = 0) {
                    button.dispatchEvent(new PointerEvent(type, {
                        pointerId:3, button:0, pointerType:'touch', clientX:90 + dx, clientY:90 + dy,
                        bubbles:true, cancelable:true
                    }));
                }
                const directions = {Up:[0,-60], Down:[0,60], Left:[-60,0], Right:[60,0]};
                const pageActions = {Up:'PageUp', Down:'PageDown', Left:'Home', Right:'End'};
                for (const screen of spec.screens) {
                    custom.parentElement.style.width = screen.width + 'px';
                    for (const full of [false,true]) {
                        TerminalKeyboardLayout.render(custom, closed, {
                            width:screen.width, height:screen.height, viewportWidth:screen.width, full,
                            isPad: screen.id.startsWith('ipad-'),
                            safeInsets:{left:screen.pad.side,right:screen.pad.side,bottom:screen.pad.bottom}
                        });
                        const terminal = document.getElementById('terminal');
                        const heightBefore = terminal.getBoundingClientRect().height;
                        const deckHeight = custom.getBoundingClientRect().height;
                        for (const button of custom.querySelectorAll('button')) {
                            const {key, down, up} = button.dataset;
                            if (down || up) {
                                const hints = [...button.querySelectorAll('.key-down, .key-up')];
                                const both = down && up && down !== up;
                                const values = both ? [down, up] : [down ?? up];
                                const bounds = button.getBoundingClientRect();
                                if (hints.length !== values.length || values.some((value, index) => {
                                    const hint = hints[index];
                                    if (!hint || hint.textContent !== (names[value] ?? value)) return true;
                                    const box = hint.getBoundingClientRect();
                                    return getComputedStyle(hint).fontSize !== '8px' ||
                                        Math.abs(bounds.right - box.right) > 5 ||
                                        (index === 0 ? box.top - bounds.top : bounds.bottom - box.bottom) > 5;
                                })) failures.push(screen.id + ' ' + key + ' flick hints');
                            }
                            const actions = key === 'PagePad' ? pageActions : key === 'CursorPad'
                                ? {Up:'Up', Down:'Down', Left:'Left', Right:'Right'}
                                : {Down:down ?? up, Up:up ?? down};
                            for (const [dir, action] of Object.entries(actions)) {
                                if (!action) continue;
                                point(button, 'pointerdown');
                                point(button, 'pointermove', ...directions[dir]);
                                const bubble = button.querySelector('.key-flick-preview');
                                const failure = screen.id + ' ' + (full ? 'full ' : 'compact ') + key + ' ' + dir;
                                if (!bubble || bubble.getBoundingClientRect().width < 1 ||
                                    button.dataset.previewDirection !== dir ||
                                    button.dataset.preview !== (names[action] ?? action)) failures.push(failure);
                                if (bubble && dir === 'Up' && button.parentElement === custom.firstElementChild) {
                                    const tile = bubble.getBoundingClientRect();
                                    const source = button.getBoundingClientRect();
                                    const oneKey = custom.children[1].querySelector('[data-key="2"], [data-key="a"], [data-key="w"]')
                                        .getBoundingClientRect();
                                    if (bubble.dataset.side !== 'Up' || Math.abs(source.top - tile.bottom - screen.rowGap) > 1 ||
                                        Math.abs(tile.width - oneKey.width) > 1 || Math.abs(tile.height - oneKey.height) > 1 ||
                                        tile.top < 0 || terminal.getBoundingClientRect().height !== heightBefore ||
                                        custom.getBoundingClientRect().height !== deckHeight) failures.push(failure + ' above keyboard');
                                }
                                point(button, 'pointercancel');
                                if (custom.querySelector('.key-flick-preview, [data-flick-preview], [data-preview]')) {
                                    failures.push(failure + ' after cancellation');
                                }
                            }
                        }
                    }
                }
                // Current layouts happen to spell single assignments as down-flicks. Render
                // the equivalent up-only assignment through the same layout and touch code.
                const g = spec.families.c10.rows.flatMap(row => row.keys).find(key => key.k === 'g');
                g.u = g.d;
                delete g.d;
                custom.parentElement.style.width = '360px';
                TerminalKeyboardLayout.render(custom, closed, {width:360,height:800,full:false});
                const upOnly = custom.querySelector('[data-key=g]');
                const hints = upOnly.querySelectorAll('.key-down, .key-up');
                const bounds = upOnly.getBoundingClientRect();
                if (hints.length !== 1 || hints[0].textContent !== '<' ||
                    hints[0].getBoundingClientRect().top - bounds.top > 5 ||
                    bounds.right - hints[0].getBoundingClientRect().right > 5) failures.push('up-only hint placement');
                for (const dy of [-60, 60]) {
                    point(upOnly, 'pointerdown'); point(upOnly, 'pointermove', 0, dy); point(upOnly, 'pointerup', 0, dy);
                }
                const font = name => parseFloat(getComputedStyle(custom.querySelector('[data-key="' + name + '"] .key-label')).fontSize);
                for (const name of ['a', 'Shift', 'Enter', 'Backspace']) {
                    if (font(name) <= 13) failures.push(name + ' remained at the old 13px size: ' + font(name));
                }
                for (const name of ['Shift', 'Enter']) {
                    if (font(name) <= font('a')) failures.push(name + ' should use the extra keycap height');
                }
                const w = custom.querySelector('[data-key=w]');
                point(w, 'pointerdown'); point(w, 'pointermove', 0, 60);
                point(w, 'pointermove', 0, -60); point(w, 'pointerup', 0, -60);
                point(w, 'pointerdown'); point(w, 'pointermove', 0, 60); point(w, 'pointermove');
                if (w.dataset.preview) failures.push('neutral position should clear preview');
                point(w, 'pointerup');
                // A shallow terminal viewport must not cause an up flick to preview on row two.
                const wrapper = custom.parentElement;
                wrapper.style.position = 'fixed';
                wrapper.style.top = '0';
                point(w, 'pointerdown'); point(w, 'pointermove', 0, -60);
                const above = w.querySelector('.key-flick-preview');
                const rowGap = parseFloat(getComputedStyle(custom).rowGap);
                if (above?.dataset.side !== 'Up' ||
                    Math.abs(above.getBoundingClientRect().bottom + rowGap - w.getBoundingClientRect().top) > 1) {
                    failures.push('top-row up flick flipped or was clamped inside the keyboard');
                }
                point(w, 'pointercancel');
                window.webkit.messageHandlers.terminalEvents.postMessage({type:'test',flickPreviewsDone:true});
                return failures;
                """#, arguments: [:], in: nil, contentWorld: .page)
            await fulfillment(of: [done], timeout: 5)
            XCTAssertEqual(issues as? [String], [])
            XCTAssertEqual(received, Data("<<2w".utf8))
        }
    }

    @MainActor
    func testCustomShortcutPaletteFromNumberRowHoldAndDedicatedKey() async throws {
        try await withBundledTerminal(makeKeyWindow: true) { web, events in
            var received = Data()
            let complete = expectation(description: "Both shortcut selections reached the terminal")
            events.input = { received.append($0) }
            events.receive = { if $0["shortcutTestFinished"] as? Bool == true { complete.fulfill() } }
            let held = try await web.callAsyncJavaScript(#"""
                peerTerminal.setHost(false, true);
                peerTerminal.setActive(true);
                peerTerminal.setKeyboardGeometry(390, 844, 0, 0, 34);
                peerTerminal.setCustomKeyboardPreferences(false, false);
                document.querySelector('#terminal-closed-keys [data-key=OpenCustom]').click();
                const custom = document.getElementById('terminal-custom-keys');
                const list = document.getElementById('shortcut-list');
                const opener = custom.querySelector('[data-key=NumberRow]');
                const touch = {button:0, pointerId:4, pointerType:'touch', bubbles:true, cancelable:true};
                opener.dispatchEvent(new PointerEvent('pointerdown', touch));
                await new Promise(resolve => setTimeout(resolve, 540));
                opener.dispatchEvent(new PointerEvent('pointerup', touch));
                opener.dispatchEvent(new PointerEvent('click', {...touch, detail:1}));
                const report = {compact:custom.dataset.full === 'false', open:!list.hidden,
                    count:list.querySelectorAll('button[data-control]').length,
                    expanded:opener.getAttribute('aria-expanded') === 'true'};
                list.querySelector('[data-control=C]').click();
                report.closed = list.hidden && opener.getAttribute('aria-expanded') === 'false';
                opener.click();
                report.toggled = custom.dataset.full === 'true' && list.hidden;
                return report;
                """#, arguments: [:], in: nil, contentWorld: .page)
            let result = try XCTUnwrap(held as? [String: Any])
            for key in ["compact", "open", "expanded", "closed", "toggled"] {
                XCTAssertEqual(result[key] as? Bool, true, key)
            }
            XCTAssertEqual(result["count"] as? Int, 8)

            web.frame.size = CGSize(width: 951, height: 669)
            let dedicated = try await web.callAsyncJavaScript(#"""
                await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
                peerTerminal.setKeyboardGeometry(951, 669, 0, 0, 21);
                peerTerminal.setCustomKeyboardPreferences(false, true);
                const custom = document.getElementById('terminal-custom-keys');
                const list = document.getElementById('shortcut-list');
                const opener = custom.querySelector('[data-key=Shortcuts]');
                opener.click();
                const opened = !list.hidden && opener.getAttribute('aria-expanded') === 'true';
                list.querySelector('[data-control=D]').click();
                window.webkit.messageHandlers.terminalEvents.postMessage({type:'test', shortcutTestFinished:true});
                return opened && list.hidden;
                """#, arguments: [:], in: nil, contentWorld: .page)
            await fulfillment(of: [complete], timeout: 5)
            XCTAssertEqual(dedicated as? Bool, true)
            XCTAssertEqual(received, Data([0x03, 0x04]))
        }
    }

    @MainActor
    func testSnapshotRestoresMouseTrackingAndCoordinateEncodingForJoiningViewer() async throws {
        try await withBundledTerminal { web, _ in
            let result = try await web.callAsyncJavaScript(#"""
                await peerTerminal.write(btoa('\x1b[?1049h\x1b[?1002h'));
                const replies = [];
                for (const mode of ['\x1b[?1006h', '\x1b[?1016h', '\x1b[?1016l']) {
                    await peerTerminal.write(btoa(mode));
                    const viewer = new Terminal();
                    let reply = '';
                    viewer.onData(text => { reply += text; });
                    // Ask the joining terminal whether drag tracking, SGR cells and SGR pixels are set.
                    const queries = '\x1b[?1002$p\x1b[?1006$p\x1b[?1016$p';
                    await new Promise(resolve => viewer.write(peerTerminal.serialize() + queries, resolve));
                    replies.push(reply);
                    viewer.dispose();
                }
                return replies;
                """#, arguments: [:], in: nil, contentWorld: .page)
            let csi = "\u{1b}[?"
            XCTAssertEqual(result as? [String], [
                "\(csi)1002;1$y\(csi)1006;1$y\(csi)1016;2$y",
                "\(csi)1002;1$y\(csi)1006;2$y\(csi)1016;1$y",
                "\(csi)1002;1$y\(csi)1006;2$y\(csi)1016;2$y"
            ])
        }
    }

    @MainActor
    func testProfileChangesANSIPaletteCursorBellAndRetainedHistory() async throws {
        try await withBundledTerminal(makeKeyWindow: true, inspectOptions: true) { web, _ in
            let result = try await web.callAsyncJavaScript(#"""
                const options = {theme: "solarizedDark", ansi, cursorStyle: "underline", cursorBlink: false,
                                  visualBell: true, scrollback: 70, fontFamily: "Menlo, monospace"};
                peerTerminal.setHost(false, false);
                peerTerminal.setActive(true);
                peerTerminal.setGrid(80, 5);
                peerTerminal.setAppearance(13, "#839496", "#002b36", options);
                const rows = Array.from({length: 100}, (_, i) => "record-" + String(i).padStart(3, "0")).join("\r\n");
                await peerTerminal.write(btoa(rows + "\r\n\x1b[31mred\x1b[0m\x1b[?25h"));
                peerTerminal.showKeyboard();
                await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
                const color = getComputedStyle(document.querySelector('.xterm-fg-1')).color;
                const retained = peerTerminal.serialize();
                const cursor = window.observedTerminalOptions.cursorStyle;
                const blink = window.observedTerminalOptions.cursorBlink;
                await peerTerminal.write(btoa("\x07"));
                const bell = document.querySelector('#terminal').classList.contains("visual-bell");
                await peerTerminal.write(btoa("\x1b[?1049hfull-screen"));
                const alternate = peerTerminal.serialize();
                await peerTerminal.write(btoa("\x1b[?1049l"));
                peerTerminal.setAppearance(13, "#839496", "#002b36", {...options, scrollback: 0});
                const emptyHistory = peerTerminal.serialize();
                return {retained, alternate, emptyHistory, color, cursor, blink, bell};
                """#, arguments: ["ansi": TerminalTheme.solarizedDark.ansi], in: nil, contentWorld: .page)
            let measured = try XCTUnwrap(result as? [String: Any])
            let retained = try XCTUnwrap(measured["retained"] as? String)
            XCTAssertFalse(retained.contains("record-000"))
            XCTAssertTrue(retained.contains("record-035"))
            XCTAssertTrue(retained.contains("record-098"))
            let alternate = try XCTUnwrap(measured["alternate"] as? String)
            XCTAssertTrue(alternate.contains("record-035"))
            XCTAssertTrue(alternate.contains("full-screen"))
            let cleared = try XCTUnwrap(measured["emptyHistory"] as? String)
            XCTAssertFalse(cleared.contains("record-035"))
            XCTAssertTrue(cleared.contains("record-098"))
            XCTAssertEqual(measured["color"] as? String, "rgb(220, 50, 47)")
            XCTAssertEqual(measured["cursor"] as? String, "underline")
            XCTAssertEqual(measured["blink"] as? Bool, false)
            XCTAssertEqual(measured["bell"] as? Bool, true)
        }
    }

    #if os(macOS)
    @MainActor
    func testMacBoxDrawingStaysAlignedAcrossMixedWidthRows() async throws {
        try await withBundledTerminal { web, _ in
            let result = try await web.callAsyncJavaScript(#"""
                const columns = 188;
                const dividerColumn = 126;
                peerTerminal.setHost(true, false);
                peerTerminal.setAppearance(13, '#e3e9e8', '#101416', {fontFamily});
                peerTerminal.setGrid(columns, 12, true);
                peerTerminal.setViewportActive(true);
                const prefixes = ['', 'ASCII only '.repeat(6), '日本語かな漢'.repeat(9),
                    '\x1b[1;35m日本語の説明を表示します。\x1b[0m / Apple / 日本語かな漢'.repeat(2)];
                const output = '\x1b[2J\x1b[?25l' + prefixes.map((prefix, index) => {
                    const row = index + 1;
                    return '\x1b[' + row + ';1H' + prefix + '\x1b[0m\x1b[' + row + ';' + dividerColumn
                        + 'H\x1b[38;2;119;125;126m│\x1b[0m Preview';
                }).join('');
                await peerTerminal.write(btoa(String.fromCharCode(...new TextEncoder().encode(output))));
                await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
                const rows = Array.from(document.querySelector('.xterm-rows').children).slice(0, prefixes.length);
                const positions = rows.map(row => {
                    const divider = Array.from(row.children).find(span => span.textContent === '│');
                    return divider ? divider.getBoundingClientRect().left - row.getBoundingClientRect().left : null;
                });
                const expected = (dividerColumn - 1) * rows[0].getBoundingClientRect().width / columns;
                return {positions, expected};
                """#, arguments: ["fontFamily": TerminalFontFamily.menlo.css], in: nil, contentWorld: .page)
            let measured = try XCTUnwrap(result as? [String: Any])
            let positions = try XCTUnwrap(measured["positions"] as? [Double])
            let expected = try XCTUnwrap(measured["expected"] as? Double)
            XCTAssertEqual(positions.count, 4)
            for position in positions { XCTAssertEqual(position, expected, accuracy: 0.25) }
        }
    }

    #endif

    @MainActor
    func testJapaneseCompositionMatchesTerminalFontAndCommittedCellWidths() async throws {
        #if os(iOS)
        let phone = true
        #else
        let phone = false
        #endif
        try await withBundledTerminal { web, events in
            let done = expectation(description: "Japanese composition commits reached the terminal bridge")
            var commits: [String] = []
            events.input = { commits.append(String(decoding: $0, as: UTF8.self)) }
            events.receive = { if $0["type"] as? String == "compositionTestDone" { done.fulfill() } }
            let sample = "日本語かなABCｶﾅか\u{3099}"
            let result = try await web.callAsyncJavaScript(#"""
                peerTerminal.setHost(!phone, phone);
                peerTerminal.setActive(true);
                const field = document.querySelector('.xterm-helper-textarea');
                const preedit = document.querySelector('.composition-view');
                const rows = document.querySelector('.xterm-rows');
                const compose = (type, data) => field.dispatchEvent(new CompositionEvent(type, {data, bubbles: true}));
                const write = text => peerTerminal.write(btoa(String.fromCharCode(...new TextEncoder().encode(text))));
                const paint = () => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
                const widths = [];
                for (const [size, fontFamily] of [[13, menlo], [19, courier]]) {
                    await write('\x1b[2J\x1b[H\x1b[?25l> ');
                    field.value = '';
                    compose('compositionstart', '');
                    compose('compositionupdate', sample);
                    field.value = sample;
                    peerTerminal.setAppearance(size, '#e3e9e8', '#101416', {fontFamily});
                    await paint();
                    const bounds = preedit.getBoundingClientRect();
                    const sameFont = (phone ? [preedit, field] : [preedit]).every(element =>
                        getComputedStyle(element).fontFamily === getComputedStyle(rows).fontFamily &&
                        getComputedStyle(element).fontSize === getComputedStyle(rows).fontSize);
                    const anchoredWidth = field.getBoundingClientRect().width;
                    compose('compositionend', sample);
                    await write(sample + '\x1b[31m|\x1b[0m');
                    await paint();
                    const marker = rows.querySelector('.xterm-fg-1');
                    widths.push({preedit: bounds.width, committed: marker.getBoundingClientRect().left - bounds.left,
                        anchoredWidth, sameFont, hidden: !preedit.classList.contains('active'),
                        idleFont: getComputedStyle(field).fontSize});
                }
                window.webkit.messageHandlers.terminalEvents.postMessage({type: 'compositionTestDone'});
                return widths;
                """#, arguments: ["phone": phone, "sample": sample, "menlo": TerminalFontFamily.menlo.css,
                                   "courier": TerminalFontFamily.courier.css], in: nil, contentWorld: .page)
            await fulfillment(of: [done], timeout: 3)
            let widths = try XCTUnwrap(result as? [[String: Any]])
            XCTAssertEqual(widths.count, 2)
            for width in widths {
                let preedit = try XCTUnwrap(width["preedit"] as? Double)
                XCTAssertEqual(preedit, try XCTUnwrap(width["committed"] as? Double), accuracy: 0.5)
                XCTAssertEqual(preedit, try XCTUnwrap(width["anchoredWidth"] as? Double), accuracy: 0.5)
                XCTAssertEqual(width["sameFont"] as? Bool, true)
                XCTAssertEqual(width["hidden"] as? Bool, true)
                if phone { XCTAssertEqual(width["idleFont"] as? String, "16px") }
            }
            XCTAssertEqual(commits, [sample, sample])
        }
    }

    #if os(macOS)
    @MainActor
    func testOptionAsMetaSendsEscapePrefixedKeystroke() async throws {
        try await withBundledTerminal { web, events in
            let received = expectation(description: "Option+B produced the Meta binding")
            events.input = { bytes in
                if bytes == Data([0x1b, 0x62]) { received.fulfill() }
            }
            try await web.evaluateJavaScript(#"""
                peerTerminal.setHost(true, false);
                peerTerminal.setActive(true);
                peerTerminal.showKeyboard();
                peerTerminal.setAppearance(13, '#e3e9e8', '#101416', {optionAsMeta: true});
                const key = new KeyboardEvent('keydown', {key:'b',code:'KeyB',altKey:true,
                    keyCode:66,which:66,bubbles:true,cancelable:true});
                document.querySelector('.xterm-helper-textarea').dispatchEvent(key);
                true
                """#)
            await fulfillment(of: [received], timeout: 4)
        }
    }
    #endif

    #if os(macOS)
    @MainActor
    func testHostFitsFixedColumnsToItsViewportAndRestoresItsFont() async throws {
        try await withBundledTerminal { web, _ in
            let result = try await web.callAsyncJavaScript(#"""
                const panel = document.getElementById('terminal');
                const viewport = panel.querySelector('.terminal-viewport');
                const lines = panel.querySelector('.xterm-rows');
                async function measure() {
                    // Let the ResizeObserver and xterm's queued DOM render complete.
                    await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
                    const first = lines.children[0];
                    const range = document.createRange();
                    range.selectNodeContents(first);
                    return {
                        font: parseFloat(getComputedStyle(lines).fontSize),
                        rightEdge: range.getBoundingClientRect().right,
                        viewportEdge: viewport.getBoundingClientRect().right,
                        bottomEdge: lines.lastElementChild.getBoundingClientRect().bottom,
                        viewportBottom: viewport.getBoundingClientRect().bottom,
                        rows: lines.childElementCount,
                        first: first.textContent.trimEnd(),
                        second: lines.children[1].textContent.trimEnd()
                    };
                }
                async function fillGrid(cols) {
                    peerTerminal.setGrid(cols, 10);
                    // The last character must wrap from the rightmost column onto row two.
                    await peerTerminal.write(btoa('\x1b[2J\x1b[H' + 'X'.repeat(cols) + 'Y'));
                    return await measure();
                }

                peerTerminal.setHost(true, false);
                const few = await fillGrid(28);
                const beforeResize = peerTerminal.serialize();
                peerTerminal.setAppearance(9, "#e3e9e8", "#101416");
                const smallerPreference = await measure();
                peerTerminal.setAppearance(13, "#e3e9e8", "#101416");
                panel.style.width = '176px';
                const resized = await measure();
                const sameBuffer = peerTerminal.serialize() === beforeResize;
                panel.style.removeProperty('width');
                const many = await fillGrid(140);
                peerTerminal.setGrid(28, 100);
                const tall = await measure();
                peerTerminal.setGrid(0, 0);
                const released = await measure();
                peerTerminal.setHost(false, false);
                peerTerminal.setGrid(140, 10);
                const viewer = await measure();
                return {few, smallerPreference, resized, many, tall, sameBuffer, releasedFont: released.font, viewerFont: viewer.font};
                """#, arguments: [:], in: nil, contentWorld: .page)
            let state = try XCTUnwrap(result as? [String: Any])
            let few = try XCTUnwrap(state["few"] as? [String: Any])
            let resized = try XCTUnwrap(state["resized"] as? [String: Any])
            let many = try XCTUnwrap(state["many"] as? [String: Any])
            let tall = try XCTUnwrap(state["tall"] as? [String: Any])
            let fewFont = try XCTUnwrap(few["font"] as? Double)
            XCTAssertEqual(fewFont, 13)
            let smallerPreference = try XCTUnwrap(state["smallerPreference"] as? [String: Any])
            XCTAssertEqual(smallerPreference["font"] as? Double, 9)
            XCTAssertLessThan(try XCTUnwrap(resized["font"] as? Double), fewFont)
            XCTAssertLessThan(try XCTUnwrap(many["font"] as? Double), 13)
            XCTAssertEqual(tall["rows"] as? Int, 100)
            XCTAssertLessThan(try XCTUnwrap(tall["font"] as? Double), fewFont)
            for geometry in [few, resized, many, tall] {
                XCTAssertLessThanOrEqual(try XCTUnwrap(geometry["bottomEdge"] as? Double),
                                         try XCTUnwrap(geometry["viewportBottom"] as? Double) + 0.5)
            }
            for (geometry, columns) in [(few, 28), (resized, 28), (many, 140)] {
                let rightEdge = try XCTUnwrap(geometry["rightEdge"] as? Double)
                let viewportEdge = try XCTUnwrap(geometry["viewportEdge"] as? Double)
                XCTAssertLessThanOrEqual(rightEdge, viewportEdge + 0.5, "Rightmost column clips at \(columns) columns")
                XCTAssertEqual(geometry["rows"] as? Int, 10)
                XCTAssertEqual(geometry["first"] as? String, String(repeating: "X", count: columns))
                XCTAssertEqual(geometry["second"] as? String, "Y")
            }
            XCTAssertEqual(state["sameBuffer"] as? Bool, true)
            XCTAssertEqual(state["releasedFont"] as? Double, 13)
            XCTAssertEqual(state["viewerFont"] as? Double, 13)
        }
    }
    #endif

    #if os(iOS)
    @MainActor
    func testOptionalFunctionKeysCanBeAddedToAccessoryLayout() async throws {
        try await withBundledTerminal { web, events in
            var input = Data()
            let sent = expectation(description: "Custom keys are delivered")
            sent.expectedFulfillmentCount = 4
            events.input = { input.append($0); sent.fulfill() }
            let visible = try await web.evaluateJavaScript("""
                (() => {
                    peerTerminal.setHost(false, true);
                    peerTerminal.setActive(true);
                    peerTerminal.setAccessoryLayout(['f12', 'insert', 'f1', 'f5']);
                    const keys = [...document.querySelectorAll('.shortcut-keys button:not([hidden])')];
                    keys.forEach(button => button.click());
                    return keys.map(button => button.dataset.key);
                })()
                """)
            XCTAssertEqual(visible as? [String], ["f12", "insert", "f1", "f5"])
            await fulfillment(of: [sent], timeout: 3)
            XCTAssertEqual(input, Data("\u{1b}[24~\u{1b}[2~\u{1b}OP\u{1b}[15~".utf8))
        }
    }

    @MainActor
    func testSmallFontSizesRefitThePhoneTerminal() async throws {
        try await withBundledTerminal(makeKeyWindow: true) { web, events in
            let standard = TerminalAppearance.standard
            var previous = try XCTUnwrap(events.grid)
            var measurements: [String] = []
            for size in [10, 8, 6, 4] {
                let appearance = TerminalAppearance(fontSize: size, foreground: standard.foreground, background: standard.background)
                XCTAssertEqual(appearance.fontSize, size)
                let resized = expectation(description: "Terminal refits at font size \(size)")
                let prior = previous
                var next: (columns: Int, rows: Int)?
                events.receive = { body in
                    guard next == nil, body["type"] as? String == "resize",
                          let columns = body["cols"] as? Int, columns > prior.columns,
                          let rows = body["rows"] as? Int, rows > prior.rows else { return }
                    next = (columns, rows)
                    resized.fulfill()
                }
                _ = try await web.callAsyncJavaScript("peerTerminal.setAppearance(size, foreground, background);",
                    arguments: ["size": size, "foreground": appearance.foreground, "background": appearance.background],
                    in: nil, contentWorld: .page)
                await fulfillment(of: [resized], timeout: 5)
                previous = try XCTUnwrap(next)
                let actual = try await web.evaluateJavaScript("getComputedStyle(document.querySelector('.xterm-rows')).fontSize")
                XCTAssertEqual(actual as? String, "\(size)px")
                measurements.append("\(size)px: \(previous.columns) columns, \(previous.rows) rows")
            }
            let attachment = XCTAttachment(string: measurements.joined(separator: "\n"))
            attachment.name = "Phone terminal grid at 360 × 500 pt"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    @MainActor
    func testLiveAppearanceRefitsTheRemoteTerminalWithoutResettingIt() async throws {
        try await withBundledTerminal(makeKeyWindow: true) { web, events in
            let initial = try XCTUnwrap(events.grid)
            let output = Data("\u{1B}]4;1;#4ac28e\u{07}\u{1B}[31mRésumé before appearance\u{1B}[0m\r\n\u{1B}[?1h".utf8)
            _ = try await web.callAsyncJavaScript("""
                peerTerminal.setHost(false);
                peerTerminal.setActive(true);
                peerTerminal.setGrid(columns, rows);
                peerTerminal.showKeyboard();
                window.appearanceTestInput = document.querySelector('.xterm-helper-textarea');
                return await peerTerminal.write(bytes);
                """, arguments: ["columns": initial.columns, "rows": initial.rows, "bytes": output.base64EncodedString()],
                in: nil, contentWorld: .page)

            let resized = XCTestExpectation(description: "Larger terminal font proposes a smaller viewport grid")
            var proposed: (columns: Int, rows: Int)?
            var observed: [(columns: Int, rows: Int)] = []
            events.receive = { body in
                guard body["type"] as? String == "resize",
                      let columns = body["cols"] as? Int, let rows = body["rows"] as? Int else { return }
                observed.append((columns, rows))
                guard proposed == nil, columns < initial.columns, rows < initial.rows else { return }
                proposed = (columns, rows)
                resized.fulfill()
            }
            var inputs: [Data] = []
            events.input = { inputs.append($0) }
            try await web.evaluateJavaScript("peerTerminal.setAppearance(22, '#f1da97', '#172b42')")
            await fulfillment(of: [resized], timeout: 5)
            guard let updated = proposed else {
                let geometry = try await web.evaluateJavaScript("""
                    (() => {
                        const viewport = document.querySelector('.terminal-viewport');
                        const rows = document.querySelector('.xterm-rows');
                        return [document.visibilityState, getComputedStyle(rows).fontSize,
                            viewport.clientWidth, viewport.clientHeight];
                    })()
                    """)
                return XCTFail("Expected grid smaller than \(initial); received \(observed), viewport \(String(describing: geometry))")
            }

            // Until the Mac acknowledges the resize, the xterm buffer still uses its previous grid.
            let rowsBeforeAck = try await web.evaluateJavaScript("document.querySelector('.xterm-rows').childElementCount")
            XCTAssertEqual(rowsBeforeAck as? Int, initial.rows)

            let checked = XCTestExpectation(description: "The live terminal processed a key after applying its appearance")
            events.receive = { body in
                if body["type"] as? String == "appearanceTestComplete" { checked.fulfill() }
            }
            let furtherOutput = Data("output after appearance\r\n".utf8)
            let result = try await web.callAsyncJavaScript("""
                peerTerminal.setGrid(columns, rows);
                await peerTerminal.write(bytes);
                const lines = document.querySelector('.xterm-rows');
                const viewport = document.querySelector('.xterm-scrollable-element');
                const input = document.querySelector('.xterm-helper-textarea');
                document.querySelector('[data-key="up"]').click();
                window.webkit.messageHandlers.terminalEvents.postMessage({type: 'appearanceTestComplete'});
                return {
                    size: getComputedStyle(lines).fontSize,
                    foreground: getComputedStyle(lines).color,
                    background: getComputedStyle(viewport).backgroundColor,
                    pageBackground: getComputedStyle(document.documentElement).backgroundColor,
                    ansiColor: getComputedStyle(lines.querySelector('.xterm-fg-1')).color,
                    rows: lines.childElementCount,
                    sameInput: input === window.appearanceTestInput,
                    stillFocused: document.activeElement === input,
                    snapshot: peerTerminal.serialize()
                };
                """, arguments: ["columns": updated.columns, "rows": updated.rows, "bytes": furtherOutput.base64EncodedString()],
                in: nil, contentWorld: .page)
            await fulfillment(of: [checked], timeout: 3)
            let state = try XCTUnwrap(result as? [String: Any])
            XCTAssertEqual(state["size"] as? String, "22px")
            XCTAssertEqual(state["foreground"] as? String, "rgb(241, 218, 151)")
            XCTAssertEqual(state["background"] as? String, "rgb(23, 43, 66)")
            XCTAssertEqual(state["pageBackground"] as? String, state["background"] as? String)
            XCTAssertEqual(state["ansiColor"] as? String, "rgb(74, 194, 142)")
            XCTAssertEqual(state["rows"] as? Int, updated.rows)
            XCTAssertEqual(state["sameInput"] as? Bool, true)
            XCTAssertEqual(state["stillFocused"] as? Bool, true)
            let snapshot = try XCTUnwrap(state["snapshot"] as? String)
            XCTAssertTrue(snapshot.contains("Résumé before appearance"))
            XCTAssertTrue(snapshot.contains("output after appearance"))
            XCTAssertEqual(inputs, [Data([0x1B, 0x4F, 0x41])])
        }
    }

    @MainActor
    func testProgrammingKeysScrollBetweenFixedControlsAndShortcutsOpenAboveThem() async throws {
        try await withBundledTerminal { web, events in
            var bytes = Data()
            let complete = expectation(description: "Ctrl palette selection and both Return taps were delivered")
            events.input = { bytes.append($0) }
            events.receive = { if $0["type"] as? String == "layoutChecked" { complete.fulfill() } }
            // The remaining terminal viewport can be this short above the iPhone keyboard.
            web.frame.size.height = 210
            try await waitForWebKit { (try? await web.evaluateJavaScript("innerHeight")) as? Int == 210 }
            let result = try await web.callAsyncJavaScript("""
                peerTerminal.setHost(false, true);
                peerTerminal.setActive(true);
                const keys = document.getElementById('keys');
                peerTerminal.restorePhoneKeyboard('system');
                peerTerminal.setKeyboardVisible(true);
                const keyboard = keys.querySelector('[data-key="keyboard"]');
                const strip = keys.querySelector('.shortcut-keys');
                const opener = keys.querySelector('[data-key="ctrl"]');
                const pinnedReturn = keys.querySelector('[data-pinned]');
                const list = document.getElementById('shortcut-list');
                const left = keyboard.getBoundingClientRect();
                strip.scrollLeft = strip.scrollWidth;
                const scrolled = strip.scrollLeft > 0;
                const fixed = left.width >= 44 && left.x === keyboard.getBoundingClientRect().x;
                const viewport = strip.getBoundingClientRect();
                strip.scrollLeft = 0;
                await new Promise(requestAnimationFrame);
                opener.dispatchEvent(new PointerEvent('pointerdown', {pointerId: 7, pointerType: 'touch', isPrimary: true, bubbles: true}));
                await new Promise(done => setTimeout(done, 650));
                opener.dispatchEvent(new PointerEvent('pointerup', {pointerId: 7, pointerType: 'touch', isPrimary: true, bubbles: true}));
                opener.click();
                const popup = list.getBoundingClientRect();
                const keyOrder = Array.from(strip.querySelectorAll('button:not([hidden])')).map(button => button.dataset.key || button.dataset.literal);
                const layout = {scrolled, fixed, keyOrder,
                    chords: Array.from(list.querySelectorAll('button'), button => button.dataset.control),
                    commandHidden: keys.querySelector('[data-key="shortcuts"]').hidden,
                    ctrlArmed: opener.getAttribute('aria-pressed') === 'true',
                    middleOnly: left.right <= viewport.left && keys.getBoundingClientRect().right - viewport.right < 12,
                    scrollableList: list.scrollHeight > list.clientHeight,
                    visible: !list.hidden && popup.height > 0,
                    top: popup.top, bottom: popup.bottom, barTop: keys.getBoundingClientRect().top};
                list.querySelector('[data-control="C"]').click();
                peerTerminal.setAccessoryLayout([...jikaProgrammingAccessory.terminalDefaultKeys, 'enter']);
                const stripReturn = strip.querySelector('[data-key="enter"]');
                for (const visible of [true, false]) {
                    peerTerminal.setKeyboardVisible(visible);
                    layout[visible ? 'softwareKeyboard' : 'hardwareKeyboard'] =
                        pinnedReturn.hidden === visible && stripReturn.hidden !== visible;
                    if (visible) stripReturn.click();
                    else document.querySelector('#terminal-closed-keys [data-key="Enter"]').click();
                }
                window.webkit.messageHandlers.terminalEvents.postMessage({type: 'layoutChecked'});
                return layout;
                """, arguments: [:], in: nil, contentWorld: .page)
            await fulfillment(of: [complete], timeout: 3)
            XCTAssertEqual(bytes, Data([0x03, 0x0d, 0x0d]))
            let layout = try XCTUnwrap(result as? [String: Any])
            XCTAssertEqual(layout["keyOrder"] as? [String], TerminalAccessoryLayout.defaultIDs)
            XCTAssertEqual(layout["chords"] as? [String], ["C", "D", "Z", "L", "A", "E", "R", "W"])
            for check in ["scrolled", "fixed", "middleOnly", "scrollableList", "visible", "commandHidden",
                          "ctrlArmed", "softwareKeyboard", "hardwareKeyboard"] {
                XCTAssertEqual(layout[check] as? Bool, true, check)
            }
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(layout["top"] as? Double), 0)
            XCTAssertLessThanOrEqual(try XCTUnwrap(layout["bottom"] as? Double),
                                     try XCTUnwrap(layout["barTop"] as? Double) + 1)
        }
    }

    @MainActor
    func testPhoneCommittedAlphanumericsDuringRapidKeyEvents() async throws {
        try await withBundledTerminal { web, events in
            var sent = Data()
            let done = expectation(description: "Keyboard events processed")
            events.input = { sent.append($0) }
            events.receive = { if $0["type"] as? String == "typingFinished" { done.fulfill() } }
            _ = try await web.evaluateJavaScript(#"""
                (() => {
                    peerTerminal.setHost(false, true);
                    peerTerminal.setActive(true);
                    const field = document.querySelector('.xterm-helper-textarea');
                    const key = (type, value, code) => field.dispatchEvent(new KeyboardEvent(type, {
                        key: value, keyCode: code, which: code, charCode: type === 'keypress' ? code : 0,
                        bubbles: true, cancelable: true
                    }));
                    const commit = data => {
                        const options = {inputType:'insertText', data, bubbles:true, composed:true};
                        if (field.dispatchEvent(new InputEvent('beforeinput', {...options, cancelable:true}))) {
                            field.value += data;
                            field.dispatchEvent(new InputEvent('input', options));
                        }
                    };
                    for (const value of 'aa11BB22') {
                        // WebKit can commit text between keydown and keyup without keypress.
                        key('keydown', 'Unidentified', 0);
                        commit(value);
                        key('keyup', 'Unidentified', 0);
                    }
                    key('keydown','X',88); key('keypress','X',88); commit('X'); key('keyup','X',88);
                    commit('x'); commit('y7');
                    key('keydown','Unidentified',229); commit('3'); commit('3'); key('keyup','Unidentified',229);
                    window.webkit.messageHandlers.terminalEvents.postMessage({type:'typingFinished'});
                })()
                """#)
            await fulfillment(of: [done], timeout: 3)
            XCTAssertEqual(String(decoding: sent, as: UTF8.self), "aa11BB22Xxy733")
        }
    }

    @MainActor
    func testPhoneBackspaceKeepsEditableContextForNativeRepeatWithoutDeletingCandidatesRemotely() async throws {
        try await withBundledTerminal(makeKeyWindow: true) { web, events in
            var bytes = Data()
            var deliveries = [String: Data]()
            let done = expectation(description: "Backspace sequences drained")
            events.input = { bytes.append($0) }
            events.receive = { body in
                guard body["type"] as? String == "backspaceStep", let step = body["step"] as? String else { return }
                deliveries[step] = bytes
                bytes.removeAll()
                if step == "composition" { done.fulfill() }
            }
            let result = try await web.callAsyncJavaScript("""
                peerTerminal.setHost(false, true);
                peerTerminal.setActive(true);
                const field = document.querySelector('.xterm-helper-textarea');
                field.focus();
                const key = (type, value, code, repeat = false) => field.dispatchEvent(new KeyboardEvent(type, {
                    key:value, code:value, keyCode:code, which:code, repeat, bubbles:true, cancelable:true
                }));
                function erase(target, isComposing = false) {
                    const options = {inputType:'deleteContentBackward', isComposing, bubbles:true, composed:true};
                    if (target.dispatchEvent(new InputEvent('beforeinput', {...options, cancelable:true})) && target.selectionStart > 0) {
                        target.setRangeText('', target.selectionStart - 1, target.selectionEnd, 'end');
                        target.dispatchEvent(new InputEvent('input', options));
                    }
                }
                const tick = () => new Promise(resolve => setTimeout(resolve, 15));
                const report = step => window.webkit.messageHandlers.terminalEvents.postMessage({type:'backspaceStep', step});
                await tick();
                const deletable = () => field.selectionStart > 0 && field.selectionStart === field.selectionEnd;
                const contextOnFocus = deletable();
                const wraps = getComputedStyle(field).whiteSpace;
                key('keydown', 'Enter', 13);
                key('keyup', 'Enter', 13);
                await tick();
                const contextAfterEnter = deletable();
                report('enter');

                for (const repeating of [false, true, true]) {
                    key('keydown', 'Backspace', 8, repeating);
                    await tick();
                }
                key('keyup', 'Backspace', 8);
                report('repeat');
                erase(field);
                await tick();
                report('localEdit');

                field.dispatchEvent(new CompositionEvent('compositionstart', {data:'', bubbles:true}));
                const prefix = field.value;
                field.value = prefix + reading;
                field.dispatchEvent(new CompositionEvent('compositionupdate', {data:reading, bubbles:true}));
                erase(field, true);
                field.dispatchEvent(new CompositionEvent('compositionend', {data:reading.slice(0, 1), bubbles:true}));
                await tick();
                report('composition');

                return {wraps, contextOnFocus, contextAfterEnter};
                """, arguments: ["reading": JapaneseSample.text("kana.reading")], in: nil, contentWorld: .page)
            await fulfillment(of: [done], timeout: 3)
            XCTAssertEqual(deliveries["enter"], Data([0x0d]))
            XCTAssertEqual(deliveries["repeat"], Data(repeating: 0x7f, count: 3))
            XCTAssertEqual(deliveries["localEdit"], Data())
            XCTAssertEqual(deliveries["composition"], Data(JapaneseSample.text("kana.first").utf8))
            let checks = try XCTUnwrap(result as? [String: Any])
            XCTAssertEqual(checks["wraps"] as? String, "pre-wrap")
            XCTAssertEqual(checks["contextOnFocus"] as? Bool, true)
            XCTAssertEqual(checks["contextAfterEnter"] as? Bool, true)
        }
    }

    @MainActor
    func testPhoneRevisedCompositionOnlySendsCommittedPhrase() async throws {
        try await withBundledTerminal { web, events in
            var chunks = [String]()
            events.input = { chunks.append(String(decoding: $0, as: UTF8.self)) }
            let done = expectation(description: "Composition commits drained")
            events.receive = { if $0["type"] as? String == "dictationFinished" { done.fulfill() } }
            let greeting = JapaneseSample.text("greeting.morning")
            _ = try await web.callAsyncJavaScript("""
                peerTerminal.setHost(false, true);
                peerTerminal.setActive(true);
                const field = document.querySelector('.xterm-helper-textarea');
                const compose = (type, data) => field.dispatchEvent(new CompositionEvent(type, {data, bubbles:true}));
                const tick = () => new Promise(resolve => setTimeout(resolve, 10));
                for (const result of [greeting, '', greeting]) {
                    const prefix = field.value;
                    compose('compositionstart', '');
                    for (const candidate of [greeting.slice(0, 1), greeting.slice(0, -1), result]) {
                        compose('compositionupdate', candidate);
                        field.value = prefix + candidate;
                        field.dispatchEvent(new InputEvent('input', {
                            inputType:'insertText', data:candidate, isComposing:true, bubbles:true, composed:true
                        }));
                        await tick();
                    }
                    compose('compositionend', result);
                    await tick();
                }
                window.webkit.messageHandlers.terminalEvents.postMessage({type:'dictationFinished'});
                """, arguments: ["greeting": greeting], in: nil, contentWorld: .page)
            await fulfillment(of: [done], timeout: 3)
            XCTAssertEqual(chunks, [greeting, greeting])
        }
    }

    @MainActor
    func testPhoneMicrophoneHoldRequestsPasswordOnceAndTapStillOpensDictation() async throws {
        try await withBundledTerminal(makeKeyWindow: true) { web, events in
            var actions = [String]()
            var systemKeyboards = [Bool]()
            var input = Data()
            let finished = expectation(description: "Microphone gestures delivered on both rows")
            events.input = { input.append($0) }
            events.receive = { message in
                guard let type = message["type"] as? String else { return }
                if type == "passwordInput" || type == "dictationDraft" {
                    actions.append(type)
                    if let system = message["systemKeyboard"] as? Bool { systemKeyboards.append(system) }
                }
                if type == "microphoneGesturesFinished" { finished.fulfill() }
            }
            _ = try await web.callAsyncJavaScript("""
                peerTerminal.setHost(false, true);
                peerTerminal.setActive(true);
                peerTerminal.setKeyboardGeometry(390, 844, 0, 0, 34);
                const wait = ms => new Promise(resolve => setTimeout(resolve, ms));
                for (const row of ['#terminal-closed-keys', '#keys']) {
                    if (row === '#keys') {
                        document.querySelector('#terminal-closed-keys [data-key=OpenSystem]').click();
                        peerTerminal.setKeyboardVisible(true);
                    }
                    const mic = document.querySelector(row + ' [data-key=Dictation]');
                    const holdIcon = getComputedStyle(mic, '::after');
                    if (holdIcon.content === 'none' || holdIcon.position !== 'absolute' ||
                        holdIcon.left === 'auto' || holdIcon.bottom === 'auto' || parseFloat(holdIcon.width) <= 0) {
                        throw new Error('Missing lower-left input helper icon in ' + row);
                    }
                    function pointer(type, x = 10) {
                        mic.dispatchEvent(new PointerEvent(type, {
                            isPrimary:true, pointerType:'touch', pointerId:3, button:0, detail:type === 'click' ? 1 : 0,
                            clientX:x, clientY:10, bubbles:true, cancelable:true
                        }));
                    }
                    function release() { pointer('pointerup'); pointer('click'); }
                    pointer('pointerdown');
                    release();
                    pointer('pointerdown');
                    pointer('pointermove', 30);
                    await wait(550);
                    release();
                    pointer('pointerdown');
                    pointer('pointercancel');
                    pointer('pointerdown');
                    peerTerminal.setActive(false);
                    peerTerminal.setActive(true);
                    release();
                    pointer('pointerdown');
                    await wait(800);
                    release();
                }
                window.webkit.messageHandlers.terminalEvents.postMessage({type:'microphoneGesturesFinished'});
                """, arguments: [:], in: nil, contentWorld: .page)
            await fulfillment(of: [finished], timeout: 3)
            XCTAssertEqual(actions, ["dictationDraft", "passwordInput", "dictationDraft", "passwordInput"])
            XCTAssertEqual(systemKeyboards, [false, false, true, true])
            XCTAssertTrue(input.isEmpty)
        }
    }

    @MainActor
    func testPhoneDictationDraftSendsOnlyTheExplicitlyInsertedValue() async throws {
        try await withBundledTerminal { web, events in
            var chunks = [String]()
            var opens = [Bool]()
            let done = expectation(description: "Both microphone keys and the explicit insertion reached the bridge")
            events.input = { chunks.append(String(decoding: $0, as: UTF8.self)) }
            events.receive = { body in
                if body["type"] as? String == "dictationDraft", let system = body["systemKeyboard"] as? Bool {
                    opens.append(system)
                }
                if body["type"] as? String == "draftChecked" { done.fulfill() }
            }
            let result = try await web.callAsyncJavaScript(#"""
                peerTerminal.setHost(false, true);
                peerTerminal.setActive(true);
                peerTerminal.setKeyboardGeometry(375, 812, 0, 0, 34);
                const closed = document.getElementById('terminal-closed-keys');
                const keys = document.getElementById('keys');
                const prefix = [...keys.children].slice(0, 4).map(el => el.dataset.key).join();
                const mic = root => root.querySelector('[data-key="Dictation"]');
                const sameTint = (a, b) => ['color', 'backgroundColor'].every(
                    name => getComputedStyle(a)[name] === getComputedStyle(b)[name]);
                const closedTint = sameTint(mic(closed), closed.querySelector('[data-key="OpenCustom"]'));
                mic(closed).click();
                const stayedClosed = !closed.hidden && document.activeElement !== document.querySelector('.xterm-helper-textarea');
                closed.querySelector('[data-key="OpenSystem"]').click();
                peerTerminal.setKeyboardVisible(true);
                const accessoryTint = sameTint(mic(keys), keys.querySelector('[data-key="OpenCustom"]'));
                mic(keys).click();
                peerTerminal.setDraftOpen(true);
                peerTerminal.paste('uncommitted');
                const paste = peerTerminal.prepareDraftPaste('ca\r\nf\u001bé');
                const hidden = document.getElementById('terminal-keyboard').inert && keys.inert
                    && getComputedStyle(keys).visibility === "hidden";
                await peerTerminal.write(btoa('\x1b[?2004h'));
                const bracketed = peerTerminal.prepareDraftPaste('copy') === '\x1b[200~copy\x1b[201~';
                peerTerminal.setActive(false);
                const inactive = peerTerminal.prepareDraftPaste('inactive');
                mic(keys).click();
                peerTerminal.setActive(true);
                peerTerminal.setHost(true, false);
                const host = peerTerminal.prepareDraftPaste('on host');
                window.webkit.messageHandlers.terminalEvents.postMessage({type:'draftChecked'});
                return prefix === 'keyboard,OpenCustom,Dictation,Paste' && stayedClosed && closedTint && accessoryTint
                    && hidden && paste === 'café' && bracketed && !inactive && !host;
                """#, arguments: [:], in: nil, contentWorld: .page)
            await fulfillment(of: [done], timeout: 3)
            XCTAssertEqual(result as? Bool, true)
            XCTAssertEqual(opens, [false, true])
            XCTAssertTrue(chunks.isEmpty)
        }
    }

    @MainActor
    func testTouchModifiersComposeIndependentlyAndCtrlPaletteFollowsKeystrokes() async throws {
        try await withBundledTerminal { web, events in
            var sent = Data()
            let complete = expectation(description: "All modified keystrokes reached the terminal bridge")
            events.input = { sent.append($0) }
            events.receive = { if $0["type"] as? String == "modifiersChecked" { complete.fulfill() } }
            let result = try await web.evaluateJavaScript(#"""
                (() => {
                    peerTerminal.setHost(false, true);
                    peerTerminal.setActive(true);
                    peerTerminal.setAccessoryLayout([...jikaProgrammingAccessory.terminalDefaultKeys, 'shortcuts']);
                    const textarea = document.querySelector('.xterm-helper-textarea');
                    const list = document.getElementById('shortcut-list');
                    const key = name => document.querySelector('[data-key="' + name + '"]');
                    const ctrl = key('ctrl'), alt = key('alt');
                    const mode = button => button.dataset.locked === 'true' ? 'locked' :
                        button.getAttribute('aria-pressed') === 'true' ? 'once' : 'off';
                    const type = data => textarea.dispatchEvent(new InputEvent('input', {
                        data, inputType: 'insertText', bubbles: true
                    }));
                    const checks = {};
                    ctrl.click();
                    checks.tapOpens = mode(ctrl) === 'once' && !list.hidden;
                    type('c'); type('d');
                    checks.typingCloses = mode(ctrl) === 'off' && list.hidden;
                    ctrl.click();
                    list.querySelector('[data-control="R"]').click();
                    checks.choiceCloses = mode(ctrl) === 'off' && list.hidden;
                    ctrl.click(); ctrl.click();
                    checks.lockCloses = mode(ctrl) === 'locked' && list.hidden;
                    type('a'); type('e');
                    alt.click();
                    key('up').click();
                    checks.usedOnlyAlt = mode(ctrl) === 'locked' && mode(alt) === 'off';
                    key('shortcuts').click();
                    list.querySelector('[data-control="C"]').click();
                    checks.choiceUnlocksCtrl = mode(ctrl) === 'off' && list.hidden;
                    ctrl.click(); alt.click();
                    checks.armBoth = mode(ctrl) === 'once' && mode(alt) === 'once' && !list.hidden;
                    type('b');
                    checks.usedBoth = mode(ctrl) === 'off' && mode(alt) === 'off' && list.hidden;
                    alt.click(); alt.click();
                    type('x'); type('y');
                    checks.altStaysLocked = mode(alt) === 'locked';
                    alt.click(); alt.click();
                    peerTerminal.paste('b'); type('é');
                    checks.pasteAndIME = mode(alt) === 'once';
                    for (const event of ['keydown', 'keyup']) {
                        textarea.dispatchEvent(new KeyboardEvent(event, {
                            key: 'ArrowRight', code: 'ArrowRight', keyCode: 39, which: 39, bubbles: true
                        }));
                    }
                    checks.hardwareConsumesAlt = mode(alt) === 'off';
                    ctrl.click();
                    for (const event of ['keydown', 'keyup']) {
                        textarea.dispatchEvent(new KeyboardEvent(event, {
                            key: 'Escape', code: 'Escape', keyCode: 27, which: 27, bubbles: true
                        }));
                    }
                    checks.escapeWasInput = mode(ctrl) === 'off' && list.hidden;
                    ctrl.click(); ctrl.click(); alt.click(); alt.click();
                    peerTerminal.setActive(false); ctrl.click(); alt.click(); type('z');
                    peerTerminal.setActive(true);
                    checks.reset = mode(ctrl) === 'off' && mode(alt) === 'off' && list.hidden;
                    type('y');
                    window.webkit.messageHandlers.terminalEvents.postMessage({type: 'modifiersChecked'});
                    return checks;
                })()
                """#)
            await fulfillment(of: [complete], timeout: 3)
            let checks = try XCTUnwrap(result as? [String: Bool])
            for (name, passed) in checks { XCTAssertTrue(passed, name) }
            let expected = "\u{03}d\u{12}\u{01}\u{05}\u{1b}\u{1b}[1;5A\u{03}\u{1b}\u{02}\u{1b}x\u{1b}ybé\u{1b}\u{1b}[C\u{1b}y"
            XCTAssertEqual(sent, Data(expected.utf8))
        }
    }

    @MainActor
    func testHoldingNavigationKeysRepeatsAndReleaseScrollAndRevocationStopInput() async throws {
        try await withBundledTerminal(makeKeyWindow: true) { web, events in
            var batch: [Data] = []
            var steps: [String: [Data]] = [:]
            let done = expectation(description: "Every pointer gesture was processed")
            events.input = { batch.append($0) }
            events.receive = { body in
                if body["type"] as? String == "repeatStep", let name = body["name"] as? String {
                    steps[name] = batch
                    batch.removeAll()
                    if name == "revoked" { done.fulfill() }
                }
            }
            _ = try await web.callAsyncJavaScript("""
                peerTerminal.setHost(false, true);
                peerTerminal.setActive(true);
                peerTerminal.setCustomKeyboardPreferences(false, false, 100);
                const key = name => document.querySelector('[data-key="' + name + '"]');
                const pause = ms => new Promise(resolve => setTimeout(resolve, ms));
                const report = name => window.webkit.messageHandlers.terminalEvents.postMessage({type: 'repeatStep', name});
                function pointer(key, type, x = 10) {
                    key.dispatchEvent(new PointerEvent(type, {
                        isPrimary: true, pointerId: 3, pointerType: 'touch', button: 0, detail: type === 'click' ? 1 : 0,
                        clientX: x, clientY: 12, bubbles: true, cancelable: true
                    }));
                }
                const release = button => { pointer(button, 'pointerup'); pointer(button, 'click'); };
                for (const name of ['up', 'escape', 'tab']) {
                    const button = key(name);
                    pointer(button, 'pointerdown');
                    await pause(320);
                    report(name);
                    release(button);
                    await pause(140);
                    report(name + 'Released');
                }
                pointer(key('left'), 'pointerdown');
                release(key('left'));
                report('single');
                pointer(key('down'), 'pointerdown');
                pointer(key('down'), 'pointermove', 45);
                await pause(700);
                release(key('down'));
                report('scrolled');
                pointer(key('right'), 'pointerdown');
                pointer(key('right'), 'pointercancel');
                await pause(430);
                report('canceled');
                pointer(key('up'), 'pointerdown');
                peerTerminal.setActive(false);
                peerTerminal.setActive(true);
                await pause(430);
                release(key('up'));
                report('revoked');
                return true;
                """, arguments: [:], in: nil, contentWorld: .page)
            await fulfillment(of: [done], timeout: 3)
            for (name, key) in [("up", "\u{1b}[A"), ("escape", "\u{1b}"), ("tab", "\t")] {
                let repeats = try XCTUnwrap(steps[name], name)
                XCTAssertGreaterThan(repeats.count, 1, name)
                XCTAssertTrue(repeats.allSatisfy { $0 == Data(key.utf8) }, name)
                XCTAssertEqual(steps[name + "Released"], [], name)
            }
            XCTAssertEqual(steps["single"], [Data("\u{1b}[D".utf8)])
            for name in ["scrolled", "canceled", "revoked"] { XCTAssertEqual(steps[name], [], name) }
        }
    }

    @MainActor
    func testSelectingTerminalShortcutsSendsOnceAndRevokedInputClosesList() async throws {
        try await withBundledTerminal { web, events in
            var inputs = [Data]()
            var keyboardRequests = [Bool]()
            let complete = expectation(description: "The renderer delivered all accessory events")
            events.input = { inputs.append($0) }
            events.receive = { body in
                if body["type"] as? String == "keyboardPreference", let value = body["visible"] as? Bool {
                    keyboardRequests.append(value)
                }
                if body["type"] as? String == "accessoryTestComplete" { complete.fulfill() }
            }
            let result = try await web.evaluateJavaScript("""
                (() => {
                    peerTerminal.setHost(false, true);
                    peerTerminal.setActive(true);
                    peerTerminal.setAccessoryLayout([...jikaProgrammingAccessory.terminalDefaultKeys, 'shortcuts', 'backspace', 'space']);
                    const open = document.querySelector('[data-key="shortcuts"]');
                    const list = document.getElementById('shortcut-list');
                    const interrupt = list.querySelector('[data-control="C"]');
                    const input = document.querySelector('.xterm-helper-textarea');
                    const symbol = document.querySelector('[data-literal="{"]');
                    const closed = () => list.hidden && open.getAttribute('aria-expanded') === 'false';
                    function tap(button) {
                        const press = new PointerEvent('pointerdown', {
                            pointerType: 'touch', bubbles: true, cancelable: true
                        });
                        if (button.dispatchEvent(press)) button.focus();
                        button.click();
                    }
                    tap(open);
                    tap(interrupt);
                    const dismissed = closed();
                    const keyboardStayedHidden = document.activeElement !== input;
                    interrupt.click();
                    tap(symbol);
                    for (const key of ['enter', 'backspace', 'space']) {
                        tap(document.querySelector('[data-key="' + key + '"]:not([hidden])'));
                    }
                    peerTerminal.showKeyboard();
                    tap(open);
                    tap(list.querySelector('[data-control="D"]'));
                    const keptFocus = document.activeElement === input;
                    tap(open);
                    input.dispatchEvent(new KeyboardEvent('keydown', {
                        key: 'Escape', bubbles: true, cancelable: true
                    }));
                    const dismissedByEscape = closed();
                    tap(open);
                    peerTerminal.setActive(false);
                    interrupt.click();
                    symbol.click();
                    open.click();
                    window.webkit.messageHandlers.terminalEvents.postMessage({type: 'accessoryTestComplete'});
                    return {dismissed, keyboardStayedHidden, keptFocus, dismissedByEscape,
                        revoked: closed() && open.disabled};
                })()
                """)
            await fulfillment(of: [complete], timeout: 3)
            XCTAssertEqual(result as? [String: Bool], [
                "dismissed": true, "keyboardStayedHidden": true, "keptFocus": true,
                "dismissedByEscape": true, "revoked": true
            ])
            XCTAssertEqual(inputs, [Data([0x03]), Data("{".utf8), Data([0x0D]), Data([0x7F]), Data([0x20]), Data([0x04])])
            XCTAssertTrue(keyboardRequests.isEmpty)
        }
    }

    @MainActor
    func testOpeningTerminalEnablesInputWhenPeerAcknowledgesTab() async throws {
        let suite = "JIKA.terminal.renderer." + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let terminalDelayKey = TerminalKeyboardPreferences.Scope.terminal.repeatDelayTenthsKey
        let screenDelayKey = TerminalKeyboardPreferences.Scope.screen.repeatDelayTenthsKey
        preferences.set(1, forKey: terminalDelayKey)
        preferences.set(20, forKey: screenDelayKey)
        let model = try await openingTerminal(using: preferences)
        let transportView = model.transport.webView
        let deliver = try XCTUnwrap(model.transport.onEvent)

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: TerminalPage(model: model)
            .environment(\.voiceDraftAutoStartsRecording, false)
            .defaultAppStorage(preferences))
        window.rootViewController = host
        let previousKeyWindow = scene.keyWindow
        window.makeKeyAndVisible()
        defer { window.isHidden = true; previousKeyWindow?.makeKey() }

        try await waitForWebKit { findWebView(in: host.view) != nil }
        let renderer = try XCTUnwrap(findWebView(in: host.view))
        func pasteKey(in view: UIView, id: String = "terminal.accessory.paste") -> RemotePasteKeyView? {
            if let key = view as? RemotePasteKeyView, key.control.accessibilityIdentifier == id { return key }
            return view.subviews.lazy.compactMap { pasteKey(in: $0, id: id) }.first
        }
        func waitForPasteKey(at row: String) async throws {
            try await waitForWebKit {
                guard let key = pasteKey(in: host.view),
                      let bounds = try? await renderer.evaluateJavaScript("""
                        (() => {
                            const box = document.querySelector('#\(row) [data-key=Paste]').getBoundingClientRect();
                            return [box.x, box.y, box.width, box.height];
                        })()
                        """) as? [CGFloat], bounds.count == 4, bounds[2] > 16 else { return false }
                let actual = key.convert(key.bounds, to: renderer)
                return zip([actual.minX, actual.minY, actual.width, actual.height], bounds)
                    .allSatisfy { abs($0 - $1) <= 1 }
            }
        }
        func waitForSystemKeyboard(in controller: UIViewController, file: StaticString = #filePath,
                                   line: UInt = #line) async throws {
            try await waitForWebKit({
                let editing = try? await renderer.evaluateJavaScript("""
                    document.getElementById('keys').offsetHeight > 0 &&
                    document.activeElement === document.querySelector('.xterm-helper-textarea')
                    """)
                controller.view.layoutIfNeeded()
                return editing as? Bool == true && controller.view.keyboardLayoutGuide.layoutFrame.height > 100
            }, file: file, line: line)
        }
        let inputState = """
            (() => {
                const input = document.querySelector('.xterm-helper-textarea');
                const button = document.querySelector('[data-key="keyboard"]');
                return input && button ? {readOnly: input.readOnly, disabled: button.disabled} : null;
            })()
            """
        try await waitForWebKit {
            (try? await renderer.evaluateJavaScript(inputState)) as? [String: Bool] ==
                ["readOnly": true, "disabled": true]
        }
        XCTAssertNil(pasteKey(in: host.view))
        let id = try await acknowledgeInitialTab(in: model)
        XCTAssertEqual(model.terminalState, .active)
        try await waitForWebKit {
            (try? await renderer.evaluateJavaScript(inputState)) as? [String: Bool] ==
                ["readOnly": false, "disabled": false]
        }
        let closedKeyboard = """
            (() => {
                const editor = document.querySelector('.xterm-helper-textarea');
                return document.getElementById('terminal-closed-keys').offsetHeight > 0 &&
                    document.getElementById('terminal-custom-keys').offsetHeight === 0 &&
                    document.getElementById('keys').offsetHeight === 0 &&
                    (document.activeElement !== editor || editor.inputMode === 'none');
            })()
            """
        try await waitForWebKit { (try? await renderer.evaluateJavaScript(closedKeyboard)) as? Bool == true }
        try await waitForPasteKey(at: "terminal-closed-keys")
        try await assertTerminalKeyboardIcons(in: renderer, row: "terminal-closed-keys", host: host.view, label: "Terminal")
        XCTAssertTrue(findWebView(in: host.view) === renderer)
        let pasteboard = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: pasteboard.name) }
        let historyFile = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: historyFile) }
        let gestureHistory = RemotePasteHistory(fileURL: historyFile)
        func assertDoubleTapPastes(_ text: String, file: StaticString = #filePath, line: UInt = #line) async throws {
            let previousInput = model.terminalDisplay.onInput
            var received = Data()
            model.terminalDisplay.onInput = { received.append($0) }
            defer { model.terminalDisplay.onInput = previousInput }
            pasteboard.string = text
            model.terminalDisplay.pasteFromDoubleTap(using: pasteboard, history: gestureHistory)
            try await waitForWebKit({ received.count >= text.utf8.count }, file: file, line: line)
            XCTAssertEqual(received, Data(text.utf8), file: file, line: line)
        }
        var pasted = Data()
        let originalInput = model.terminalDisplay.onInput
        model.terminalDisplay.onInput = { pasted.append($0) }
        // A system paste delivery can finish after the user has switched tabs.
        // Only the renderer revision that owned the paste button may receive it.
        let revision = model.terminalDisplay.revision
        XCTAssertFalse(model.terminalDisplay.paste("wrong tab", into: UUID()))
        model.terminalDisplay.paste("コピー", into: revision)
        try await waitForWebKit { !pasted.isEmpty }
        XCTAssertEqual(String(decoding: pasted, as: UTF8.self), "コピー")
        model.terminalDisplay.onInput = originalInput
        try await assertDoubleTapPastes("closed keyboard")
        let stillClosed = try await renderer.evaluateJavaScript(closedKeyboard) as? Bool
        XCTAssertEqual(stillClosed, true)
        var profile = TerminalAppearance.standard
        for theme in [TerminalTheme.solarizedLight, .homebrew] {
            profile.selectTheme(theme)
            deliver(.terminal(.appearance(id: id, profile: profile)))
            try await waitForWebKit {
                let colors = try? await renderer.evaluateJavaScript("""
                    ['--terminal-foreground','--terminal-background'].map(name =>
                        document.documentElement.style.getPropertyValue(name))
                    """)
                return colors as? [String] == [profile.foreground, profile.background]
            }
        }
        XCTAssertTrue(findWebView(in: host.view) === renderer)
        try await renderer.evaluateJavaScript("document.querySelector('#terminal-closed-keys [data-key=OpenCustom]').click()")
        try await waitForWebKit {
            (try? await renderer.evaluateJavaScript("document.getElementById('terminal-custom-keys').offsetHeight > 0")) as? Bool == true
        }
        try await assertTerminalKeyboardIcons(in: renderer, row: "terminal-custom-keys", host: host.view, label: "Terminal")
        pasteboard.items = []
        model.terminalDisplay.pasteFromDoubleTap(using: pasteboard, history: gestureHistory)
        pasteboard.color = .blue
        XCTAssertFalse(pasteboard.hasStrings)
        model.terminalDisplay.pasteFromDoubleTap(using: pasteboard, history: gestureHistory)
        try await assertDoubleTapPastes("東京  例")
        XCTAssertEqual(gestureHistory.entries.map(\.text), ["東京  例", "closed keyboard"])
        // Exercise the mounted terminal's SwiftUI settings bridge as well as the page API.
        var repeated = Data()
        model.terminalDisplay.onInput = { repeated.append($0) }
        let holdAndCancel = """
            const key = document.querySelector('#terminal-custom-keys [data-key="a"]');
            const event = type => key.dispatchEvent(new PointerEvent(type,
                {button:0, pointerId:1, pointerType:'touch', bubbles:true, cancelable:true}));
            event('pointerdown');
            await new Promise(resolve => setTimeout(resolve, 300));
            event('pointercancel');
            """
        _ = try await renderer.callAsyncJavaScript(holdAndCancel, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertGreaterThanOrEqual(repeated.count, 2)
        XCTAssertTrue(repeated.allSatisfy { $0 == 0x61 })
        repeated.removeAll()
        _ = try await renderer.evaluateJavaScript("""
            (() => {
                const apply = peerTerminal.setCustomKeyboardPreferences;
                peerTerminal.setCustomKeyboardPreferences = (...values) => {
                    apply(...values);
                    window.appliedKeyboardDelay = values[2];
                };
                return true;
            })()
            """)
        preferences.set(20, forKey: terminalDelayKey)
        try await waitForWebKit {
            (try? await renderer.evaluateJavaScript("window.appliedKeyboardDelay === 2000")) as? Bool == true
        }
        _ = try await renderer.callAsyncJavaScript(holdAndCancel, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertTrue(repeated.isEmpty)
        _ = try await renderer.evaluateJavaScript("document.querySelector('#terminal-custom-keys [data-key=System]').click()")
        try await waitForSystemKeyboard(in: host)
        try await waitForPasteKey(at: "keys")
        try await assertTerminalKeyboardIcons(in: renderer, row: "keys", host: host.view, label: "Terminal")
        try await assertDoubleTapPastes("標準キーボード")
        XCTAssertEqual(gestureHistory.entries.map(\.text), ["標準キーボード", "東京  例", "closed keyboard"])
        try await waitForSystemKeyboard(in: host)
        // Returning from the connection page can reuse this active terminal and
        // its WebView. A new presentation must start closed even in that case.
        let reopened = UIHostingController(rootView: TerminalPage(model: model)
            .environment(\.voiceDraftAutoStartsRecording, false)
            .defaultAppStorage(preferences))
        window.rootViewController = reopened
        try await waitForWebKit {
            guard reopened.view.window === window, findWebView(in: reopened.view) === renderer,
                  reopened.view.keyboardLayoutGuide.layoutFrame.height <= 100 else { return false }
            return (try? await renderer.evaluateJavaScript(closedKeyboard)) as? Bool == true
        }
        func terminalViewport() async throws -> [Int] {
            let metric = try await renderer.evaluateJavaScript("""
                [document.querySelector('.terminal-viewport').clientWidth,
                 document.querySelector('.terminal-viewport').clientHeight,
                 document.querySelector('.xterm-rows').childElementCount]
                """)
            return try XCTUnwrap(metric as? [Int])
        }
        // UIKit can report the closed keyboard before WebKit finishes resizing
        // its viewport and xterm fits the rows. Measure the settled layout.
        var closedViewport = try await terminalViewport()
        var lastResize = ContinuousClock.now
        try await waitForWebKit {
            guard let current = try? await terminalViewport() else { return false }
            if current != closedViewport {
                closedViewport = current
                lastResize = .now
            }
            return lastResize.duration(to: .now) >= .milliseconds(400)
        }
        let terminalPaste = try XCTUnwrap(pasteKey(in: reopened.view))
        let terminalPasteFrame = terminalPaste.convert(terminalPaste.bounds, to: window)
        // The closed-row mic opens a native editor without focusing xterm or the system keyboard.
        _ = try await renderer.evaluateJavaScript("document.querySelector('#terminal-closed-keys [data-key=Dictation]').click()")
        func draftEditor(in view: UIView) -> UITextView? {
            if let editor = view as? UITextView, editor.accessibilityIdentifier == "terminal.dictation.editor" {
                return editor
            }
            return view.subviews.lazy.compactMap(draftEditor(in:)).first
        }
        try await waitForWebKit { draftEditor(in: reopened.view) != nil }
        XCTAssertNil(reopened.presentedViewController)
        let floatingField = try XCTUnwrap(draftEditor(in: reopened.view))
        XCTAssertFalse(floatingField.isFirstResponder)
        func checkClosedDraftPasteKey(line: UInt = #line) throws {
            let localPaste = try XCTUnwrap(pasteKey(in: reopened.view, id: "terminal.dictation.controls.paste"), line: line)
            let frame = localPaste.convert(localPaste.bounds, to: window)
            XCTAssertEqual(frame.minX, terminalPasteFrame.minX, accuracy: 1, line: line)
            XCTAssertEqual(frame.minY, terminalPasteFrame.minY, accuracy: 1, line: line)
            XCTAssertEqual(frame.width, terminalPasteFrame.width, accuracy: 1, line: line)
            XCTAssertEqual(frame.height, terminalPasteFrame.height, accuracy: 1, line: line)
            XCTAssertNil(pasteKey(in: reopened.view), "Only the draft can receive a paste while open", line: line)
        }
        try await waitForWebKit {
            let field = floatingField.convert(floatingField.bounds, to: window)
            let center = CGPoint(x: field.midX, y: field.midY)
            let hit = window.hitTest(center, with: nil)
            return (115...140).contains(field.width) &&
                field.height >= (floatingField.font?.lineHeight ?? 17) * 2 &&
                window.bounds.contains(field) && (hit?.isDescendant(of: floatingField) == true)
        }
        try checkClosedDraftPasteKey()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(bounds: reopened.view.bounds, format: format).image { _ in
            reopened.view.drawHierarchy(in: reopened.view.bounds, afterScreenUpdates: true)
        }
        let capture = XCTAttachment(image: image)
        capture.name = "Terminal after tapping the closed-row microphone"
        capture.lifetime = .keepAlways
        add(capture)
        XCTAssertTrue(try terminalDraftHasTwelveKeyBodies(image))
        try await waitForWebKit { (try? await terminalViewport()) == closedViewport }
        let localField = try XCTUnwrap(floatingField as? VoiceDraftTextView)
        func localKeyboard(in view: UIView) -> ScreenRepeatKeyboard? {
            if let keyboard = view as? ScreenRepeatKeyboard { return keyboard }
            return view.subviews.lazy.compactMap(localKeyboard(in:)).first
        }
        // The draft owns this WK keyboard, but xterm still reports its actual
        // available rows to the remote PTY. Hiding it restores the original grid.
        let resize = model.terminalDisplay.onRemoteResize
        var reportedRows: Int?
        model.terminalDisplay.onRemoteResize = { columns, rows, stableColumns, stableRows in
            reportedRows = rows
            resize?(columns, rows, stableColumns, stableRows)
        }
        localField.modeChanged(.custom)
        defer { model.terminalDisplay.onRemoteResize = resize }
        try await waitForWebKit {
            guard let local = localKeyboard(in: reopened.view), local.isReady,
                  let reserved = try? await renderer.evaluateJavaScript("document.getElementById('terminal-keyboard').offsetHeight") as? Int,
                  let viewport = try? await terminalViewport() else { return false }
            return abs(CGFloat(reserved) - local.bounds.height) < 1 &&
                viewport[0] == closedViewport[0] && viewport[1] < closedViewport[1] &&
                viewport[2] < closedViewport[2] && reportedRows == viewport[2]
        }
        localField.modeChanged(.closed)
        try await waitForWebKit {
            (try? await terminalViewport()) == closedViewport && reportedRows == closedViewport[2]
        }
        try checkClosedDraftPasteKey()
        func waitForDockedSystemGrid(file: StaticString = #filePath, line: UInt = #line) async throws {
            try await waitForWebKit({
                let keyboard = reopened.view.keyboardLayoutGuide.layoutFrame
                let rendererFrame = renderer.convert(renderer.bounds, to: reopened.view)
                guard keyboard.height > 100, abs(rendererFrame.maxY - keyboard.minY) <= 1,
                      let viewport = try? await terminalViewport(),
                      let accessory = try? await renderer.evaluateJavaScript("document.getElementById('keys').offsetHeight") as? Int else { return false }
                return accessory > 0 && viewport[1] < closedViewport[1] &&
                    viewport[2] < closedViewport[2] && reportedRows == viewport[2]
            }, file: file, line: line)
        }
        // Tap the draft field while only the closed row is present, then hide
        // the OS keyboard without dismissing the draft.
        XCTAssertTrue(localField.becomeFirstResponder())
        try await waitForDockedSystemGrid()
        let systemDraftPaste = try XCTUnwrap(pasteKey(in: reopened.view, id: "terminal.dictation.controls.paste"))
        let dockedKey = systemDraftPaste.convert(systemDraftPaste.bounds, to: window)
        let keyboardTop = reopened.view.convert(reopened.view.keyboardLayoutGuide.layoutFrame, to: window).minY
        XCTAssertEqual(dockedKey.maxY, keyboardTop - 6, accuracy: 1)
        // All twelve keys should still span the usable width above the system keyboard.
        let usableWidthValue = try await renderer.evaluateJavaScript("""
            (() => {
                const deck = getComputedStyle(document.getElementById('terminal-closed-keys'));
                return document.documentElement.clientWidth - Math.max(6, parseFloat(deck.paddingLeft))
                    - Math.max(6, parseFloat(deck.paddingRight));
            })()
            """)
        let usableWidth = try XCTUnwrap(usableWidthValue as? CGFloat)
        XCTAssertEqual(dockedKey.width * 12 + 11 * 3, usableWidth, accuracy: 2)
        localField.modeChanged(.closed)
        try await waitForWebKit {
            (try? await terminalViewport()) == closedViewport && reportedRows == closedViewport[2]
        }
        // Removing the local editor and handling the next tap run on separate
        // queues. Exercise a globe tap reaching the page just before a pending
        // native restore, rather than relying on simulator animation timing.
        _ = try await renderer.evaluateJavaScript("""
            (() => {
                const restore = peerTerminal.restorePhoneKeyboard;
                let tapped = false;
                window.tapGlobeAfterCancel = () => {
                    if (tapped) return;
                    tapped = true;
                    document.querySelector('#terminal-closed-keys [data-key=OpenSystem]').click();
                };
                peerTerminal.restorePhoneKeyboard = (...args) => {
                    if (args[0] === 'closed') window.tapGlobeAfterCancel();
                    return restore(...args);
                };
                window.removeRestoreHook = () => { peerTerminal.restorePhoneKeyboard = restore; };
            })()
            """)
        model.terminalDisplay.cancelDictationDraft()
        try await waitForWebKit { draftEditor(in: reopened.view) == nil }
        _ = try await renderer.evaluateJavaScript("window.tapGlobeAfterCancel()")
        try await waitForSystemKeyboard(in: reopened)
        _ = try await renderer.evaluateJavaScript("window.removeRestoreHook()")
        func focusedInput(in view: UIView) -> (any UIKeyInput)? {
            if view.isFirstResponder, let input = view as? any UIKeyInput { return input }
            return view.subviews.lazy.compactMap(focusedInput(in:)).first
        }
        var afterCancel = Data()
        model.terminalDisplay.onInput = { afterCancel.append($0) }
        try XCTUnwrap(focusedInput(in: renderer)).insertText("a")
        try await waitForWebKit { afterCancel == Data("a".utf8) }
        _ = try await renderer.evaluateJavaScript("document.querySelector('#keys [data-key=keyboard]').click()")
        try await waitForWebKit { (try? await renderer.evaluateJavaScript(closedKeyboard)) as? Bool == true }
        _ = try await renderer.evaluateJavaScript("document.querySelector('#terminal-closed-keys [data-key=Dictation]').click()")
        try await waitForWebKit { draftEditor(in: reopened.view) != nil }
        deliver(.terminal(.permission(true, allowsInput: false)))
        try await waitForWebKit {
            (try? await renderer.evaluateJavaScript(inputState)) as? [String: Bool] ==
                ["readOnly": true, "disabled": true]
        }
        try await waitForWebKit { draftEditor(in: reopened.view) == nil }
        XCTAssertEqual(model.terminalState, .active)
        deliver(.terminal(.permission(true, allowsInput: true)))
        try await waitForWebKit {
            (try? await renderer.evaluateJavaScript(inputState)) as? [String: Bool] ==
                ["readOnly": false, "disabled": false]
        }
        _ = try await renderer.evaluateJavaScript("document.querySelector('#terminal-closed-keys [data-key=OpenSystem]').click()")
        try await waitForSystemKeyboard(in: reopened)
        try await waitForDockedSystemGrid()
        let systemViewport = try await terminalViewport()
        let systemHeight = reopened.view.keyboardLayoutGuide.layoutFrame.height
        _ = try await renderer.evaluateJavaScript("document.querySelector('#keys [data-key=Dictation]').click()")
        try await waitForWebKit { draftEditor(in: reopened.view)?.isFirstResponder == true }
        try await waitForDockedSystemGrid()
        let draftViewport = try await terminalViewport()
        XCTAssertEqual(draftViewport[0], systemViewport[0])
        // Native text views and a WebKit textarea can request different IMEs.
        // Include the actual IME in the comparison so it is deducted exactly once.
        XCTAssertEqual(CGFloat(draftViewport[1]) + reopened.view.keyboardLayoutGuide.layoutFrame.height,
                       CGFloat(systemViewport[1]) + systemHeight, accuracy: 1)
        let editor = try XCTUnwrap(draftEditor(in: reopened.view))
        afterCancel.removeAll()
        func insertButton(in view: UIView) -> UIButton? {
            if let button = view as? UIButton, button.accessibilityIdentifier == "terminal.dictation.insert" { return button }
            return view.subviews.lazy.compactMap(insertButton(in:)).first
        }
        let insert = try XCTUnwrap(insertButton(in: reopened.view))
        var confirmed = Data()
        for text in ["Draft", "More"] {
            editor.becomeFirstResponder()
            editor.insertText(text)
            try await waitForWebKit { insert.isEnabled && editor.text == text }
            _ = try await renderer.evaluateJavaScript("peerTerminal.paste('stray keystrokes')")
            XCTAssertEqual(afterCancel, confirmed)
            insert.sendActions(for: .touchUpInside)
            confirmed.append(contentsOf: text.utf8)
            try await waitForWebKit { afterCancel == confirmed }
            try await waitForWebKit { editor.text.isEmpty }
            try await waitForWebKit { !insert.isEnabled }
            XCTAssertTrue(draftEditor(in: reopened.view) === editor)
        }
        editor.becomeFirstResponder()
        editor.insertText("Cancel")
        model.terminalDisplay.cancelDictationDraft()
        try await waitForSystemKeyboard(in: reopened)
        XCTAssertEqual(afterCancel, confirmed)

        _ = try await renderer.evaluateJavaScript("document.querySelector('#keys [data-key=keyboard]').click()")
        // Wait for the simulated host to acknowledge the closed grid before it
        // announces the shared PTY. Its previous resize reply travels through WebKit.
        try await waitForWebKit {
            guard (try? await terminalViewport()) == closedViewport else { return false }
            let hostRows = try? await transportView.evaluateJavaScript("window.terminalTestHostRows") as? Int
            return hostRows == closedViewport[2]
        }
        deliver(.terminal(.sizeControl(id: id, canResize: true, shared: true)))
        deliver(.terminal(.grid(id: id, columns: 96, rows: 45)))
        try await waitForWebKit { (try? await terminalViewport()[2]) == 45 }
        let sharedClosedViewport = try await terminalViewport()
        let sharedStableGrid = try XCTUnwrap(model.terminalDisplay.measuredStableGrid)
        _ = try await transportView.evaluateJavaScript("window.terminalTestResizeCount = 0")
        _ = try await renderer.evaluateJavaScript("document.querySelector('#terminal-closed-keys [data-key=OpenSystem]').click()")
        try await waitForSystemKeyboard(in: reopened)
        try await waitForWebKit {
            guard let viewport = try? await terminalViewport() else { return false }
            return viewport[1] < sharedClosedViewport[1] && viewport[2] == 45
        }
        try await Task.sleep(for: .milliseconds(450))
        let resizeCount = try await transportView.evaluateJavaScript("window.terminalTestResizeCount")
        XCTAssertEqual(resizeCount as? Int, 0)
        model.fitTerminalToThisDevice()
        try await waitForWebKit {
            (try? await transportView.evaluateJavaScript("typeof window.terminalTestTakeSizeControl === 'string'")) as? Bool == true
        }
        let fitFrame = try await transportView.evaluateJavaScript("window.terminalTestTakeSizeControl")
        XCTAssertEqual(TerminalFrame.decode(try XCTUnwrap(fitFrame as? String)),
                       .takeSizeControl(id: id, columns: sharedStableGrid.columns, rows: sharedStableGrid.rows))
        await model.reset()
    }

    @MainActor
    private func terminalDraftHasTwelveKeyBodies(_ image: UIImage) throws -> Bool {
        // SwiftUI draws these buttons into one view. Look for their twelve distinct
        // key backgrounds in the bottom strip of the actual mounted terminal.
        let source = try XCTUnwrap(image.cgImage)
        let rows = min(150, source.height)
        let strip = try XCTUnwrap(source.cropping(to: CGRect(x: 0, y: source.height - rows,
                                                             width: source.width, height: rows)))
        let width = strip.width
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: rows, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
        context.draw(strip, in: CGRect(x: 0, y: 0, width: width, height: rows))
        let pixels = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt32.self)
        for y in 0..<rows {
            let line = pixels.advanced(by: y * width)
            var keys = 0, start = 0
            for x in 1...width where x == width || line[x] != line[start] {
                let length = x - start
                if length >= width / 24 && length <= width / 10 { keys += 1 }
                start = x
            }
            if keys == 12 { return true }
        }
        return false
    }

    @MainActor
    private func openingTerminal(using preferences: UserDefaults, authenticatedPeer: PairingIdentity? = nil) async throws -> SessionModel {
        func identity() throws -> PairingIdentity {
            let keys = Curve25519.Signing.PrivateKey().rawRepresentation +
                Curve25519.KeyAgreement.PrivateKey().rawRepresentation
            return try PairingIdentity(keyMaterial: keys, defaults: preferences, now: Date.init)
        }
        let local = try identity()
        try local.pair(with: (authenticatedPeer ?? identity()).pairingCode)
        try authenticatedPeer?.pair(with: local.pairingCode)
        let model = SessionModel(role: .phone, identityProvider: { local }, cloudPreferences: preferences)
        let transportView = model.transport.webView
        try await waitForWebKit {
            (try? await transportView.evaluateJavaScript("typeof window.jika === 'object'")) as? Bool == true
        }
        try await transportView.evaluateJavaScript("""
            window.jika.createOffer = () => 'test offer';
            window.jika.sendTerminal = (token, {text}) => {
                const frame = JSON.parse(text);
                if (frame.openTab) window.terminalTestOpenFrame = text;
                if (frame.createTab) window.terminalTestCreateFrame = text;
                if (frame.input) (window.terminalTestInputs ??= []).push(text);
                if (frame.takeSizeControl) window.terminalTestTakeSizeControl = text;
                if (frame.resize) {
                    window.terminalTestResizeCount = (window.terminalTestResizeCount || 0) + 1;
                    window.terminalTestHostRows = frame.resize.rows;
                    // The viewer adopts an acknowledged host grid, just as a live shell does.
                    window.webkit.messageHandlers.peerEvents.postMessage({
                        token, event: 'terminal', value: JSON.stringify({grid: frame.resize})
                    });
                }
            };
            true;
            """)
        let deliver = try XCTUnwrap(model.transport.onEvent)
        await model.createOffer()
        XCTAssertEqual(model.phase, .awaitingAnswer)
        if let authenticatedPeer {
            _ = try await transportView.evaluateJavaScript("window.jika.acceptAnswer = () => ''; true")
            let offer = try authenticatedPeer.readOffer(model.outbound)
            model.inbound = try authenticatedPeer.makeAnswer(sdp: "test answer", for: offer.id)
            await model.acceptAnswer()
            XCTAssertEqual(model.phase, .connecting)
        }
        deliver(.connected(route: "test"))
        deliver(.terminalReady)
        deliver(.terminal(.permission(true, allowsInput: true)))
        model.openTerminal(columns: 80, rows: 24)
        let tab = TerminalTabInfo(id: UUID(), number: 1, title: "Test")
        deliver(.terminal(.tabs([tab])))
        XCTAssertEqual(model.terminalState, .opening)
        return model
    }

    @MainActor
    private func acknowledgeInitialTab(in model: SessionModel) async throws -> UUID {
        let transport = model.transport.webView
        try await waitForWebKit {
            (try? await transport.evaluateJavaScript("typeof window.terminalTestOpenFrame === 'string'")) as? Bool == true
        }
        let sent = try await transport.evaluateJavaScript("window.terminalTestOpenFrame")
        let frame = try XCTUnwrap(TerminalFrame.decode(try XCTUnwrap(sent as? String)))
        guard case let .openTab(attachment, _, _, _, _, _) = frame else {
            XCTFail("Missing terminal attachment")
            throw CocoaError(.fileReadCorruptFile)
        }
        let deliver = try XCTUnwrap(model.transport.onEvent)
        deliver(.terminal(.opened(id: attachment)))
        return attachment
    }

    @MainActor
    private func descendants<T: UIView>(_ type: T.Type, in node: UIView) -> [T] {
        if let match = node as? T { return [match] }
        return node.subviews.flatMap { descendants(type, in: $0) }
    }

    @MainActor
    private func fullSplitKeyboard(in root: UIView, file: StaticString = #filePath,
                                   line: UInt = #line) async throws -> WKWebView {
        var deck: WKWebView?
        try await waitForWebKit({
            let keyboards = descendants(ScreenRepeatKeyboard.self, in: root)
            guard keyboards.count == 1, let keyboard = keyboards.first, keyboard.isReady,
                  keyboard.accessibilityIdentifier == "terminal.split.keyboard",
                  let web = findWebView(in: keyboard) else { return false }
            let visible = try? await web.evaluateJavaScript("document.querySelector('#terminal-custom-keys [data-key=a]')?.offsetHeight > 0")
            if visible as? Bool == true { deck = web }
            return deck != nil
        }, file: file, line: line)
        return try XCTUnwrap(deck, file: file, line: line)
    }

    @MainActor
    private func sharedClosedRow(in root: UIView, terminals: [WKWebView], width: CGFloat,
                                 file: StaticString = #filePath, line: UInt = #line) async throws -> WKWebView {
        func rows() -> [WKWebView] {
            descendants(WKWebView.self, in: root).filter { $0.accessibilityIdentifier == "terminal.split.accessory" }
        }
        let visible = "document.querySelector('#terminal-closed-keys [data-key=Enter]')?.getBoundingClientRect().height > 0"
        try await waitForWebKit({
            let candidates = rows()
            guard candidates.count == 1, let row = candidates.first else { return false }
            return (try? await row.evaluateJavaScript(visible)) as? Bool == true
        }, file: file, line: line)
        let row = try XCTUnwrap(rows().first, file: file, line: line)
        XCTAssertEqual(row.bounds.width, width, accuracy: 2, file: file, line: line)
        let singleLine = try await row.evaluateJavaScript("""
            (() => {
                const keys = [...document.querySelectorAll('#terminal-closed-keys button')];
                const tops = new Set(keys.map(key => Math.round(key.getBoundingClientRect().top)));
                return keys.length > 1 && tops.size === 1 &&
                    !document.querySelector('#keys')?.offsetHeight && !document.querySelector('#terminal-custom-keys')?.offsetHeight;
            })()
            """)
        XCTAssertEqual(singleLine as? Bool, true, file: file, line: line)
        for pane in terminals {
            try await waitForWebKit({
                (try? await pane.evaluateJavaScript("""
                    document.getElementById('terminal-closed-keys')?.offsetHeight === 0 &&
                    document.getElementById('keys')?.offsetHeight === 0
                    """)) as? Bool == true
            }, file: file, line: line)
        }
        return row
    }

    @MainActor
    func testSharedClosedRowFollowsFocusBetweenTwoLiveTerminalAttachments() async throws {
        let suite = "JIKA.split.closed.focus." + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let model = try await openingTerminal(using: preferences)
        let leftID = try await acknowledgeInitialTab(in: model)
        let deliver = try XCTUnwrap(model.transport.onEvent)
        let first = try XCTUnwrap(model.remoteTerminalTabs.first)
        let second = TerminalTabInfo(id: UUID(), number: 2, title: "Other shell")
        deliver(.terminal(.permission(true, allowsInput: true, supportsSplit: true)))
        deliver(.terminal(.tabs([first, second])))
        model.openSecondaryTerminal(tabID: second.id)
        let right = try XCTUnwrap(model.secondaryTerminal)
        let rightID = try XCTUnwrap(right.id)
        deliver(.terminal(.opened(id: rightID)))

        func workspace(leftFocused: Bool) -> some View {
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    PhoneTerminalPane(model: model, attachment: model.primaryTerminal, paneFocused: leftFocused,
                                      sharedKeyboardMode: .closed, usesSharedKeyboard: true)
                    PhoneTerminalPane(model: model, attachment: right, paneFocused: !leftFocused,
                                      sharedKeyboardMode: .closed, usesSharedKeyboard: true)
                }
                SplitAccessoryBar(display: (leftFocused ? model.primaryTerminal : right).display, browser: nil,
                                  terminalWritable: true, mode: .closed, setMode: { _ in })
            }
            .defaultAppStorage(preferences)
        }

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let controller = UIHostingController(rootView: workspace(leftFocused: true))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; previous?.makeKey() }
        var expected: [TerminalFrame] = []
        for leftFocused in [true, false, true] {
            controller.rootView = workspace(leftFocused: leftFocused)
            let active = (leftFocused ? model.primaryTerminal : right).display
            let inactive = (leftFocused ? right : model.primaryTerminal).display
            try await waitForWebKit {
                active.acceptsSharedAccessory(target: active.revision) && !inactive.acceptsSharedAccessory(target: inactive.revision)
            }
            let row = try await sharedClosedRow(in: controller.view, terminals: [],
                                                width: controller.view.safeAreaLayoutGuide.layoutFrame.width)
            _ = try await row.evaluateJavaScript("document.querySelector('#terminal-closed-keys [data-key=Enter]').click()")
            expected.append(.input(id: leftFocused ? leftID : rightID, bytes: Data([13])))
            try await waitForWebKit {
                let count = try? await model.transport.webView.evaluateJavaScript("window.terminalTestInputs?.length ?? 0") as? Int
                return count == expected.count
            }
        }
        let sent = try await model.transport.webView.evaluateJavaScript("window.terminalTestInputs") as? [String]
        XCTAssertEqual(try XCTUnwrap(sent).compactMap(TerminalFrame.decode), expected)
        await model.reset()
    }

    @MainActor
    func testLandscapeTerminalSplitUsesEqualPanesAndKeepsFocusedTabInPortrait() async throws {
        let suite = "JIKA.terminal.split.layout." + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let model = try await openingTerminal(using: prefs)
        _ = try await acknowledgeInitialTab(in: model)
        let deliver = try XCTUnwrap(model.transport.onEvent)
        let first = try XCTUnwrap(model.remoteTerminalTabs.first)
        let second = TerminalTabInfo(id: UUID(), number: 2, title: "Second")
        deliver(.terminal(.permission(true, allowsInput: true, supportsSplit: true)))
        deliver(.terminal(.tabs([first, second])))

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let container = UIViewController()
        let page = UIHostingController(rootView: TerminalPage(model: model).defaultAppStorage(prefs))
        window.rootViewController = container
        window.makeKeyAndVisible()
        defer { window.isHidden = true; previous?.makeKey() }
        container.addChild(page)
        container.view.addSubview(page.view)
        page.view.frame = CGRect(x: 0, y: 0, width: 820, height: 390)
        page.didMove(toParent: container)

        func renderers(in view: UIView) -> [WKWebView] {
            if let web = view as? WKWebView { return [web] }
            return view.subviews.flatMap(renderers(in:))
        }
        try await waitForWebKit { (renderers(in: page.view).first?.bounds.width ?? 0) > 700 }
        model.openSecondaryTerminal(tabID: second.id)
        deliver(.terminal(.opened(id: try XCTUnwrap(model.secondaryTerminal?.id))))
        try await waitForWebKit {
            let panes = renderers(in: page.view).filter { abs($0.bounds.width * 2 - page.view.bounds.width) <= 2 }
            guard panes.count == 2 else { return false }
            let frames = panes.map { $0.convert($0.bounds, to: page.view) }.sorted { $0.minX < $1.minX }
            return abs(frames[0].width - frames[1].width) <= 1 && frames[0].width > 400 &&
                (0...1).contains(frames[1].minX - frames[0].maxX)
        }

        let panes = renderers(in: page.view).filter { abs($0.bounds.width * 2 - page.view.bounds.width) <= 2 }.sorted {
            $0.convert($0.bounds, to: page.view).minX < $1.convert($1.bounds, to: page.view).minX
        }
        let initialRow = try await sharedClosedRow(in: page.view, terminals: panes, width: page.view.bounds.width)
        try await assertTerminalKeyboardIcons(in: initialRow, row: "terminal-closed-keys", host: page.view, label: "Two terminals")
        _ = try await initialRow.evaluateJavaScript("document.querySelector('#terminal-closed-keys [data-key=OpenCustom]').click()")
        let deck = try await fullSplitKeyboard(in: page.view)
        try await assertTerminalKeyboardIcons(in: deck, row: "terminal-custom-keys", host: page.view, label: "Two terminals")
        XCTAssertNil(initialRow.window)
        XCTAssertEqual(deck.bounds.width, page.view.bounds.width, accuracy: 1)
        for pane in panes {
            let hidden = try await pane.evaluateJavaScript("document.getElementById('terminal-keyboard').hidden")
            XCTAssertEqual(hidden as? Bool, true)
        }
        _ = try await deck.evaluateJavaScript("document.querySelector('#terminal-custom-keys [data-key=a]').click()")
        let transport = model.transport.webView
        try await waitForWebKit {
            (try? await transport.evaluateJavaScript("window.terminalTestInputs?.length === 1")) as? Bool == true
        }
        let inputs = try await transport.evaluateJavaScript("window.terminalTestInputs")
        let frames = try XCTUnwrap(inputs as? [String]).compactMap(TerminalFrame.decode)
        XCTAssertEqual(frames, [.input(id: try XCTUnwrap(model.secondaryTerminal?.id), bytes: Data("a".utf8))])

        _ = try await deck.evaluateJavaScript("document.querySelector('#terminal-custom-keys [data-key=Hide]').click()")
        let closed = try await sharedClosedRow(in: page.view, terminals: panes, width: page.view.bounds.width)
        _ = try await closed.evaluateJavaScript("document.querySelector('#terminal-closed-keys [data-key=Enter]').click()")
        try await waitForWebKit {
            (try? await transport.evaluateJavaScript("window.terminalTestInputs?.length === 2")) as? Bool == true
        }
        let last = try await transport.evaluateJavaScript("window.terminalTestInputs.at(-1)") as? String
        XCTAssertEqual(TerminalFrame.decode(try XCTUnwrap(last)), .input(id: try XCTUnwrap(model.secondaryTerminal?.id), bytes: Data([13])))
        _ = try await closed.evaluateJavaScript("document.querySelector('#terminal-closed-keys [data-key=OpenSystem]').click()")
        try await waitForWebKit {
            page.view.layoutIfNeeded()
            guard page.view.keyboardLayoutGuide.layoutFrame.height > 100 else { return false }
            let systemRow = try? await closed.evaluateJavaScript("""
                document.querySelector('#keys [data-key=tab]')?.offsetHeight > 0 &&
                    document.getElementById('terminal-closed-keys').offsetHeight === 0
                """)
            return systemRow as? Bool == true
        }
        XCTAssertEqual(closed.bounds.width, page.view.bounds.width, accuracy: 1)
        for pane in panes {
            let height = try await pane.evaluateJavaScript("document.getElementById('keys').offsetHeight")
            XCTAssertEqual(height as? Int, 0)
        }
        try await waitForWebKit {
            let controls = descendants(RemotePasteKeyView.self, in: page.view).filter {
                $0.control.accessibilityIdentifier == "terminal.accessory.paste"
            }
            guard controls.count == 1, let key = controls.first,
                  let box = try? await closed.evaluateJavaScript("""
                      (() => { const b = document.querySelector('#keys [data-key=Paste]').getBoundingClientRect();
                          return [b.x, b.y, b.width, b.height]; })()
                      """) as? [CGFloat], box.count == 4, box[2] > 16 else { return false }
            let actual = key.convert(key.bounds, to: closed)
            return zip([actual.minX, actual.minY, actual.width, actual.height], box).allSatisfy { abs($0 - $1) <= 1 }
        }
        try await assertTerminalKeyboardIcons(in: closed, row: "keys", host: page.view, label: "Two terminals")
        _ = try await closed.evaluateJavaScript("document.querySelector('#keys [data-key=tab]').click()")
        try await waitForWebKit {
            (try? await transport.evaluateJavaScript("window.terminalTestInputs?.length === 3")) as? Bool == true
        }
        let systemInput = try await transport.evaluateJavaScript("window.terminalTestInputs.at(-1)") as? String
        XCTAssertEqual(TerminalFrame.decode(try XCTUnwrap(systemInput)),
                       .input(id: try XCTUnwrap(model.secondaryTerminal?.id), bytes: Data([9])))
        _ = try await closed.evaluateJavaScript("document.querySelector('#keys [data-key=keyboard]').click()")
        let hidden = try await sharedClosedRow(in: page.view, terminals: panes, width: page.view.bounds.width)
        _ = try await hidden.evaluateJavaScript("document.querySelector('#terminal-closed-keys [data-key=OpenCustom]').click()")
        _ = try await fullSplitKeyboard(in: page.view)

        page.view.frame = CGRect(x: 0, y: 0, width: 390, height: 820)
        try await waitForWebKit {
            renderers(in: page.view).count == 1 && model.secondaryTerminal == nil &&
                model.selectedRemoteTerminalTabID == second.id
        }
        deliver(.terminal(.opened(id: try XCTUnwrap(model.primaryTerminal.id))))
        try await waitForWebKit {
            let pane = renderers(in: page.view).first
            return (try? await pane?.evaluateJavaScript("document.getElementById('terminal-custom-keys').getBoundingClientRect().height > 0")) as? Bool == true
        }
        XCTAssertEqual(model.remoteTerminalTabs.map(\.id), [first.id, second.id])
        await model.reset()
    }

    @MainActor
    func testSplitTerminalRoutesPanelsIndependently() async throws {
        let suite = "JIKA.terminal.split." + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let model = try await openingTerminal(using: preferences)
        let transport = model.transport.webView
        let primaryID = try await acknowledgeInitialTab(in: model)
        let deliver = try XCTUnwrap(model.transport.onEvent)
        let first = try XCTUnwrap(model.remoteTerminalTabs.first)
        let second = TerminalTabInfo(id: UUID(), number: 2, title: "Second")
        deliver(.terminal(.tabs([first, second], allowsCreation: true)))
        model.openSecondaryTerminal(tabID: second.id)
        XCTAssertNil(model.secondaryTerminal, "An older host only supports one attachment")
        deliver(.terminal(.permission(true, allowsInput: true, supportsSplit: true)))
        model.openSecondaryTerminal(tabID: second.id)
        let right = try XCTUnwrap(model.secondaryTerminal)
        let rightID = try XCTUnwrap(right.id)
        XCTAssertNotEqual(primaryID, rightID)
        XCTAssertEqual(model.primaryTerminal.id, primaryID)
        deliver(.terminal(.outputFlow(id: rightID)))
        XCTAssertNotNil(right.display.onOutputConsumed)
        XCTAssertNil(model.terminalDisplay.onOutputConsumed)
        deliver(.terminal(.opened(id: rightID)))
        XCTAssertEqual(right.state, .active)
        deliver(.terminal(.output(id: rightID, bytes: Data("right-pane-output".utf8))))
        deliver(.terminal(.output(id: primaryID, bytes: Data("left-pane-output".utf8))))
        let leftScreen = String(decoding: try await model.terminalDisplay.snapshot(), as: UTF8.self)
        let rightScreen = String(decoding: try await right.display.snapshot(), as: UTF8.self)
        XCTAssertTrue(leftScreen.contains("left-pane-output"))
        XCTAssertFalse(leftScreen.contains("right-pane-output"))
        XCTAssertTrue(rightScreen.contains("right-pane-output"))
        XCTAssertFalse(rightScreen.contains("left-pane-output"))
        let rightRevision = right.display.revision
        model.sendTerminalInput(Data("left".utf8))
        XCTAssertTrue(model.sendTerminalCredential("right", into: rightRevision))
        try await waitForWebKit {
            (try? await transport.evaluateJavaScript("window.terminalTestInputs?.length === 2")) as? Bool == true
        }
        let input = try await transport.evaluateJavaScript("window.terminalTestInputs")
        let frames = try XCTUnwrap(input as? [String]).compactMap(TerminalFrame.decode)
        XCTAssertEqual(frames, [.input(id: primaryID, bytes: Data("left".utf8)),
                                .input(id: rightID, bytes: Data("right\r".utf8))])
        deliver(.terminal(.tabs([second], allowsCreation: true)))
        XCTAssertNil(model.secondaryTerminal)
        XCTAssertEqual(model.primaryTerminal.tabID, second.id)
        XCTAssertNotEqual(model.primaryTerminal.id, rightID)
        XCTAssertFalse(model.sendTerminalCredential("stale", into: rightRevision))
        deliver(.terminal(.opened(id: try XCTUnwrap(model.primaryTerminal.id))))
        model.createSecondaryTerminalTab()
        try await waitForWebKit {
            (try? await transport.evaluateJavaScript("typeof window.terminalTestCreateFrame === 'string'")) as? Bool == true
        }
        let create = try await transport.evaluateJavaScript("window.terminalTestCreateFrame")
        guard case let .createTab(request) = TerminalFrame.decode(try XCTUnwrap(create as? String)) else {
            return XCTFail("Expected a tab creation request")
        }
        model.closeSecondaryTerminal()
        let third = TerminalTabInfo(id: UUID(), number: 3, title: "New")
        deliver(.terminal(.tabs([second, third], allowsCreation: true)))
        deliver(.terminal(.tabCreated(requestID: request, tabID: third.id)))
        XCTAssertNil(model.secondaryTerminal, "A late reply cannot reopen a dismissed split")
        XCTAssertEqual(model.selectedRemoteTerminalTabID, second.id)
        await model.reset()
    }

    @MainActor
    func testImagePathPasteUsesActiveAttachmentAndShellPasteMode() async throws {
        let suite = "JIKA.terminal.imagePaste." + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let model = try await openingTerminal(using: prefs)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let controller = UIHostingController(rootView: TerminalPage(model: model))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; previous?.makeKey() }
        _ = try await acknowledgeInitialTab(in: model)
        let display = model.terminalDisplay
        try await waitForWebKit { display.canInsertImagePath }
        let renderer = try XCTUnwrap(findWebView(in: controller.view))
        let revision = display.revision
        var bytes = Data()
        display.onInput = { bytes.append($0) }
        let path = "/Users/test/Shared Files/It's $5/image.png"
        let quoted = "'/Users/test/Shared Files/It'\\''s $5/image.png'"
        XCTAssertEqual(TerminalImagePath.shellArgument(path), quoted)

        let plain = await display.pasteImageFilePath("/tmp/image.png", into: revision)
        XCTAssertTrue(plain)
        XCTAssertEqual(String(decoding: bytes, as: UTF8.self), "/tmp/image.png")
        bytes.removeAll()
        _ = try await renderer.callAsyncJavaScript(#"await peerTerminal.write(btoa('\x1b[?2004h'))"#,
                                                   arguments: [:], in: nil, contentWorld: .page)
        let pasted = await display.pasteImageFilePath(path, into: revision)
        XCTAssertTrue(pasted)
        XCTAssertEqual(String(decoding: bytes, as: UTF8.self), "\u{1b}[200~" + quoted + "\u{1b}[201~")
        bytes.removeAll()
        let stale = await display.pasteImageFilePath(path, into: UUID())
        let control = await display.pasteImageFilePath("/tmp/x\ncommand.png", into: revision)
        var checks = 0
        let revoked = await display.pasteImageFilePath(path, into: revision) { checks += 1; return checks == 1 }
        XCTAssertFalse(stale)
        XCTAssertFalse(control)
        XCTAssertFalse(revoked)
        XCTAssertTrue(bytes.isEmpty)
        await model.reset()
    }

    @MainActor
    func testTerminalPasteKeyAcceptsImagesOnlyDuringDedicatedGrantWithFileSharingOff() async throws {
        let suite = "JIKA.terminal.imageKey." + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        let peerSuite = suite + ".peer"
        let peerPrefs = try XCTUnwrap(UserDefaults(suiteName: peerSuite))
        defer {
            prefs.removePersistentDomain(forName: suite)
            peerPrefs.removePersistentDomain(forName: peerSuite)
        }
        let keys = Curve25519.Signing.PrivateKey().rawRepresentation + Curve25519.KeyAgreement.PrivateKey().rawRepresentation
        let peer = try PairingIdentity(keyMaterial: keys, defaults: peerPrefs, now: Date.init)
        let model = try await openingTerminal(using: prefs, authenticatedPeer: peer)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let controller = UIHostingController(rootView: TerminalPage(model: model))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; previousWindow?.makeKey() }
        let attachment = try await acknowledgeInitialTab(in: model)
        let fileGrant = UUID(), imageGrant = UUID()
        let path = "/tmp/JIKA-" + UUID().uuidString + ".png"
        let transport = model.transport.webView
        // The host returns its path only after the normal open/write/finish exchange.
        _ = try await transport.callAsyncJavaScript("""
            window.terminalImageOps = [];
            window.jika.sendFileFrame = (token, {text}) => {
                const request = JSON.parse(text).request;
                if (!request) return;
                if (request.grant.toLowerCase() !== imageGrant.toLowerCase())
                    throw Error('Incorrect image clipboard grant');
                const operation = Object.keys(request.body)[0];
                window.terminalImageOps.push(operation);
                const body = operation === 'finish' ? {savedTerminalImage: {path}} : {ok: {}};
                window.webkit.messageHandlers.peerEvents.postMessage({token, event: 'fileFrame',
                    value: JSON.stringify({response: {id: request.id, body}})});
            };
            """, arguments: ["imageGrant": imageGrant.uuidString, "path": path], in: nil, contentWorld: .page)
        let grant = try XCTUnwrap(model.transport.onFileTransferFrame)
        grant(.permission(grant: fileGrant, access: .off, name: ""))
        let image = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
        let providers = [NSItemProvider(object: image)]
        func pasteKey(in view: UIView) -> RemotePasteKeyView? {
            if let key = view as? RemotePasteKeyView, key.control.accessibilityIdentifier == "terminal.accessory.paste" { return key }
            return view.subviews.lazy.compactMap { pasteKey(in: $0) }.first
        }
        try await waitForWebKit { pasteKey(in: controller.view)?.control.target != nil }
        XCTAssertEqual(pasteKey(in: controller.view)?.canPaste(providers), false)
        grant(.permission(grant: fileGrant, access: .off, name: "", terminalImageGrant: imageGrant))
        XCTAssertEqual(model.files.access, .off)
        _ = try XCTUnwrap(model.terminalImagePasteTarget, "The signed-in viewer has received an image-only grant")
        try await waitForWebKit { pasteKey(in: controller.view)?.canPaste(providers) == true }
        pasteKey(in: controller.view)?.paste(itemProviders: providers)
        do {
            try await waitForWebKit {
                if model.terminalDisplay.imagePasteError != nil { return true }
                return (try? await transport.evaluateJavaScript("window.terminalTestInputs?.length >= 1")) as? Bool == true
            }
        } catch {
            let ops = try? await transport.evaluateJavaScript("window.terminalImageOps.join(',')")
            XCTFail("No input after paste. File operations: \(ops ?? "none"); can insert: \(model.terminalDisplay.canInsertImagePath); uploading: \(model.terminalDisplay.uploadingTerminalImage)")
            throw error
        }
        XCTAssertNil(model.terminalDisplay.imagePasteError, "Clipboard types: \(providers.flatMap(\.registeredTypeIdentifiers))")
        let frames = try await transport.evaluateJavaScript("window.terminalTestInputs || []") as? [String]
        XCTAssertEqual(try XCTUnwrap(frames).compactMap(TerminalFrame.decode), [.input(id: attachment, bytes: Data(path.utf8))])
        let operations = try await transport.evaluateJavaScript("window.terminalImageOps") as? [String]
        XCTAssertEqual(operations, ["openTerminalImage", "write", "finish"])
        grant(.permission(grant: fileGrant, access: .off, name: ""))
        try await waitForWebKit { pasteKey(in: controller.view)?.canPaste(providers) == false }
        XCTAssertNil(model.terminalImagePasteTarget)
        await model.reset()
    }

    @MainActor
    func testWritableTerminalMenuOffersPasteHistory() async throws {
        let suite = "JIKA.terminal.pasteMenu." + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let model = try await openingTerminal(using: preferences)
        _ = try await acknowledgeInitialTab(in: model)
        let terminal = TerminalPage(model: model)
        let rows = try await renderedRows(terminal.menu, height: 360, named: "Writable terminal menu")
        XCTAssertTrue(rows.contains { $0.localizedCaseInsensitiveContains("Paste History") }, rows.description)
        await model.reset()
    }

    @MainActor
    private func findWebView(in view: UIView) -> WKWebView? {
        if let web = view as? WKWebView { return web }
        return view.subviews.lazy.compactMap(findWebView(in:)).first
    }

    @MainActor
    func testBrowserAccessoryKeyKeepsTheOriginalTabAndPaneTarget() async throws {
        let suite = "JIKA.split.browser.accessory." + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let keys = Curve25519.Signing.PrivateKey().rawRepresentation + Curve25519.KeyAgreement.PrivateKey().rawRepresentation
        let peer = try PairingIdentity(keyMaterial: keys, defaults: prefs, now: Date.init)
        let model = try await openingTerminal(using: prefs, authenticatedPeer: peer)
        model.browser.channelOpened()
        model.browser.receive(.permission(grant: UUID()))
        XCTAssertTrue(model.browser.allowed)
        let tabs = RemoteBrowserTabs(session: model.browser, inSplitPane: true)
        let original = tabs.selectedTab.id
        let current = tabs.addTab()
        let keyboard = try XCTUnwrap(current.splitKeyboard)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        defer { window.isHidden = true; previous?.makeKey() }
        let field = BrowserKeyboardTextField.Editor()
        window.rootViewController?.view.addSubview(field)
        field.configure(custom: false, request: 0)
        XCTAssertTrue(field.isFirstResponder)
        keyboard.field = field
        keyboard.requestKeyboard = {}
        tabs.sendAccessoryInput(.text("old tab"), to: original)
        tabs.sendKeyboardInput(.text("closed keyboard"))
        tabs.sendAccessoryInput(.text("one"), to: current.id)
        tabs.performAccessoryKey("backspace", in: original)
        XCTAssertEqual(field.text, "one")
        tabs.performAccessoryKey("backspace", in: current.id)
        XCTAssertEqual(field.text, "on")
        keyboard.requestKeyboard = nil
        tabs.sendAccessoryInput(.text("unfocused pane"), to: current.id)
        XCTAssertEqual(field.text, "on")
        await model.reset()
    }

    @MainActor
    func testLandscapeTerminalOpensBrowserBesideLiveShellAndRestoresInputOnRevocation() async throws {
        let name = "JIKA.terminal.browserSplit." + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: name))
        let peerName = name + ".peer"
        let peerPreferences = try XCTUnwrap(UserDefaults(suiteName: peerName))
        defer {
            preferences.removePersistentDomain(forName: name)
            peerPreferences.removePersistentDomain(forName: peerName)
        }
        let keys = Curve25519.Signing.PrivateKey().rawRepresentation + Curve25519.KeyAgreement.PrivateKey().rawRepresentation
        let peer = try PairingIdentity(keyMaterial: keys, defaults: peerPreferences, now: Date.init)
        let model = try await openingTerminal(using: preferences, authenticatedPeer: peer)
        let attachment = try await acknowledgeInitialTab(in: model)
        model.browser.channelOpened()
        model.browser.receive(.permission(grant: UUID()))
        XCTAssertTrue(model.browser.allowed)

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let controller = UIHostingController(rootView: TerminalPage(model: model, onOpenURL: { _ in
            XCTFail("A landscape link should use the browser pane")
        }).defaultAppStorage(preferences).frame(width: 800, height: 340))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; previous?.makeKey() }
        try await waitForWebKit { model.terminalDisplay.canInsertImagePath }
        let terminal = try XCTUnwrap(findWebView(in: controller.view))
        let width = terminal.bounds.width
        // Reserve a free port for this viewer's local forwarding listener.
        let reserved = try BrowserPageTestServer()
        try await reserved.start()
        let port = reserved.port
        reserved.stop()
        let target = "http://localhost:\(port)/preview"
        let transport = model.transport.webView
        _ = try await terminal.callAsyncJavaScript("""
            window.webkit.messageHandlers.terminalEvents.postMessage({type:'openURL', url: target});
            """, arguments: ["target": target], in: nil, contentWorld: .page)
        try await waitForWebKit {
            !descendants(BrowserKeyboardWebView.self, in: controller.view).isEmpty && !model.terminalDisplay.canInsertImagePath
        }
        let browser = try XCTUnwrap(descendants(BrowserKeyboardWebView.self, in: controller.view).first)
        let left = terminal.convert(terminal.bounds, to: controller.view)
        let right = browser.convert(browser.bounds, to: controller.view)
        XCTAssertLessThanOrEqual(left.maxX, right.minX + 1)
        XCTAssertEqual(left.width, right.width, accuracy: 2)
        XCTAssertEqual(left.width + right.width, width, accuracy: 2)
        XCTAssertEqual(model.primaryTerminal.id, attachment)
        let tab = try XCTUnwrap(browser.navigationDelegate as? RemoteBrowserTab)
        // Use the actual link destination requested by the tab. The simulated peer has no web server.
        try await waitForWebKit { (tab.retryURL ?? browser.url)?.absoluteString == target }
        let destination = try XCTUnwrap(tab.retryURL ?? browser.url)
        tab.stopLoading()
        browser.loadSimulatedRequest(URLRequest(url: destination), responseHTML: "<input id='query'>")
        try await waitForWebKit {
            (try? await browser.evaluateJavaScript("!!document.getElementById('query')")) as? Bool == true
        }
        let initialRow = try await sharedClosedRow(in: controller.view, terminals: [terminal], width: width)
        _ = try await browser.evaluateJavaScript("document.getElementById('query').focus(); true")
        try await waitForWebKit { tab.splitKeyboard?.hasEditor == true }
        _ = try await initialRow.evaluateJavaScript("""
            [...document.querySelectorAll('[data-key=OpenCustom]')].find(key => key.offsetHeight > 0).click()
            """)
        try await waitForWebKit {
            descendants(ScreenRepeatKeyboard.self, in: controller.view).first?.isReady == true
        }
        let keyboards = descendants(ScreenRepeatKeyboard.self, in: controller.view)
        XCTAssertEqual(keyboards.count, 1)
        let keyboard = try XCTUnwrap(keyboards.first)
        XCTAssertEqual(keyboard.bounds.width, width, accuracy: 2)
        let localKeys = "document.getElementById('terminal-custom-keys').offsetHeight"
        let shellKeyHeight = try await terminal.evaluateJavaScript(localKeys) as? Int
        XCTAssertEqual(shellKeyHeight, 0)
        let keysView = try XCTUnwrap(findWebView(in: keyboard))
        try await assertTerminalKeyboardIcons(in: keysView, row: "terminal-custom-keys", host: controller.view, label: "Browser", browser: true)
        _ = try await keysView.evaluateJavaScript("document.querySelector('[data-key=b]').click(); true")
        try await waitForWebKit {
            (try? await browser.evaluateJavaScript("document.getElementById('query').value")) as? String == "b"
        }
        XCTAssertEqual(tab.url?.absoluteString, target)
        XCTAssertNil(model.browser.tabStore?.read(), "An unpinned split tab is session-only")
        let sentToShell = try await transport.evaluateJavaScript("window.terminalTestInputs?.length ?? 0") as? Int
        XCTAssertEqual(sentToShell, 0)

        _ = try await keysView.evaluateJavaScript("document.querySelector('#terminal-custom-keys [data-key=Hide]').click()")
        let row = try await sharedClosedRow(in: controller.view, terminals: [terminal], width: width)
        try await assertTerminalKeyboardIcons(in: row, row: "terminal-closed-keys", host: controller.view, label: "Browser", browser: true)
        // This input was focused programmatically, so explicitly blur its DOM editor after hiding the keyboard.
        _ = try await browser.evaluateJavaScript("document.activeElement.blur(); true")
        try await waitForWebKit { tab.splitKeyboard?.hasEditor == false }
        _ = try await row.evaluateJavaScript("document.querySelector('#terminal-closed-keys [data-key=Enter]').click()")
        _ = try await row.evaluateJavaScript("document.querySelector('#terminal-closed-keys [data-key=OpenSystem]').click()")
        try await waitForWebKit { tab.splitKeyboard?.field?.isFirstResponder == true }
        XCTAssertNil(tab.splitKeyboard?.field?.inputView)
        // Hardware-keyboard sessions keep the closed row while the address field has focus.
        let systemRow = try await row.evaluateJavaScript("document.getElementById('keys').offsetHeight > 0") as? Bool
        if systemRow == true {
            try await assertTerminalKeyboardIcons(in: row, row: "keys", host: controller.view, label: "Browser", browser: true)
        } else {
            let visible = try await row.evaluateJavaScript("document.getElementById('terminal-closed-keys').offsetHeight > 0")
            XCTAssertEqual(visible as? Bool, true)
        }
        _ = try await row.evaluateJavaScript("Array.from(document.querySelectorAll('[data-key=OpenCustom]')).find(b => b.offsetHeight > 0).click(); true")
        try await waitForWebKit {
            descendants(ScreenRepeatKeyboard.self, in: controller.view).first?.isReady == true && row.window == nil
        }
        let shellInputsAfterReopening = try await transport.evaluateJavaScript("window.terminalTestInputs?.length ?? 0") as? Int
        XCTAssertEqual(shellInputsAfterReopening, 0)

        model.browser.receive(.permission(grant: nil))
        try await waitForWebKit {
            browser.window == nil && terminal.bounds.width == width && model.terminalDisplay.canInsertImagePath
        }
        XCTAssertEqual(model.primaryTerminal.id, attachment)
        try await waitForWebKit {
            guard keyboard.window == nil else { return false }
            return (try? await terminal.evaluateJavaScript(localKeys)) as? Int ?? 0 > 0
        }
        _ = try await terminal.evaluateJavaScript("document.querySelector('#terminal-custom-keys [data-key=k]').click(); true")
        try await waitForWebKit {
            (try? await transport.evaluateJavaScript("window.terminalTestInputs?.length === 1")) as? Bool == true
        }
        let frames = try await transport.evaluateJavaScript("window.terminalTestInputs") as? [String]
        XCTAssertEqual(try XCTUnwrap(frames).compactMap(TerminalFrame.decode), [.input(id: attachment, bytes: Data("k".utf8))])
        await model.reset()
    }

    @MainActor
    func testTerminalCredentialOnlyReachesOriginalTabAfterTappingSend() async throws {
        let suite = "JIKA.terminal.credential." + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let model = try await openingTerminal(using: preferences)
        let transport = model.transport.webView
        let attachment = try await acknowledgeInitialTab(in: model)
        let deliver = try XCTUnwrap(model.transport.onEvent)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: TerminalPage(model: model))
        let previous = scene.keyWindow
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; previous?.makeKey() }
        let view = try XCTUnwrap(host.view)
        try await waitForWebKit {
            guard let web = self.findWebView(in: view) else { return false }
            return (try? await web.evaluateJavaScript("document.getElementById('terminal-closed-keys')?.offsetHeight > 0")) as? Bool == true
        }
        let renderer = try XCTUnwrap(findWebView(in: view))
        func control<T: UIControl>(_ type: T.Type, id: String, in root: UIView) -> T? {
            if let control = root as? T, control.accessibilityIdentifier == id { return control }
            return root.subviews.lazy.compactMap { control(type, id: id, in: $0) }.first
        }
        let history = RemotePasteHistory.shared.entries
        _ = try await renderer.evaluateJavaScript("""
            window.webkit.messageHandlers.terminalEvents.postMessage({type: 'passwordInput', systemKeyboard: false}); true
            """)
        try await waitForWebKit { control(UITextField.self, id: "password.input.field", in: view)?.isFirstResponder == true }
        let field = try XCTUnwrap(control(UITextField.self, id: "password.input.field", in: view))
        let send = try XCTUnwrap(control(UIButton.self, id: "password.input.send", in: view))
        let text = "利用者+example"
        field.insertText(text)
        try await waitForWebKit { send.isEnabled && field.text == text }
        let preview = XCTAttachment(image: UIGraphicsImageRenderer(bounds: view.bounds).image { _ in
            view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        })
        preview.name = "Terminal login input"
        preview.lifetime = .keepAlways
        add(preview)
        XCTAssertFalse(model.sendTerminalCredential(text, into: UUID()))
        let before = try await transport.evaluateJavaScript("window.terminalTestInputs?.length ?? 0")
        XCTAssertEqual(before as? Int, 0)
        send.sendActions(for: .touchUpInside)
        try await waitForWebKit {
            (try? await transport.evaluateJavaScript("window.terminalTestInputs?.length === 1")) as? Bool == true
        }
        let frame = try await transport.evaluateJavaScript("window.terminalTestInputs[0]")
        XCTAssertEqual(TerminalFrame.decode(try XCTUnwrap(frame as? String)), .input(id: attachment, bytes: Data((text + "\r").utf8)))
        XCTAssertEqual(RemotePasteHistory.shared.entries, history)
        try await waitForWebKit { field.window == nil }
        deliver(.terminal(.permission(true, allowsInput: false)))
        XCTAssertFalse(model.sendTerminalCredential(text, into: model.terminalDisplay.revision))
    }

    @MainActor
    private func waitForWebKit(_ condition: () async -> Bool,
                               file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while !(await condition()) {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting for WebKit to update", file: file, line: line)
                throw CocoaError(.userCancelled)
            }
            try await Task.sleep(for: .milliseconds(25))
        }
    }
    #endif

    @MainActor
    private func checkBundledTerminalOutputAndKeys(_ web: WKWebView, _ events: TerminalTestEvents) async throws {
        let keyboardChecked = expectation(description: "Keyboard button open and close events processed")
        var keyboardInputs: [Data] = []
        var keyboardPreferences: [Bool] = []
        events.input = { keyboardInputs.append($0) }
        events.receive = { body in
            switch body["type"] as? String {
            case "keyboardPreference":
                if let visible = body["visible"] as? Bool { keyboardPreferences.append(visible) }
            case "keyboardTestComplete": keyboardChecked.fulfill()
            default: break
            }
        }
        let focusStates = try await web.evaluateJavaScript("""
            (() => {
                peerTerminal.setHost(false);
                const input = document.querySelector('.xterm-helper-textarea');
                const keyboard = document.querySelector('[data-key="keyboard"]');
                const focused = () => document.activeElement === input;
                peerTerminal.showKeyboard();
                const beforeOpen = focused();
                peerTerminal.setActive(true);
                peerTerminal.showKeyboard();
                const afterOpen = focused();
                peerTerminal.setKeyboardVisible(true);
                keyboard.click();
                const afterClose = focused();
                peerTerminal.setKeyboardVisible(false);
                keyboard.click();
                const afterReopen = focused();
                input.blur();
                // A failed focus attempt may never produce a UIKit visibility notification.
                keyboard.click();
                const afterRetry = focused();
                peerTerminal.setActive(false);
                keyboard.click();
                window.webkit.messageHandlers.terminalEvents.postMessage({type: 'keyboardTestComplete'});
                return {beforeOpen, afterOpen, afterClose, afterReopen, afterRetry, afterDisable: focused()};
            })()
            """)
        await fulfillment(of: [keyboardChecked], timeout: 3)
        XCTAssertEqual(focusStates as? [String: Bool], [
            "beforeOpen": false, "afterOpen": true, "afterClose": false,
            "afterReopen": true, "afterRetry": true, "afterDisable": false
        ])
        XCTAssertEqual(keyboardPreferences, [false, true, true])
        XCTAssertTrue(keyboardInputs.isEmpty)
        try await web.evaluateJavaScript("peerTerminal.setActive(true)")

        let output = Data("TEMP\r\u{1B}[2Kcafé\u{1B}[?1h".utf8)
        // Divide a UTF-8 codepoint between separate writes.
        let split = try XCTUnwrap(output.firstIndex(of: 0xC3)) + 1
        for part in [output[..<split], output[split...]] {
            _ = try await web.callAsyncJavaScript("return await peerTerminal.write(bytes)",
                                                  arguments: ["bytes": part.base64EncodedString()],
                                                  in: nil, contentWorld: .page)
        }
        let snapshotResult = try await web.evaluateJavaScript("peerTerminal.serialize()")
        let snapshot = try XCTUnwrap(snapshotResult as? String)
        XCTAssertTrue(snapshot.contains("café"))
        XCTAssertFalse(snapshot.contains("TEMP"))
        XCTAssertTrue(snapshot.contains("\u{1B}[?1h"))

        let keys = expectation(description: "Touch keys use application cursor mode and send Ctrl-C")
        keys.expectedFulfillmentCount = 2
        var inputs: [Data] = []
        events.input = { bytes in inputs.append(bytes); keys.fulfill() }
        try await web.evaluateJavaScript("""
            peerTerminal.setAccessoryLayout([...jikaProgrammingAccessory.terminalDefaultKeys, 'shortcuts']);
            document.querySelector('[data-key="up"]').click();
            document.querySelector('[data-key="shortcuts"]').click();
            document.querySelector('[data-control="C"]').click();
            """)
        await fulfillment(of: [keys], timeout: 3)
        XCTAssertEqual(inputs, [Data([0x1B, 0x4F, 0x41]), Data([0x03])])

        // Only the host renderer may answer queries from the shared PTY.
        let hostReply = expectation(description: "Exactly one cursor-position response from the Mac renderer")
        events.input = { bytes in
            XCTAssertEqual(bytes.first, 0x1b)
            XCTAssertEqual(bytes.last, 0x52)
            hostReply.fulfill()
        }
        let query = Data("\u{1b}[6n".utf8).base64EncodedString()
        for host in [false, true] {
            _ = try await web.callAsyncJavaScript("peerTerminal.setHost(host); return await peerTerminal.write(query)",
                arguments: ["host": host, "query": query], in: nil, contentWorld: .page)
        }
        await fulfillment(of: [hostReply], timeout: 3)
    }

    @MainActor
    func testTouchTerminalSwitchesTabsOnlyForHorizontalSingleFingerSwipes() async throws {
        try await withBundledTerminal { web, events in
            let complete = expectation(description: "All synthetic touch sequences crossed the script message bridge")
            var switches: [Bool] = []
            var switchesByStep: [String: [Bool]] = [:]
            var inputs: [Data] = []
            events.input = { inputs.append($0) }
            events.receive = { body in
                switch body["type"] as? String {
                case "switchTab":
                    if let forward = body["forward"] as? Bool {
                        switches.append(forward)
                    } else {
                        XCTFail("A swipe must include its direction")
                    }
                case "touchTestStep":
                    if let name = body["name"] as? String {
                        switchesByStep[name] = switches
                        switches.removeAll()
                    }
                case "touchTestComplete": complete.fulfill()
                default: break
                }
            }

            try await web.evaluateJavaScript("""
                (() => {
                    const panel = document.getElementById('terminal');
                    const key = document.querySelector('[data-key="up"]');
                    const report = message => window.webkit.messageHandlers.terminalEvents.postMessage(message);
                    function dispatch(target, type, touches, changedTouches, time) {
                        // TouchEvent construction is unavailable on some desktop WebKit builds.
                        const event = new Event(type, {bubbles: true, cancelable: true});
                        Object.defineProperties(event, {
                            touches: {value: touches}, changedTouches: {value: changedTouches},
                            timeStamp: {value: time}
                        });
                        target.dispatchEvent(event);
                    }
                    let time = 1000;
                    function swipe(name, dx, dy, options = {}) {
                        const {target = panel, duration = 160, fingers = 1, canceled = false, scrollsFirst = false} = options;
                        const start = {identifier: 1, clientX: 150, clientY: 100};
                        const finish = {identifier: 1, clientX: 150 + dx, clientY: 100 + dy};
                        const touches = fingers === 1 ? [start] : [start, {...start, identifier: 2}];
                        dispatch(target, 'touchstart', touches, touches, time);
                        if (scrollsFirst) {
                            const scrolled = {...start, clientY: start.clientY + 30};
                            dispatch(target, 'touchmove', [scrolled], [scrolled], time + duration / 3);
                        }
                        if (canceled) dispatch(target, 'touchcancel', [], touches, time + duration / 2);
                        dispatch(target, 'touchend', [], [finish], time + duration);
                        time += 1000;
                        report({type: 'touchTestStep', name});
                    }

                    peerTerminal.setHost(false, true);
                    swipe('inactive', -100, 3);
                    peerTerminal.setActive(true);
                    swipe('left', -55, 3, {duration: 600});
                    swipe('vertical', 20, 100);
                    swipe('vertical before horizontal', 100, 2, {scrollsFirst: true});
                    swipe('short', 54, 2);
                    swipe('tap', 4, 2);
                    swipe('slow', 100, 2, {duration: 700});
                    swipe('two fingers', 100, 2, {fingers: 2});
                    swipe('canceled', 100, 2, {canceled: true});
                    swipe('keys', 100, 2, {target: key});
                    peerTerminal.hideKeyboard();
                    const selected = document.createTextNode('selected text');
                    panel.append(selected);
                    const range = document.createRange();
                    range.selectNodeContents(selected);
                    const selection = window.getSelection();
                    selection.removeAllRanges();
                    selection.addRange(range);
                    if (selection.isCollapsed) throw new Error('The swipe fixture did not select text');
                    swipe('selected text', 100, 2);
                    selection.removeAllRanges();
                    selected.remove();
                    swipe('right', 100, 3);
                    peerTerminal.setHost(false, false);
                    swipe('desktop renderer', -100, 3);
                    peerTerminal.setHost(true, false);
                    swipe('host renderer', -100, 3);
                    report({type: 'touchTestComplete'});
                })()
                """)
            await fulfillment(of: [complete], timeout: 3)
            XCTAssertEqual(switchesByStep, [
                "left": [true], "right": [false], "inactive": [], "host renderer": [], "desktop renderer": [],
                "vertical": [], "vertical before horizontal": [], "short": [], "tap": [], "slow": [], "two fingers": [],
                "canceled": [], "keys": [], "selected text": []
            ])
            XCTAssertTrue(switches.isEmpty)
            XCTAssertTrue(inputs.isEmpty)
        }
    }
}

extension TerminalRendererTests {
    @MainActor
    func testDuoNumberRowOverrideLastsForOneKeyboardOpening() async throws {
        try await withBundledTerminal { web, events in
            var input = Data()
            events.input = { input.append($0) }
            let complete = expectation(description: "Duo keyboard finished sending input")
            events.receive = { if $0["type"] as? String == "duoKeysComplete" { complete.fulfill() } }
            let result = try await web.callAsyncJavaScript("""
                // Exercise the Duo outer layout even in a narrow XCTest host window.
                const render = TerminalKeyboardLayout.render;
                TerminalKeyboardLayout.render = (custom, closed, options) =>
                    render(custom, closed, {...options, viewportWidth:466});
                peerTerminal.setHost(false, true);
                peerTerminal.setActive(true);
                peerTerminal.setKeyboardGeometry(466, 678, 0, 0, 34);
                peerTerminal.setCustomKeyboardPreferences(true, false);
                const custom = document.getElementById('terminal-custom-keys');
                const closed = document.getElementById('terminal-closed-keys');
                const key = name => custom.querySelector('[data-key="' + name + '"]');
                const open = () => closed.querySelector('[data-key="OpenCustom"]').click();
                const isFull = () => !!key('1') && custom.dataset.full === 'true';
                const isCompact = () => !key('1') && custom.dataset.full === 'false';
                function flick(button, dy) {
                    for (const [type, y] of [['pointerdown', 90], ['pointermove', 90 + dy], ['pointerup', 90 + dy]]) {
                        button.dispatchEvent(new PointerEvent(type, {
                            button: 0, pointerId: 5, pointerType: 'touch', clientY: y, bubbles: true, cancelable: true
                        }));
                    }
                }
                open();
                const initial = custom.dataset.family === 'c12' && isFull();
                key('NumberRow').click();
                const temporaryCompact = isCompact();
                peerTerminal.setCustomKeyboardPreferences(true, false);
                peerTerminal.setKeyboardGeometry(466, 678, 0, 0, 35);
                const heldThroughGeometry = isCompact();
                flick(key('w'), -30);
                flick(key('w'), 30);
                flick(key('Tab'), 30);
                const controls = custom.querySelectorAll('[data-key="Ctrl"]');
                flick(controls[1], 30);
                key('b').click();
                const ctrlContact = (index, type) => controls[index].dispatchEvent(new PointerEvent(type, {
                    pointerId:index+1, pointerType:'touch', button:0, bubbles:true, cancelable:true
                }));
                ctrlContact(0, 'pointerdown'); key('c').click();
                ctrlContact(1, 'pointerdown'); ctrlContact(0, 'pointerup'); key('a').click();
                ctrlContact(1, 'pointerup'); key('e').click();
                key('Hide').click();
                open();
                const restoredFull = isFull();
                flick(key('2'), 30);
                key('Shift').click(); key('2').click();
                flick(key('w'), 30);
                flick(key('w'), -30);
                peerTerminal.setCustomKeyboardPreferences(false, false);
                const appliedSetting = isCompact();
                key('NumberRow').click();
                const temporaryFull = isFull();
                key('NumberRow').click();
                const toggledBack = isCompact();
                key('NumberRow').click();
                key('System').click();
                peerTerminal.setKeyboardVisible(true);
                document.querySelector('#keys [data-key="OpenCustom"]').click();
                peerTerminal.setKeyboardVisible(false);
                const restoredCompact = isCompact();
                window.webkit.messageHandlers.terminalEvents.postMessage({type:'duoKeysComplete'});
                return {initial, temporaryCompact, heldThroughGeometry, restoredFull, appliedSetting,
                        temporaryFull, toggledBack, restoredCompact};
                """, arguments: [:], in: nil, contentWorld: .page)
            await fulfillment(of: [complete], timeout: 5)
            let states = try XCTUnwrap(result as? [String: Bool])
            for (check, passed) in states { XCTAssertTrue(passed, check) }
            XCTAssertEqual(input, Data("2@\u{1b}[Z\u{1b}b\u{03}\u{01}e2@@@".utf8))
        }
    }

    @MainActor
    func testDuoOuterLandscapeLayoutSelectionAndInput() async throws {
        try await withBundledTerminal { web, events in
            var input = Data()
            events.input = { input.append($0) }
            let complete = expectation(description: "Outer landscape keyboard finished sending input")
            events.receive = { if $0["type"] as? String == "landscapeKeysComplete" { complete.fulfill() } }
            let issues = try await web.callAsyncJavaScript(#"""
                const custom = document.getElementById('terminal-custom-keys');
                const closed = document.getElementById('terminal-closed-keys');
                const key = name => custom.querySelector('[data-key="' + name + '"]');
                const open = () => closed.querySelector('[data-key="OpenCustom"]').click();
                const failures = [];
                const check = (ok, message) => { if (!ok) failures.push(message); };
                const quote = String.fromCharCode(39), backquote = String.fromCharCode(96);
                function flick(name, dy) {
                    const button = key(name);
                    for (const [type, y] of [['pointerdown', 80], ['pointermove', 80 + dy], ['pointerup', 80 + dy]]) {
                        button.dispatchEvent(new PointerEvent(type, {
                            button:0, pointerId:2, pointerType:'touch', clientY:y, bubbles:true, cancelable:true
                        }));
                    }
                }
                // The WK test host can be narrower than either Duo screen. Supply the
                // matching content width while the app selects the layout from native geometry.
                let contentWidth;
                const render = TerminalKeyboardLayout.render;
                TerminalKeyboardLayout.render = (custom, closed, options) =>
                    render(custom, closed, {...options, viewportWidth:contentWidth});
                function geometry(width, height, left, right, bottom, viewportWidth = width, isPad = false) {
                    contentWidth = viewportWidth;
                    custom.parentElement.style.width = contentWidth + 'px';
                    peerTerminal.setKeyboardGeometry(width, height, left, right, bottom, isPad);
                }
                function verifyRows(full, width = 678, left = 50, right = 50) {
                    check(custom.dataset.full === String(full), 'mode ' + full);
                    const expected = [
                        full ? ['Tab', backquote, ...'qwertyuiop', '/', '-', quote] :
                               ['Esc', 'Tab', ...'qwertyuiop', '/', '-', 'Backspace'],
                        ['Shift', 'Ctrl', ...'asdfghjkl', '.', 'Up', 'Enter'],
                        ['Hide', 'System', ...'zxcvbnm', 'Space', 'Left', 'Down', 'Right', 'NumberRow']
                    ];
                    if (full) expected.unshift(['Esc', ...'1234567890', '=', '|', 'Backspace']);
                    check(expected.length === custom.childElementCount, 'row count');
                    if (expected.length !== custom.childElementCount) return;
                    const pitch = (width - left - right + 4) / 15;
                    const origin = custom.getBoundingClientRect().left + left;
                    for (const [index, names] of expected.entries()) {
                        const buttons = Array.from(custom.children[index].children);
                        check(buttons.map(button => button.dataset.key).join() === names.join(), 'row order ' + index);
                        let column = 0;
                        for (const button of buttons) {
                            const name = button.dataset.key;
                            const wide = name === 'Enter' || name === 'Space' || (full && name === 'Backspace');
                            const units = wide ? 2 : 1;
                            const frame = button.getBoundingClientRect();
                            check(Math.abs(frame.width - (units * pitch - 4)) < 1, 'width ' + name);
                            check(Math.abs(frame.left - (origin + column * pitch)) < 1, 'column ' + name);
                            column += units;
                        }
                        check(column === 15, 'column count ' + index);
                    }
                    check(key('Tab').dataset.down === 'ShiftTab', 'Tab reverse traversal');
                    check(key('w').dataset.down === '@' && key('w').dataset.up === (full ? undefined : '2'),
                          'W flicks');
                    if (full) {
                        check(key(backquote).dataset.down === '~' && key(quote).dataset.down === '"', 'quote keys');
                        check(!key('2').dataset.down && !key('2').dataset.up, 'tap-only 2');
                    } else {
                        check(key('z').dataset.down === backquote && key('x').dataset.down === '~', 'compact quotes');
                    }
                }
                peerTerminal.setHost(false, true);
                peerTerminal.setActive(true);
                peerTerminal.setCustomKeyboardPreferences(true, false);
                geometry(678, 466, 50, 50, 21);
                open();
                check(custom.dataset.family === 'c15', 'Duo outer landscape selects c15');
                verifyRows(false);
                flick('w', -30); flick('w', 30); flick('Tab', 30);
                key('Backspace').click();
                key('NumberRow').click();
                verifyRows(true);
                key(backquote).click(); flick(backquote, 30);
                flick(quote, 30); key('Shift').click(); key('2').click();
                key('Backspace').click();
                key('Hide').click(); open();
                check(custom.dataset.full === 'false', 'restore compact landscape preference');
                for (const [width, height, left, right] of [
                    [874, 402, 59, 59], [956, 440, 62, 50], [956, 440, 4, 4], [667, 375, 46, 46]
                ]) {
                    geometry(width, height, left, right, 17);
                    check(custom.dataset.family === 'c15', width + ' iPhone landscape');
                    verifyRows(false, width, left, right);
                    key('NumberRow').click();
                    verifyRows(true, width, left, right);
                    key('NumberRow').click();
                }
                geometry(874, 402, 59, 59, 17, 874, true);
                check(custom.dataset.family === 'c19', 'iPad landscape window');
                geometry(874, 402, 0, 0, 17, 460);
                check(custom.dataset.family === 'c12', 'narrowed iPhone landscape viewport');
                geometry(402, 874, 4, 4, 34);
                check(custom.dataset.family === 'c10', 'standard iPhone portrait');
                geometry(440, 956, 4, 4, 34);
                check(custom.dataset.family === 'c10', 'Pro Max portrait');
                geometry(669, 951, 10, 10, 24);
                check(custom.dataset.family === 'c15', 'Duo inner portrait');
                geometry(678, 466, 50, 50, 21, 460);
                check(custom.dataset.family === 'c10', 'narrowed viewport');
                geometry(466, 678, 4, 4, 34);
                check(custom.dataset.family === 'c12' && custom.dataset.full === 'true', 'Duo outer portrait');
                window.webkit.messageHandlers.terminalEvents.postMessage({type:'landscapeKeysComplete'});
                return failures;
                """#, arguments: [:], in: nil, contentWorld: .page)
            await fulfillment(of: [complete], timeout: 5)
            XCTAssertEqual(issues as? [String], [])
            XCTAssertEqual(input, Data("2@\u{1b}[Z\u{7f}\u{60}~\"@\u{7f}".utf8))
        }
    }

    @MainActor
    func testCustomKeyboardReferenceLayoutsAndSafeArea() async throws {
        try await withBundledTerminal { web, _ in
            let issues = try await web.evaluateJavaScript(#"""
                (() => {
                    const spec = window.jikaKeyboardSpec;
                    const wrapper = document.getElementById('terminal-keyboard');
                    const custom = document.getElementById('terminal-custom-keys');
                    const closed = document.getElementById('terminal-closed-keys');
                    wrapper.hidden = false;
                    custom.hidden = false;
                    wrapper.style.position = 'absolute';
                    wrapper.style.left = '0';
                    wrapper.style.bottom = '0';
                    const failures = [];
                    for (const screen of spec.screens) {
                        wrapper.style.width = screen.width + 'px';
                        const {width, height, pad} = screen;
                        const safeInsets = {left: pad.side, right: pad.side, bottom: pad.bottom};
                        const isPad = screen.id.startsWith('ipad-');
                        TerminalKeyboardLayout.render(custom, closed, {width, height, safeInsets, isPad});
                        if (custom.dataset.full !== 'false') failures.push(screen.id + ' should start compact');
                        for (const full of [false, true]) {
                            const result = TerminalKeyboardLayout.render(custom, closed, {width, height, safeInsets, isPad, full});
                            const check = (ok, message) => {
                                if (!ok) failures.push(screen.id + ' ' + (full ? 'full ' : 'compact ') + message);
                            };
                            check(result.family === screen.family && result.screen === screen.id, 'family/metrics');
                            const rows = spec.families[screen.family].rows.filter(row => full || !row.fullOnly);
                            check(rows.length === custom.childElementCount, 'row count');
                            if (screen.family === 'c12') {
                                const firstColumn = Array.from(custom.children, row => row.firstElementChild.dataset.key);
                                check(firstColumn.join() === (full ? 'Esc,`,Tab,Shift,Hide' : 'Esc,Tab,Shift,Hide'),
                                      'outer display left column');
                                const bottomRow = Array.from(custom.lastElementChild.children, button => button.dataset.key);
                                check(bottomRow.join() === 'Hide,System,Ctrl,Space,Ctrl,Left,Down,Right,NumberRow',
                                      'outer display bottom row');
                                const key = name => custom.querySelector('[data-key="' + name + '"]');
                                check(key('Enter').style.getPropertyValue('--key-units') === '2', 'two-unit Enter');
                                check(key('Tab').dataset.down === 'ShiftTab' && !key('ShiftTab'), 'Tab down flick');
                                const symbols = '!@#$%^&*()';
                                const numbers = '1234567890';
                                for (const [index, letter] of [...'qwertyuiop'].entries()) {
                                    check(key(letter).dataset.down === symbols[index], 'symbol on ' + letter);
                                    check(key(letter).dataset.up === (full ? undefined : numbers[index]), 'number on ' + letter);
                                    if (full) check(!key(numbers[index]).dataset.down, 'tap-only number ' + numbers[index]);
                                }
                            }
                            for (const [index, row] of rows.entries()) {
                                const buttons = Array.from(custom.children[index].children);
                                const layout = full ? row.keys : row.compactKeys ?? row.keys;
                                check(layout.length === buttons.length, 'key count');
                                layout.forEach((raw, column) => {
                                    const effective = !full && raw.compact ? raw.compact : raw;
                                    const key = typeof effective === 'string' ? {k: effective} : effective;
                                    const button = buttons[column];
                                    check(button.dataset.key === key.k, 'key ' + key.k);
                                    const label = button.querySelector('.key-label');
                                    const glyph = label?.querySelector('svg');
                                    const hasLabel = glyph
                                        ? glyph.getBBox().width > 0 && glyph.getBoundingClientRect().width > 0
                                        : Boolean(label?.textContent.trim());
                                    check(hasLabel, 'empty label ' + key.k);
                                    const flick = !key.c || !full;
                                    const down = full ? key.d : key.compactDown ?? key.d;
                                    check(button.dataset.down === (flick ? down : undefined), 'down ' + key.k);
                                    const up = full ? key.u : key.compactUp ?? key.u;
                                    check(button.dataset.up === (flick ? up : undefined), 'up ' + key.k);
                                    const frame = button.getBoundingClientRect();
                                    const bottom = wrapper.getBoundingClientRect().bottom;
                                    check(frame.left >= pad.side - 1 && frame.right <= width - pad.side + 1,
                                          'horizontal fit ' + key.k);
                                    check(frame.bottom <= bottom - pad.bottom + 1, 'bottom fit ' + key.k);
                                    check(Math.abs(frame.height - screen.keyH * (row.h ?? 1)) < 1, 'height ' + key.k);
                                });
                            }
                        }
                    }
                    custom.hidden = true;
                    closed.hidden = false;
                    const closedButtons = Array.from(closed.children);
                    if (closedButtons.map(button => button.dataset.key).join() !==
                        'OpenCustom,OpenSystem,Dictation,Paste,Esc,Tab,ShiftTab,Left,Down,Up,Right,Enter') {
                        failures.push('closed key order');
                    }
                    const firstWidth = closedButtons[0].getBoundingClientRect().width;
                    if (!closedButtons.every(button => Math.abs(button.getBoundingClientRect().width - firstWidth) < 1)) {
                        failures.push('closed keys must have equal widths');
                    }
                    const safeInsets = {left: 25, right: 70, bottom: 17};
                    TerminalKeyboardLayout.render(custom, closed, {width: 951, height: 669, safeInsets, full: false});
                    if (custom.dataset.family !== 'c19' || getComputedStyle(closed).paddingRight !== '70px' ||
                        getComputedStyle(closed).paddingBottom !== '17px') failures.push('runtime safe insets');
                    return failures;
                })()
                """#)
            XCTAssertEqual(issues as? [String], [])
        }
    }

    @MainActor
    func testMouseSelectionCopiesOnReleaseAndShiftClickUpdatesIt() async throws {
        try await withBundledTerminal { web, events in
            let finished = expectation(description: "Mouse selection events arrived in order")
            var copies = [String]()
            events.receive = { message in
                if message["type"] as? String == "copySelection", let text = message["text"] as? String {
                    copies.append(text)
                } else if message["type"] as? String == "mouseSelectionFinished" {
                    finished.fulfill()
                }
            }
            let selections = try await web.callAsyncJavaScript(#"""
                peerTerminal.setHost(true, false);
                peerTerminal.setGrid(24, 6, true);
                await peerTerminal.write(btoa('alpha beta gamma'));
                const paint = () => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
                await paint();
                const screen = document.querySelector('.xterm-screen');
                const bounds = screen.getBoundingClientRect();
                const row = document.querySelector('.xterm-rows').firstElementChild.getBoundingClientRect();
                function mouse(type, column, shiftKey = false) {
                    screen.dispatchEvent(new MouseEvent(type, {
                        bubbles: true, cancelable: true, view: window, detail: 1,
                        button: 0, buttons: type === 'mouseup' ? 0 : 1, shiftKey,
                        clientX: bounds.left + (column + 0.1) * bounds.width / 24,
                        clientY: row.top + row.height / 2
                    }));
                }
                mouse('mousedown', 0);
                mouse('mousemove', 5);
                mouse('mouseup', 5);
                await paint();
                const first = peerTerminal.selectedText();
                mouse('mousedown', 10, true);
                mouse('mouseup', 10, true);
                await paint();
                const adjusted = peerTerminal.selectedText();
                mouse('mousedown', 13);
                mouse('mouseup', 13);
                peerTerminal.findText('gamma', false, false);
                peerTerminal.selectAll();
                await peerTerminal.write(btoa('\x1b]52;c;cmVtb3Rl\x07'));
                await paint();
                window.webkit.messageHandlers.terminalEvents.postMessage({type: 'mouseSelectionFinished'});
                return [first, adjusted];
                """#, arguments: [:], in: nil, contentWorld: .page)
            await fulfillment(of: [finished], timeout: 5)
            XCTAssertEqual(selections as? [String], ["alpha", "alpha beta"])
            XCTAssertEqual(copies, ["alpha", "alpha beta"])
        }
    }
}
