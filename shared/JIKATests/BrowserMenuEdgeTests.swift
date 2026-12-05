#if os(iOS)
import SwiftUI
import XCTest
@testable import JIKA

@MainActor
final class BrowserMenuEdgeTests: XCTestCase {
    func testBrowserMenuReachesRightEdgeBelowDuoSystemControls() async throws {
        guard #available(iOS 27.1, *) else { throw XCTSkip("Requires a Duo outer display") }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let previous = scene.keyWindow
        let model = SessionModel(role: .phone)
        let controller = UIHostingController(rootView: RemoteBrowserView(session: model.browser)
            .environment(\.colorScheme, .light))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; previous?.makeKey() }
        window.layoutIfNeeded()
        guard window.traitCollection.verticalBarEdge == .trailing, window.safeAreaInsets.right >= 44,
              window.bounds.height > window.bounds.width else { throw XCTSkip("Requires the right-side Duo system controls") }

        // Locate the circular ellipsis in the actual rendered browser. Its 36-point
        // visible glyph is centered inside a 44-point hit target, inset by 4 points.
        let glyph = try await rightmostGlyph(in: window)
        XCTAssertEqual(glyph.width, 36, accuracy: 2)
        XCTAssertEqual(glyph.height, 36, accuracy: 2)
        XCTAssertEqual(glyph.midX, window.bounds.maxX - 26, accuracy: 1)
        let target = CGRect(x: glyph.midX - 22, y: glyph.midY - 22, width: 44, height: 44)
        XCTAssertTrue(window.bounds.contains(target))
        XCTAssertFalse(window.reservedRegions(kind: .occlusion).contains { $0.frame.intersects(target) })

        // TerminalPage's two-pane container spans the camera side of the safe
        // area. Embedding the browser must keep its button in the right pane.
        let tabs = RemoteBrowserTabs(session: model.browser)
        let split = HStack(spacing: 0) {
            Color.white
            Divider()
            RemoteBrowserView(session: model.browser, tabs: tabs, inSplitPane: true,
                              hasInputFocus: true, onActivate: {}, onBack: {})
                .frame(minWidth: 0, maxWidth: .infinity)
        }
        .ignoresSafeArea(.container, edges: .trailing)
        .environment(\.locale, Locale(identifier: "en"))
        .environment(\.colorScheme, .light)
        window.rootViewController = UIHostingController(rootView: split)
        window.layoutIfNeeded()
        let splitGlyph = try await rightmostGlyph(in: window)
        XCTAssertEqual(splitGlyph.width, glyph.width, accuracy: 1)
        XCTAssertEqual(splitGlyph.height, glyph.height, accuracy: 1)
        XCTAssertEqual(splitGlyph.midX, glyph.midX, accuracy: 1)
    }

    private func rightmostGlyph(in window: UIWindow) async throws -> CGRect {
        // Wait for the first layout and the measured address bar height.
        try await Task.sleep(for: .milliseconds(250))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let screenshot = XCTAttachment(image: image)
        screenshot.name = "Duo browser menu at the right edge"
        screenshot.lifetime = .keepAlways
        add(screenshot)

        let cg = try XCTUnwrap(image.cgImage)
        let gray = try XCTUnwrap(CGContext(data: nil, width: cg.width, height: cg.height, bitsPerComponent: 8,
                                           bytesPerRow: cg.width, space: CGColorSpaceCreateDeviceGray(),
                                           bitmapInfo: CGImageAlphaInfo.none.rawValue))
        gray.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        let pixels = try XCTUnwrap(gray.data?.assumingMemoryBound(to: UInt8.self))
        // At the expected center column the blank page's trailing strip contains
        // just the ellipsis. Find its vertical extent first, excluding nearby text.
        let middle = (cg.height / 3)..<(cg.height * 2 / 3)
        let column = cg.width - 26
        let rows = middle.filter { pixels[$0 * gray.bytesPerRow + column] < 160 }
        let top = try XCTUnwrap(rows.first, "Ellipsis is missing from the browser's right edge")
        let bottom = try XCTUnwrap(rows.last)
        var bounds = CGRect.null
        for y in top...bottom {
            for x in (cg.width - 50)..<cg.width where pixels[y * gray.bytesPerRow + x] < 160 {
                bounds = bounds.union(CGRect(x: x, y: y, width: 1, height: 1))
            }
        }
        XCTAssertFalse(bounds.isNull)
        return bounds
    }
}
#endif
