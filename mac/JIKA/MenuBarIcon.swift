import AppKit
import SwiftUI

@MainActor
enum MenuBarIcon {
    static func makeImage(connected: Bool) -> NSImage {
        let color = (connected ? NSColor(JIKAStyle.brandGreen) : .black).cgColor
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.setFillColor(color)
            context.addPath(JIKAMark().path(in: rect).cgPath)
            context.fillPath()
            return true
        }
        image.isTemplate = !connected
        image.accessibilityDescription = "JIKA"
        return image
    }
}
