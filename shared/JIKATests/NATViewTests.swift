import SwiftUI
import XCTest
@testable import JIKA

@MainActor
final class NATViewTests: XCTestCase {
    private let office = NATDiagnosis(ipv4: true, mapping: .addressPort, filtering: .addressPort)
    private let home = NATDiagnosis(ipv4: true, ipv6: true, mapping: .independent, filtering: .independent,
                                    gateway: .init(upnp: true, natPMP: true))

    #if os(iOS)
    func testSmallPhoneShowsRunAndCompareActionsAndTheDiagnosisCode() async throws {
        let start = try await renderedRows(NATDiagnosticView(), height: 680, named: "NAT start")
        let result = try await renderedRows(NATDiagnosticView(report: office), height: 680, named: "NAT result")
        XCTAssertTrue(start.joined().localizedCaseInsensitiveContains("Run Test"), start.description)
        XCTAssertTrue(result.joined().localizedCaseInsensitiveContains("Compare"), result.description)
        XCTAssertTrue(result.joined().contains("APDM-APDF"), result.description)
    }
    #else
    func testDesktopLayoutAndOptInRouterCheck() async throws {
        for report in [nil, home, office] {
            let size = NSSize(width: 620, height: 640)
            let host = NSHostingController(rootView: NATDiagnosticView(report: report))
            host.sizingOptions = []
            let window = NSWindow(contentViewController: host)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.setContentSize(size)
            window.orderFront(nil)
            let view = try XCTUnwrap(window.contentView)
            view.layoutSubtreeIfNeeded()
            await Task.yield()
            window.displayIfNeeded()
            func switches(_ node: NSView) -> [NSSwitch] {
                ([node as? NSSwitch].compactMap { $0 }) + node.subviews.flatMap { switches($0) }
            }
            if report == nil {
                let toggle = try XCTUnwrap(switches(view).first)
                XCTAssertEqual(toggle.state, .off)
                XCTAssertFalse(toggle.visibleRect.isEmpty)
            }
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            let image = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
            image.name = "NAT \(report?.code ?? "start")"
            image.lifetime = .keepAlways
            add(image)
        }
    }
    #endif
}
