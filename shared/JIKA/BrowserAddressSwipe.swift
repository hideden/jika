import SwiftUI

extension View {
    /// Attach to the address button only while it is displaying a URL.
    func browserAddressSwipe(_ selectNeighbor: @escaping (Int) -> Void) -> some View {
        let button = highPriorityGesture(
            DragGesture(minimumDistance: 12)
                .onEnded { drag in
                    if let offset = BrowserAddressSwipe.offset(for: drag.translation) {
                        selectNeighbor(offset)
                    }
                }
        )
        #if os(macOS)
        return button.background(BrowserTrackpadSwipe(selectNeighbor: selectNeighbor))
        #else
        return button
        #endif
    }
}

private enum BrowserAddressSwipe {
    static func offset(for translation: CGSize) -> Int? {
        let horizontal = abs(translation.width)
        guard horizontal >= 36, horizontal > 1.4 * abs(translation.height) else { return nil }
        return translation.width < 0 ? 1 : -1
    }
}

#if os(macOS)
/// AppKit delivers two-finger swipes as phased scroll-wheel events. Leave all
/// button, keyboard and VoiceOver interactions to the original SwiftUI button.
private struct BrowserTrackpadSwipe: NSViewRepresentable {
    let selectNeighbor: (Int) -> Void

    func makeNSView(context: Context) -> Region { Region() }

    func updateNSView(_ view: Region, context: Context) {
        view.selectNeighbor = selectNeighbor
    }

    static func dismantleNSView(_ view: Region, coordinator: ()) {
        view.removeMonitor()
    }

    final class Region: NSView {
        var selectNeighbor: (Int) -> Void = { _ in }
        private var monitor: Any?
        private var translation: CGSize?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            removeMonitor()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                MainActor.assumeIsolated { self?.observe(event) }
                return event
            }
        }

        func removeMonitor() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            translation = nil
        }

        private func observe(_ event: NSEvent) {
            guard let window, event.window === window, event.momentumPhase.isEmpty else { return }
            if event.phase.contains(.began) {
                let point = convert(event.locationInWindow, from: nil)
                let insideBar = bounds.intersection(visibleRect).contains(point)
                translation = insideBar && window.attachedSheet == nil ? .zero : nil
            }
            guard var delta = translation else { return }
            if event.phase.contains(.cancelled) {
                translation = nil
                return
            }
            // A leftward finger gesture goes to the next tab under either scroll preference.
            let sign: CGFloat = event.isDirectionInvertedFromDevice ? 1 : -1
            delta.width += event.scrollingDeltaX * sign
            delta.height += event.scrollingDeltaY * sign
            if event.phase.contains(.ended) {
                translation = nil
                if let offset = BrowserAddressSwipe.offset(for: delta) { selectNeighbor(offset) }
            } else {
                translation = delta
            }
        }
    }
}
#endif
