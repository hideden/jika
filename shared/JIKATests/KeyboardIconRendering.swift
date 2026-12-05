#if os(iOS)
import UIKit
import WebKit
import XCTest
@testable import JIKA

/// Regions use CSS viewport coordinates from getBoundingClientRect in the supplied web view.
@MainActor @discardableResult
func assertKeyboardInk(in web: WKWebView, regions: [String: CGRect],
                       file: StaticString = #filePath, line: UInt = #line) async throws -> UIImage {
    let configuration = WKSnapshotConfiguration()
    configuration.afterScreenUpdates = true
    let snapshot = try await web.takeSnapshot(configuration: configuration)
    try assertKeyboardInk(in: snapshot, regions: regions, file: file, line: line)
    return snapshot
}

@MainActor
func assertKeyboardInk(in snapshot: UIImage, regions: [String: CGRect],
                       file: StaticString = #filePath, line: UInt = #line) throws {
    let image = try XCTUnwrap(snapshot.cgImage, file: file, line: line)
    let scale = CGFloat(image.width) / snapshot.size.width
    for (name, rect) in regions {
        let pixels = rect.applying(CGAffineTransform(scaleX: scale, y: scale)).integral
        let crop = try XCTUnwrap(image.cropping(to: pixels), name, file: file, line: line)
        let gray = try XCTUnwrap(CGContext(data: nil, width: crop.width, height: crop.height, bitsPerComponent: 8,
            bytesPerRow: crop.width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
            name, file: file, line: line)
        gray.draw(crop, in: CGRect(x: 0, y: 0, width: crop.width, height: crop.height))
        let data = try XCTUnwrap(gray.data, file: file, line: line)
        let sorted = UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: crop.width * crop.height).sorted()
        // Ignore isolated antialiased outliers and accept the subdued disabled browser microphone.
        let n = sorted.count / 50
        XCTAssertGreaterThan(Int(sorted[sorted.count - 1 - n]) - Int(sorted[n]), 22, name, file: file, line: line)
    }
}

