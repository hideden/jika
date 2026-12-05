import UIKit

extension Notification {
    @MainActor
    func keyboardEndFrame(in window: UIWindow) -> CGRect? {
        guard let screen = window.windowScene?.screen,
              let frame = userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return nil }
        if let source = object as? UIScreen, source !== screen { return nil }
        return window.convert(frame, from: screen.coordinateSpace)
    }
}

enum TerminalKeyboardInsets {
    @MainActor
    static func inWindow(_ window: UIWindow, keyboard: CGRect) -> UIEdgeInsets {
        var cameraEdge: UIRectEdge = []
        var occlusions: [CGRect] = []
        if #available(iOS 27.1, *) {
            let rtl = window.effectiveUserInterfaceLayoutDirection == .rightToLeft
            switch window.traitCollection.verticalBarEdge {
            case .leading: cameraEdge = rtl ? .right : .left
            case .trailing: cameraEdge = rtl ? .left : .right
            default: break
            }
            if !cameraEdge.isEmpty { occlusions = window.reservedRegions(kind: .occlusion).map(\.frame) }
        }
        return resolve(keyboard: keyboard, safeFrame: window.safeAreaLayoutGuide.layoutFrame,
                       cameraEdge: cameraEdge, occlusions: occlusions)
    }

    // All rectangles are in window coordinates. The Duo outer screen reserves
    // one side for its camera even when the keyboard sits entirely below it.
    static func resolve(keyboard: CGRect, safeFrame: CGRect, cameraEdge: UIRectEdge, occlusions: [CGRect]) -> UIEdgeInsets {
        guard !keyboard.isEmpty, !safeFrame.isEmpty else { return .zero }
        var left = max(0, safeFrame.minX - keyboard.minX)
        var right = max(0, keyboard.maxX - safeFrame.maxX)
        if cameraEdge == .left {
            left = occlusions.filter { $0.midX < keyboard.midX && keyboard.intersects($0) }
                .map { $0.maxX - keyboard.minX }.max() ?? 0
        } else if cameraEdge == .right {
            right = occlusions.filter { $0.midX >= keyboard.midX && keyboard.intersects($0) }
                .map { keyboard.maxX - $0.minX }.max() ?? 0
        }
        return UIEdgeInsets(top: 0, left: left, bottom: max(0, keyboard.maxY - safeFrame.maxY), right: right)
    }
}
