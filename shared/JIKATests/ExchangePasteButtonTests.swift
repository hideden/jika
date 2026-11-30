#if os(iOS)
import SwiftUI
import XCTest
@testable import JIKA

final class ExchangePasteButtonTests: XCTestCase {
    @MainActor
    func testWholeButtonIsSystemPasteControlAndDeliversOnlyText() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        var pasted: [String] = []
        let delivered = expectation(description: "The invitation was pasted")
        let root = ExchangePasteButton(identifier: "guest.code.paste") {
            pasted.append($0)
            delivered.fulfill()
        }
        .frame(width: 280)
        let host = UIHostingController(rootView: root)
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true }
        host.view.layoutIfNeeded()

        let control = try XCTUnwrap(pasteControl(in: host.view))
        XCTAssertEqual(control.accessibilityIdentifier, "guest.code.paste")
        XCTAssertEqual(control.bounds.width, 280, accuracy: 1)
        XCTAssertGreaterThanOrEqual(control.bounds.height, 44)
        let target = try XCTUnwrap(control.target)
        let unsupported = NSItemProvider(object: UIImage())
        let invitation = NSItemProvider(object: "guest-invite" as NSString)
        target.paste?(itemProviders: [unsupported, invitation])
        await fulfillment(of: [delivered], timeout: 3)
        XCTAssertEqual(pasted, ["guest-invite"])
    }

    @MainActor
    func testSystemPasteColorsFollowTheAppThemeWhilePresented() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let paste = ExchangePasteButton(identifier: "guest.code.paste") { _ in }
        let host = UIHostingController(rootView: paste.environment(\.colorScheme, .light))
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true }

        for scheme: ColorScheme in [.light, .dark, .light] {
            host.rootView = paste.environment(\.colorScheme, scheme)
            host.view.layoutIfNeeded()
            let control = try XCTUnwrap(pasteControl(in: host.view))
            let light = scheme == .light
            XCTAssertEqual(control.traitCollection.userInterfaceStyle, light ? .light : .dark)
            XCTAssertEqual(control.layer.borderWidth, light ? 1 : 0)
            for (color, expected) in [
                (control.configuration.baseBackgroundColor, light ? 0xDBEADF : 0x72EC7A),
                (control.configuration.baseForegroundColor, light ? 0x0D7137 : 0x062A10)
            ] {
                let resolved = try XCTUnwrap(color).resolvedColor(with: control.traitCollection)
                var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, alpha: CGFloat = 0
                XCTAssertTrue(resolved.getRed(&r, green: &g, blue: &b, alpha: &alpha))
                XCTAssertEqual(r * 255, CGFloat((expected >> 16) & 255), accuracy: 1)
                XCTAssertEqual(g * 255, CGFloat((expected >> 8) & 255), accuracy: 1)
                XCTAssertEqual(b * 255, CGFloat(expected & 255), accuracy: 1)
                XCTAssertEqual(alpha, 1, accuracy: 0.001)
            }
        }
    }

    @MainActor
    private func pasteControl(in view: UIView) -> UIPasteControl? {
        if let control = view as? UIPasteControl { return control }
        return view.subviews.lazy.compactMap { self.pasteControl(in: $0) }.first
    }
}
#endif