extension XCTestCase {
    @MainActor
    func assertTerminalKeyboardIcons(in web: WKWebView, row: String, host: UIView,
                                     label: String, browser: Bool = false,
                                     file: StaticString = #filePath, line: UInt = #line) async throws {
        let old = web.overrideUserInterfaceStyle
        defer { web.overrideUserInterfaceStyle = old }
        for style in [UIUserInterfaceStyle.light, .dark] {
            web.overrideUserInterfaceStyle = style
            let raw = try await web.callAsyncJavaScript("""
                for (let i = 0; i < 100 && matchMedia('(prefers-color-scheme: dark)').matches !== dark; i++)
                    await new Promise(resolve => setTimeout(resolve,20));
                if (matchMedia('(prefers-color-scheme: dark)').matches !== dark) throw Error('Keyboard appearance did not change');
                await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
                const group = document.getElementById(row), system = row === 'keys', custom = row === 'terminal-custom-keys';
                if (!group?.offsetHeight) throw Error(row + ' is hidden');
                const rect = node => {const r = node.getBoundingClientRect(); return [r.x,r.y,r.width,r.height]};
                const button = name => group.querySelector('[data-key="' + name + '"]');
                const icons = {}, errors = [];
                function find(key, selector, name = key) {
                    const painted = button(key)?.querySelector(selector);
                    if (!painted || painted.getBoundingClientRect().width < 4 || !painted.querySelector('path,rect,circle,text')) {
                        errors.push(name); return;
                    }
                    icons[name] = rect(painted);
                }
                if (system) {
                    for (const key of ['keyboard','OpenCustom','Dictation']) find(key, 'svg');
                    const pinned = group.querySelector('[data-pinned][data-icon=Enter]');
                    if (pinned?.querySelectorAll('svg').length !== 1) errors.push('pinned Return');
                    else if (pinned.offsetHeight) icons['pinned Return'] = rect(pinned.querySelector('svg'));
                } else if (custom) {
                    for (const key of ['Hide','System','Backspace','Shift','Enter']) find(key,'.key-label svg');
                    for (const key of ['CursorPad','PagePad','Shortcuts']) if (button(key)) find(key,'.key-label svg');
                    if (button('NumberRow')?.dataset.hold === 'Shortcuts') find('NumberRow', ':scope > svg', 'shortcuts hold');
                } else {
                    for (const key of ['OpenCustom','OpenSystem','Dictation','Enter']) find(key,'.key-label svg');
                }
                let paste = [];
                if (!custom) {
                    const mic = button('Dictation'), corner = getComputedStyle(mic,'::after');
                    if (mic.disabled !== browser || mic.dataset.hold !== 'PasswordInput' || corner.content === 'none') errors.push('Dictation hold state');
                    else {
                        const box = mic.getBoundingClientRect(), b = getComputedStyle(mic);
                        icons['credential hold'] = [box.left + parseFloat(b.borderLeftWidth) + parseFloat(corner.left),
                            box.bottom - parseFloat(b.borderBottomWidth) - parseFloat(corner.bottom) - parseFloat(corner.height),
                            parseFloat(corner.width),parseFloat(corner.height)];
                    }
                    const slot = button('Paste');
                    paste = rect(slot);
                    find('Paste', 'svg');
                    const size = icons.Paste?.[2];
                    const micSize = mic.querySelector('svg').getBoundingClientRect().width;
                    if (!slot.inert || Math.abs(size - micSize) > 1) errors.push('paste icon size');
                }
                return {icons, errors, paste};
                """, arguments: ["row": row, "dark": style == .dark, "browser": browser], in: nil, contentWorld: .page)
            let result = try XCTUnwrap(raw as? [String: Any], file: file, line: line)
            let mode = "\(label) \(row) \(style == .dark ? "dark" : "light")"
            XCTAssertEqual(result["errors"] as? [String], [], mode, file: file, line: line)
            let boxes = try XCTUnwrap(result["icons"] as? [String: [CGFloat]], file: file, line: line)
            func rect(_ values: [CGFloat]) -> CGRect {
                CGRect(x: values[0], y: values[1], width: values[2], height: values[3])
            }
            let regions = Dictionary(uniqueKeysWithValues: boxes.map { ("\(mode) \($0.key)", rect($0.value)) })
            let image = try await assertKeyboardInk(in: web, regions: regions, file: file, line: line)
            let attachment = XCTAttachment(image: image)
            attachment.name = mode
            attachment.lifetime = .keepAlways
            add(attachment)
            if let values = result["paste"] as? [CGFloat], values.count == 4 {
                func controls(_ node: UIView) -> [RemotePasteKeyView] {
                    if let key = node as? RemotePasteKeyView, key.control.accessibilityIdentifier == "terminal.accessory.paste" { return [key] }
                    return node.subviews.flatMap(controls)
                }
                func matchingCount(_ slot: CGRect) -> Int {
                    controls(host).filter { key in
                        let frame = key.convert(key.bounds, to: web)
                        return abs(frame.midX - slot.midX) < 2 && abs(frame.midY - slot.midY) < 2 &&
                            abs(frame.width - slot.width) < 2 && abs(frame.height - slot.height) < 2 &&
                            !key.isHidden && key.alpha > 0 && key.window != nil
                    }.count
                }
                var matches = matchingCount(rect(values))
                let deadline = ContinuousClock.now + .seconds(1)
                // WebKit reports accessory geometry to SwiftUI on a separate layout pass.
                while matches != 1 && ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(20))
                    let raw = try await web.callAsyncJavaScript("""
                        const r = document.getElementById(row).querySelector('[data-key="Paste"]').getBoundingClientRect();
                        return [r.x, r.y, r.width, r.height];
                        """, arguments: ["row": row], in: nil, contentWorld: .page)
                    let current = try XCTUnwrap(raw as? [CGFloat], file: file, line: line)
                    matches = matchingCount(rect(current))
                }
                XCTAssertEqual(matches, 1, mode + " native paste", file: file, line: line)
            }
        }
    }
}
#endif
