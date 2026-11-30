import AppKit
import SwiftUI
import XCTest
@testable import JIKA

@MainActor
final class CameraWindowVisibilityTests: XCTestCase {
    func testSwiftUISheetInAppKitWindowBecomesVisibleAndDetachesOnDismissal() async throws {
        let presentation = Presentation()
        let size = NSSize(width: 300, height: 165)
        let visibleFrame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 800, height: 600)
        let panel = NSPanel(contentRect: NSRect(x: visibleFrame.maxX - size.width - 18,
                                               y: visibleFrame.minY + 28,
                                               width: size.width, height: size.height),
                            styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        // Keep the non-activating fixture visible when tests run beside another app or Space.
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.ignoresMouseEvents = true
        panel.title = "JIKA Camera Visibility Test"
        panel.contentViewController = NSHostingController(rootView: SheetPresenter(presentation: presentation))
        panel.orderFrontRegardless()
        defer { panel.close() }

        XCTAssertNil(panel.attachedSheet)
        XCTAssertNil(presentation.visible)
        try await waitFor("The AppKit presenter is onscreen", diagnose: {
            "app hidden: \(NSApp.isHidden), panel ordered: \(panel.isVisible), " +
                "active Space: \(panel.isOnActiveSpace), panel occlusion: \(panel.occlusionState.rawValue)"
        }) {
            presentation.mounted && panel.occlusionState.contains(.visible)
        }
        presentation.presentsSheet = true
        try await waitFor("The camera probe reports a visible AppKit sheet", diagnose: {
            let sheet = panel.attachedSheet
            return "probe: \(String(describing: presentation.visible)), " +
                "sheet ordered: \(String(describing: sheet?.isVisible)), " +
                "sheet occlusion: \(String(describing: sheet?.occlusionState.rawValue))"
        }) {
            panel.attachedSheet?.isVisible == true && panel.attachedSheet?.occlusionState.contains(.visible) == true &&
                presentation.visible == true
        }
        let sheet = try XCTUnwrap(panel.attachedSheet)

        presentation.presentsSheet = false
        try await waitFor("The AppKit sheet is dismissed") {
            panel.attachedSheet == nil && (presentation.visible == false || presentation.disappeared)
        }
        XCTAssertFalse(sheet.isVisible)
    }

    private func waitFor(_ description: String, diagnose: () -> String = { "" }, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(6)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("\(description). \(diagnose())")
                throw Timeout()
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private struct Timeout: Error {}

    private final class Presentation: ObservableObject {
        @Published var presentsSheet = false
        var mounted = false
        var visible: Bool?
        var disappeared = false
    }

    private struct SheetPresenter: View {
        @ObservedObject var presentation: Presentation

        var body: some View {
            Color.clear
                .frame(width: 300, height: 165)
                .onAppear { presentation.mounted = true }
                .sheet(isPresented: $presentation.presentsSheet) {
                    Color.clear
                        .frame(width: 220, height: 110)
                        .background(CameraWindowVisibility { presentation.visible = $0 })
                        .onDisappear { presentation.disappeared = true }
                }
        }
    }
}
