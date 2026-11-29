import UIKit

@MainActor
enum ScreenKeyboardIcon {
    static let system = UIImage(systemName: "globe") ?? UIImage()
    static let hide = UIImage(systemName: "keyboard.chevron.compact.down") ?? UIImage()

    // Match the terminal's 24 × 22 vector glyph at its displayed height of 20 pt.
    static let custom: UIImage = UIGraphicsImageRenderer(size: CGSize(width: 22, height: 20)).image { renderer in
        let context = renderer.cgContext
        let scale: CGFloat = 20 / 22
        context.translateBy(x: (22 - 24 * scale) / 2, y: 0)
        context.scaleBy(x: scale, y: scale)
        context.setStrokeColor(UIColor.black.cgColor)
        context.setLineWidth(1.65)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.addPath(UIBezierPath(roundedRect: CGRect(x: 1.5, y: 3, width: 21, height: 16),
                                     cornerRadius: 3).cgPath)
        context.move(to: CGPoint(x: 6.5, y: 7))
        context.addLine(to: CGPoint(x: 9.3, y: 9.5))
        context.addLine(to: CGPoint(x: 6.5, y: 12))
        context.move(to: CGPoint(x: 11.7, y: 12))
        context.addLine(to: CGPoint(x: 16, y: 12))
        context.move(to: CGPoint(x: 6, y: 15.6))
        context.addLine(to: CGPoint(x: 7.3, y: 15.6))
        context.move(to: CGPoint(x: 9.8, y: 15.6))
        context.addLine(to: CGPoint(x: 17.6, y: 15.6))
        context.strokePath()
    }.withRenderingMode(.alwaysTemplate)
}
