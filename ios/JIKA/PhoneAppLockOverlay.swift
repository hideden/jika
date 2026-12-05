import Combine
import SwiftUI
import UIKit

struct PhoneAppLockOverlay: UIViewRepresentable {
    let appLock: PhoneAppLock
    @Environment(\.colorScheme) private var colorScheme

    func makeUIView(context: Context) -> Anchor {
        Anchor(appLock: appLock)
    }

    func updateUIView(_ view: Anchor, context: Context) {
        view.updateAppearance(colorScheme)
    }

    static func dismantleUIView(_ view: Anchor, coordinator: ()) {
        view.detach()
    }

    final class Anchor: UIView {
        private let appLock: PhoneAppLock
        private weak var appWindow: UIWindow?
        private weak var scene: UIWindowScene?
        private var sceneIsActive = false
        private var shield: UIWindow?
        private var appearance: UIUserInterfaceStyle = .unspecified
        private var lockObservation: AnyCancellable?
        private var wasLocked = false

        init(appLock: PhoneAppLock) {
            self.appLock = appLock
            super.init(frame: .zero)
            isUserInteractionEnabled = false
            accessibilityElementsHidden = true
        }

        required init?(coder: NSCoder) { nil }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            // UIKit can detach the presenting view while a full-screen controller covers it.
            // Keep protecting that scene until SwiftUI dismantles the anchor or moves it to another scene.
            guard let scene = window?.windowScene, self.scene !== scene else { return }
            detach()
            appWindow = window
            self.scene = scene
            sceneIsActive = scene.activationState == .foregroundActive
            // SwiftUI can deliver scenePhase after UIKit has started taking the app switcher snapshot.
            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(willDeactivate), name: UIScene.willDeactivateNotification, object: scene)
            center.addObserver(self, selector: #selector(didActivate), name: UIScene.didActivateNotification, object: scene)
            // The presenter may stop receiving SwiftUI updates under a full-screen cover.
            lockObservation = appLock.objectWillChange.receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.updateShield() }
            updateShield()
        }

        func detach() {
            NotificationCenter.default.removeObserver(self)
            lockObservation = nil
            shield?.isHidden = true
            shield?.windowScene = nil
            shield = nil
            appWindow = nil
            scene = nil
            wasLocked = false
        }

        func updateAppearance(_ scheme: ColorScheme) {
            appearance = scheme == .dark ? .dark : .light
            updateShield()
        }

        @objc private func willDeactivate() {
            sceneIsActive = false
            updateShield()
        }

        @objc private func didActivate() {
            sceneIsActive = true
            updateShield()
        }

        private func updateShield() {
            guard let scene, appLock.isEnabled else {
                shield?.isHidden = true
                return
            }
            if shield == nil {
                let window = UIWindow(windowScene: scene)
                let host = UIHostingController(rootView: PhoneAppLockScreen(appLock: appLock))
                window.backgroundColor = UIColor(JIKAStyle.canvas)
                host.view.backgroundColor = window.backgroundColor
                host.view.accessibilityViewIsModal = true
                window.rootViewController = host
                // Show above the app's sheets and covers without taking key status from the app or system prompt.
                window.windowLevel = UIWindow.Level(rawValue: UIWindow.Level.normal.rawValue + 1)
                shield = window
            }
            guard let shield else { return }
            shield.overrideUserInterfaceStyle = appearance
            shield.rootViewController?.view.isHidden = !appLock.isLocked
            shield.isHidden = sceneIsActive && !appLock.isShielded
            // A UIKit full-screen presentation can keep the underlying SwiftUI navigation offscreen.
            let didLock = appLock.isLocked && !wasLocked
            wasLocked = appLock.isLocked
            if didLock, let presenter = appWindow?.rootViewController,
               presenter.presentedViewController != nil {
                presenter.dismiss(animated: false)
            }
        }
    }
}

private struct PhoneAppLockScreen: View {
    @ObservedObject var appLock: PhoneAppLock
    @State private var didRetry = false

    var body: some View {
        ViewThatFits(in: .vertical) {
            controls
            ScrollView { controls }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(JIKAStyle.canvas.ignoresSafeArea())
        .onChange(of: appLock.isLocked) { _, locked in
            if !locked { didRetry = false }
        }
    }

    private var controls: some View {
        VStack(spacing: 18) {
            Button {
                didRetry = true
                appLock.retryUnlock()
            } label: {
                JIKABrandBadge(size: 76)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(appLock.isAuthenticating)
            .accessibilityLabel("app.lock.unlock")
            .accessibilityValue("app.lock.title")
            .accessibilityIdentifier("phone.appLock.unlock")
            if didRetry, let error = appLock.errorMessage {
                Text(verbatim: error)
                    .font(.callout)
                    .foregroundStyle(JIKAStyle.muted)
            }
        }
        .multilineTextAlignment(.center)
        .padding(24)
    }
}
