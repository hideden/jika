import UIKit

/// Display identity follows the scene when a keyboard occupies only part of its window.
struct KeyboardLayoutDisplay: Equatable {
    let size: CGSize
    let aspectRatio: CGFloat
    let horizontal: Bool
    let isPad: Bool
    let availableHeight: CGFloat

    @MainActor init(window: UIWindow, availableHeight: CGFloat? = nil) {
        let scene = window.windowScene
        size = scene?.screen.bounds.size ?? window.bounds.size
        let native = scene?.screen.nativeBounds.size ?? size
        aspectRatio = max(native.width, native.height) / max(1, min(native.width, native.height))
        let orientation = scene?.effectiveGeometry.interfaceOrientation ?? .unknown
        horizontal = orientation == .unknown ? window.bounds.width > window.bounds.height : orientation.isLandscape
        isPad = UIDevice.current.userInterfaceIdiom == .pad
        self.availableHeight = availableHeight ?? window.bounds.height
    }

    var json: [String: Any] {
        ["width": size.width, "height": size.height, "aspectRatio": aspectRatio,
         "horizontal": horizontal, "availableHeight": availableHeight]
    }
}
