import AppKit

/// A window that can grow to fit the currently visible shared terminal grid.
protocol TerminalGridWindow: AnyObject {}

enum TerminalGridWindowGeometry {
    static func grownFrame(_ frame: CGRect, requested: CGSize, on visible: CGRect) -> CGRect {
        guard requested.width.isFinite, requested.height.isFinite, !visible.isEmpty else { return frame }
        let width = max(frame.width, min(ceil(requested.width), floor(visible.width * 0.9)))
        let height = max(frame.height, min(ceil(requested.height), floor(visible.height * 0.9)))
        // Keep the top left anchored unless growth would put an edge off this display.
        let x = width > frame.width ? min(max(frame.minX, visible.minX), visible.maxX - width) : frame.minX
        let y = height > frame.height ? min(max(frame.maxY - height, visible.minY), visible.maxY - height) : frame.minY
        return CGRect(x: x, y: y, width: width, height: height)
    }
}
