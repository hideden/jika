import AppKit
import XCTest
@testable import JIKA

@MainActor
final class MenuBarIconTests: XCTestCase {
    func testOnlyTheIdleIconIsATemplate() {
        for dark in [false, true] {
            XCTAssertTrue(MenuBarIcon.makeImage(connected: false, darkMenuBar: dark).isTemplate)
            XCTAssertFalse(MenuBarIcon.makeImage(connected: true, darkMenuBar: dark).isTemplate)
        }
    }

    func testConnectedColorContrastsWithLightAndDarkMenuBars() throws {
        let onLight = try luminance(MenuBarIcon.connectedColor(darkMenuBar: false))
        let onDark = try luminance(MenuBarIcon.connectedColor(darkMenuBar: true))
        // WCAG contrast ratio against a white bar and against a black bar.
        XCTAssertGreaterThanOrEqual(1.05 / (onLight + 0.05), 4.5)
        XCTAssertGreaterThanOrEqual((onDark + 0.05) / 0.05, 4.5)
    }

    func testConnectedIconDiffersInShapeByADotAtTheLowerRight() throws {
        let dot = MenuBarIcon.connectedDot
        // The icon is drawn flipped: a larger y is lower.
        XCTAssertTrue(NSRect(origin: .zero, size: MenuBarIcon.size).contains(dot))
        XCTAssertGreaterThan(dot.minX, MenuBarIcon.size.width / 2)
        XCTAssertGreaterThan(dot.minY, MenuBarIcon.size.height / 2)
        XCTAssertGreaterThanOrEqual(dot.width, 4)

        for dark in [false, true] {
            let idle = try coverage(of: MenuBarIcon.makeImage(connected: false, darkMenuBar: dark))
            let connected = try coverage(of: MenuBarIcon.makeImage(connected: true, darkMenuBar: dark))
            // The mark keeps its place in both states: the base of the J, and nothing mirrored above it.
            for icon in [idle, connected] {
                XCTAssertGreaterThan(icon(9, 13.3), 0.5)
                XCTAssertLessThan(icon(9, 4.7), 0.5)
            }
            XCTAssertLessThan(idle(dot.midX, dot.midY), 0.5)
            XCTAssertGreaterThan(connected(dot.midX, dot.midY), 0.5)

            // The hook of the J reaches into the ring around the dot. It is cut back there, so the
            // dot stays a separate shape instead of thickening the corner of the mark.
            let radius = dot.width / 2 + MenuBarIcon.connectedDotClearance * 0.75
            let ring = (0..<32).map { step -> (x: CGFloat, y: CGFloat) in
                let angle = CGFloat(step) / 32 * 2 * .pi
                return (dot.midX + radius * cos(angle), dot.midY + radius * sin(angle))
            }
            XCTAssertTrue(ring.contains { idle($0.x, $0.y) > 0.5 })
            XCTAssertFalse(ring.contains { connected($0.x, $0.y) > 0.5 })
        }
    }

    func testStatusIconSettlesInTheMenuBarInsteadOfRedrawingItForever() async throws {
        let bar = NSStatusBar.system
        let item = bar.statusItem(withLength: NSStatusItem.variableLength)
        defer { bar.removeStatusItem(item) }
        let button = try XCTUnwrap(item.button)
        let icon = MenuBarStatusIcon(button: button)
        XCTAssertEqual(button.image?.isTemplate, true)
        icon.connected = true
        XCTAssertEqual(button.image?.isTemplate, false)
        XCTAssertNotEqual(button.toolTip, JIKABrand.name)

        // Drawing the menu bar's copies of the item reports an appearance change. Answering it with a new image
        // started the next redraw, which kept the app at full CPU for as long as it ran.
        try await Task.sleep(for: .seconds(1))
        var replaced = 0
        var shown = button.image.map(ObjectIdentifier.init)
        for _ in 0..<100 {
            try await Task.sleep(for: .milliseconds(20))
            let current = button.image.map(ObjectIdentifier.init)
            if current != shown { replaced += 1 }
            shown = current
        }
        XCTAssertEqual(replaced, 0)

        icon.connected = false
        XCTAssertEqual(button.image?.isTemplate, true)
        XCTAssertEqual(button.toolTip, JIKABrand.name)
    }

    /// Opacity at a point given in the icon's own coordinates (origin at the top left).
    private func coverage(of image: NSImage, scale: Int = 8) throws -> (CGFloat, CGFloat) -> CGFloat {
        let width = Int(image.size.width) * scale, height = Int(image.size.height) * scale
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                                                    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 32))
        bitmap.size = image.size
        let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        image.draw(in: NSRect(origin: .zero, size: image.size))
        context.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()
        return { x, y in
            let column = Int(x * CGFloat(scale)), row = Int(y * CGFloat(scale))
            guard x >= 0, y >= 0, column < width, row < height else { return 0 }
            return bitmap.colorAt(x: column, y: row)?.alphaComponent ?? 0
        }
    }

    private func luminance(_ color: NSColor) throws -> CGFloat {
        let rgb = try XCTUnwrap(color.usingColorSpace(.sRGB))
        let linear = [rgb.redComponent, rgb.greenComponent, rgb.blueComponent].map {
            $0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
    }
}
