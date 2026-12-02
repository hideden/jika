import SwiftUI

/// Bounds of the editing area above the keyboard, in the window's coordinate space.
struct DraftPanelBounds {
    static let margin: CGFloat = 8

    let region: CGRect
    let panelSize: CGSize

    fileprivate func origin(for saved: CGPoint?, initial: UnitPoint, by delta: CGSize) -> CGPoint {
        let horizontal = travel(in: region.width, panelLength: panelSize.width)
        let vertical = travel(in: region.height, panelLength: panelSize.height)
        var x = horizontal.lowerBound + initial.x * (horizontal.upperBound - horizontal.lowerBound)
        var y = vertical.lowerBound + initial.y * (vertical.upperBound - vertical.lowerBound)
        if let saved {
            if region.contains(CGRect(origin: saved, size: panelSize)) {
                x = saved.x - region.minX
                y = saved.y - region.minY
            } else {
                // Rest the panel's bottom-left corner just above the keyboard's top-left.
                x = horizontal.lowerBound
                y = vertical.upperBound
            }
        }
        return CGPoint(x: region.minX + min(horizontal.upperBound, max(horizontal.lowerBound, x + delta.width)),
                       y: region.minY + min(vertical.upperBound, max(vertical.lowerBound, y + delta.height)))
    }

    private func travel(in length: CGFloat, panelLength: CGFloat) -> ClosedRange<CGFloat> {
        let space = max(0, length - panelLength)
        let inset = min(Self.margin, space / 2)
        return inset...(space - inset)
    }
}

struct DraftPanelPlacement: DynamicProperty {
    enum Kind: String {
        case voice, helper

        var storageKey: String { "keyboard.inputPanel." + rawValue + ".origin" }
        fileprivate var initial: UnitPoint { UnitPoint(x: 0.5, y: self == .voice ? 0.68 : 0.08) }
    }

    private let kind: Kind
    @AppStorage private var storedOrigin: Data?

    init(_ kind: Kind) {
        self.kind = kind
        _storedOrigin = AppStorage(kind.storageKey)
    }

    private var savedOrigin: CGPoint? {
        storedOrigin.flatMap { try? JSONDecoder().decode(CGPoint.self, from: $0) }
    }

    func offset(in bounds: DraftPanelBounds, by translation: CGSize = .zero) -> CGSize {
        let point = bounds.origin(for: savedOrigin, initial: kind.initial, by: translation)
        return CGSize(width: point.x - bounds.region.minX, height: point.y - bounds.region.minY)
    }

    func move(by translation: CGSize, in bounds: DraftPanelBounds) {
        guard translation != .zero, bounds.panelSize.width > 0, bounds.panelSize.height > 0 else { return }
        let previous = savedOrigin
        let point = bounds.origin(for: previous, initial: kind.initial, by: translation)
        // Resizing can temporarily put the saved point outside the visible area.
        // Only an explicit move replaces it, so unfolding can restore it again.
        if point != previous, let data = try? JSONEncoder().encode(point) {
            storedOrigin = data
        }
    }
}
