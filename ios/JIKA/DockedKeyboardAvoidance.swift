import SwiftUI
import UIKit

/// Keep a full-width footer in place when iPadOS undocks its software keyboard.
struct DockedKeyboardAvoidance: ViewModifier {
    var isEnabled = true
    @State private var isFloating = false

    static func isUndocked(keyboardFrame: CGRect, in bounds: CGRect, pixel: CGFloat) -> Bool {
        let overlap = bounds.intersection(keyboardFrame)
        guard !overlap.isEmpty else { return false }
        return overlap.width < bounds.width - pixel || overlap.maxY < bounds.maxY - pixel
    }

    func body(content: Content) -> some View {
        if UIDevice.current.userInterfaceIdiom == .pad {
            content
                .ignoresSafeArea(isEnabled && isFloating ? .keyboard : [], edges: .bottom)
                .background {
                    KeyboardFrameReader { isFloating = $0 }
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
        } else {
            content
        }
    }
}

private struct KeyboardFrameReader: UIViewRepresentable {
    var update: (Bool) -> Void

    final class ReaderView: UIView {
        var update: ((Bool) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self)
            guard window != nil else { return }
            for name in [UIResponder.keyboardWillChangeFrameNotification, UIResponder.keyboardDidChangeFrameNotification] {
                center.addObserver(self, selector: #selector(keyboardChanged(_:)), name: name, object: nil)
            }
        }

        @objc private func keyboardChanged(_ notification: Notification) {
            guard let window, let frame = notification.keyboardEndFrame(in: window) else { return }
            update?(DockedKeyboardAvoidance.isUndocked(keyboardFrame: frame, in: window.bounds,
                                                      pixel: 1 / traitCollection.displayScale))
        }
    }

    func makeUIView(context: Context) -> ReaderView { ReaderView() }

    func updateUIView(_ view: ReaderView, context: Context) { view.update = update }
}
