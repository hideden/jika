import AppKit
import SwiftUI

@MainActor
enum MenuBarIcon {
    static let size = NSSize(width: 18, height: 18)
    /// The connected icon adds this dot at the lower right, so the state is visible by shape as well as colour.
    static let connectedDot = CGRect(x: 13.5, y: 13.5, width: 4.5, height: 4.5)
    /// The mark is cut back this far around the dot. Without the gap the two merge at menu bar size.
    static let connectedDotClearance: CGFloat = 1

    /// The brand green is too pale on a light menu bar, which gets the accent text green (#0D7137) instead.
    static func connectedColor(darkMenuBar: Bool) -> NSColor {
        darkMenuBar ? NSColor(JIKAStyle.brandGreen)
            : NSColor(srgbRed: 13 / 255, green: 113 / 255, blue: 55 / 255, alpha: 1)
    }

    static func makeImage(connected: Bool, darkMenuBar: Bool) -> NSImage {
        let color = (connected ? connectedColor(darkMenuBar: darkMenuBar) : .black).cgColor
        let dot = connectedDot
        let gap = dot.insetBy(dx: -connectedDotClearance, dy: -connectedDotClearance)
        let image = NSImage(size: size, flipped: true) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            var mark = JIKAMark().path(in: rect).cgPath
            if connected { mark = mark.subtracting(CGPath(ellipseIn: gap, transform: nil)) }
            context.setFillColor(color)
            context.addPath(mark)
            context.fillPath()
            if connected { context.fillEllipse(in: dot) }
            return true
        }
        image.isTemplate = !connected
        image.accessibilityDescription = "JIKA"
        return image
    }
}

/// Keeps the status item's icon in step with the connection and with the menu bar's light or dark look.
@MainActor
final class MenuBarStatusIcon {
    private struct Look: Equatable {
        var connected: Bool
        var dark: Bool
    }

    private let button: NSStatusBarButton
    private var appearanceObservation: NSKeyValueObservation?
    private var shown: Look?
    var connected = false {
        didSet { refresh() }
    }

    init(button: NSStatusBarButton) {
        self.button = button
        // The menu bar is light or dark depending on the wallpaper as well as the system appearance.
        appearanceObservation = button.observe(\.effectiveAppearance) { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.refresh() }
        }
        refresh()
    }

    private func refresh() {
        let look = Look(connected: connected,
                        dark: button.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua)
        // Drawing the item's copies in the menu bar switches the button's appearance for a moment, which reports
        // here again. Replacing an unchanged image would redraw the copies and keep the main thread busy.
        guard look != shown else { return }
        shown = look
        button.image = MenuBarIcon.makeImage(connected: look.connected, darkMenuBar: look.dark)
        let label = look.connected ? "\(JIKABrand.name) — \(L("connection.active"))" : JIKABrand.name
        button.toolTip = label
        button.setAccessibilityLabel(label)
    }
}
