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
    func testSystemPasteFitsAtMaximumTypeWhenWidthChanges() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let received = expectation(description: "The compact system control delivers text")
        let button = ExchangePasteButton(identifier: "guest.code.paste") { value in
            XCTAssertEqual(value, "test-invitation")
            received.fulfill()
        }
        func root(width: CGFloat) -> some View {
            button.frame(width: width).environment(\.dynamicTypeSize, .accessibility5)
        }
        let host = UIHostingController(rootView: root(width: 360))
        host.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true }

        func renderedControl(width: CGFloat, mode: UIPasteControl.DisplayMode) async throws -> UIPasteControl {
            host.rootView = root(width: width)
            let deadline = ContinuousClock.now + .seconds(3)
            repeat {
                host.view.layoutIfNeeded()
                if let control = pasteControl(in: host.view),
                   control.configuration.displayMode == mode, abs(control.bounds.width - width) < 1,
                   control.traitCollection.preferredContentSizeCategory == .accessibilityExtraExtraExtraLarge,
                   control.intrinsicContentSize.height >= UIFont.preferredFont(forTextStyle: .body, compatibleWith: control.traitCollection).lineHeight {
                    return control
                }
                try await Task.sleep(for: .milliseconds(20))
            } while ContinuousClock.now < deadline
            XCTFail("Expected paste control mode \(mode.rawValue) at width \(width)")
            throw CocoaError(.coderInvalidValue)
        }

        let wide = try await renderedControl(width: 440, mode: .iconAndLabel)
        XCTAssertGreaterThanOrEqual(wide.bounds.height, wide.intrinsicContentSize.height)
        let narrowWidth = floor(wide.intrinsicContentSize.width) - 10
        let compact = try await renderedControl(width: narrowWidth, mode: .iconOnly)
        XCTAssertGreaterThanOrEqual(compact.bounds.width, compact.intrinsicContentSize.width)
        XCTAssertGreaterThanOrEqual(compact.bounds.height, compact.intrinsicContentSize.height)
        try XCTUnwrap(compact.target).paste?(itemProviders: [NSItemProvider(object: "test-invitation" as NSString)])
        _ = try await renderedControl(width: 440, mode: .iconAndLabel)
        await fulfillment(of: [received], timeout: 3)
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
        guard !view.isHidden else { return nil }
        if let control = view as? UIPasteControl { return control }
        return view.subviews.lazy.compactMap { self.pasteControl(in: $0) }.first
    }
}
#endif
