import CoreGraphics

/// The same top-left coordinate system is used to draw the video and to address the host.
struct ScreenViewport {
    let imageSize: CGSize
    let bounds: CGRect
    private(set) var zoom: CGFloat
    private(set) var center: CGPoint

    static let maximumZoom: CGFloat = 8

    init(imageSize: CGSize, bounds: CGRect, zoom: CGFloat = 1, center: CGPoint = CGPoint(x: 0.5, y: 0.5)) {
        self.imageSize = imageSize
        self.bounds = bounds
        self.zoom = min(max(zoom, 1), Self.maximumZoom)
        self.center = center
        constrainCenter()
    }

    private var scaledSize: CGSize {
        guard imageSize.width > 0, imageSize.height > 0, bounds.width > 0, bounds.height > 0 else { return .zero }
        let scale = min(bounds.width / imageSize.width, bounds.height / imageSize.height) * zoom
        return CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
    }

    var imageFrame: CGRect {
        let size = scaledSize
        return CGRect(x: bounds.midX - center.x * size.width, y: bounds.midY - center.y * size.height,
                      width: size.width, height: size.height)
    }

    func normalized(_ point: CGPoint) -> CGPoint? {
        let frame = imageFrame
        guard bounds.contains(point), frame.contains(point) else { return nil }
        return CGPoint(x: (point.x - frame.minX) / frame.width, y: (point.y - frame.minY) / frame.height)
    }

    /// Keep the image point between the fingers under their new midpoint, up to the screen's edges.
    mutating func magnify(to newZoom: CGFloat, keeping anchor: CGPoint, at location: CGPoint) {
        guard newZoom.isFinite else { return }
        zoom = min(max(newZoom, 1), Self.maximumZoom)
        let size = scaledSize
        guard size.width > 0, size.height > 0 else { return }
        center = CGPoint(x: anchor.x + (bounds.midX - location.x) / size.width,
                         y: anchor.y + (bounds.midY - location.y) / size.height)
        constrainCenter()
    }

    mutating func pan(by translation: CGPoint) {
        let size = scaledSize
        guard size.width > 0, size.height > 0 else { return }
        center.x -= translation.x / size.width
        center.y -= translation.y / size.height
        constrainCenter()
    }

    private mutating func constrainCenter() {
        let size = scaledSize
        guard size.width > 0, size.height > 0 else { return }
        guard zoom > 1 else {
            center = CGPoint(x: 0.5, y: 0.5)
            return
        }
        // A wide Mac screen may still fit vertically after a pinch on a portrait iPhone.
        // Allow the existing letterbox to move so the touched pixel stays under the fingers.
        func constrained(_ value: CGFloat, visible: CGFloat, image: CGFloat) -> CGFloat {
            let half = visible / (2 * image)
            return min(max(value, min(half, 1 - half)), max(half, 1 - half))
        }
        center.x = constrained(center.x, visible: bounds.width, image: size.width)
        center.y = constrained(center.y, visible: bounds.height, image: size.height)
    }
}
