import Combine
import SwiftUI
import UIKit

@main
struct JIKAApp: App {
    @UIApplicationDelegateAdaptor(JIKAAppDelegate.self) private var appDelegate
    @AppStorage(JIKAStyle.appearancePreferenceKey) private var appearance = JIKAAppearance.system
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var appLock = PhoneAppLock()

    init() {
        ScreenSwipeMode.migratePreferences(in: .standard)
    }

    private var isUnitTestHost: Bool {
        #if DEBUG
        ProcessInfo.processInfo.environment["JIKA_UNIT_TEST_HOST"] == "1"
        #else
        false
        #endif
    }

    @ViewBuilder private var rootView: some View {
        if isUnitTestHost {
            // Hosted unit tests manage their own keys and WebViews.
            Color.clear
        } else {
            ContentView(connections: appDelegate.connections, lifecycle: appDelegate.connectionLifecycle, appLock: appLock)
        }
    }

    var body: some Scene {
        WindowGroup {
            rootView
                .preferredColorScheme(appearance.colorScheme)
                .tint(JIKAStyle.accent)
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            if !isUnitTestHost { appLock.scenePhaseChanged(phase) }
        }
    }
}

final class JIKAAppDelegate: UIResponder, UIApplicationDelegate {
    lazy var connections = OutgoingConnections(resumePreferences: .standard)
    lazy var connectionLifecycle = PhoneConnectionLifecycle(connections: connections)
    private var pushRouteObservation: AnyCancellable?

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        #if DEBUG
        if ProcessInfo.processInfo.environment["JIKA_UNIT_TEST_HOST"] == "1" { return true }
        #endif
        GuestDiagnostics.record("app.launch")
        pushRouteObservation = NotificationCenter.default.publisher(for: .connectionRoutesChanged, object: UserDefaults.standard)
            .map { _ in ConnectionRoute.apns.isEnabled() }
            .prepend(ConnectionRoute.apns.isEnabled())
            .removeDuplicates()
            .sink { [weak self] enabled in
                if enabled {
                    self?.connections.setup.pushProgress.recordRegistration(.requestingToken)
                    application.registerForRemoteNotifications()
                } else {
                    KeyExchangeBridge.localRegistration = nil
                    application.unregisterForRemoteNotifications()
                }
            }
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        guard ConnectionRoute.apns.isEnabled() else { return }
        KeyExchangeBridge.localRegistration = (APNSGateway.hexToken(deviceToken), PushEnvironment.current, APNSGateway.phoneTopic)
        connections.setup.updatePushDeviceToken(deviceToken, environment: PushEnvironment.current)
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        guard ConnectionRoute.apns.isEnabled() else { return }
        KeyExchangeBridge.localRegistration = nil
        connections.setup.reportPushRegistrationFailure(error)
    }

    func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any],
                     fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
        Task { @MainActor in
            guard ConnectionRoute.apns.isEnabled(),
                  KeyExchangeNotice(userInfo: userInfo)?.mode != .guest || ConnectionRoute.guest.isEnabled() else {
                completionHandler(.noData)
                return
            }
            GuestDiagnostics.receivedPush(userInfo)
            if KeyExchangeBridge.receive(userInfo) {
                completionHandler(.newData)
                return
            }
            let handled = await connections.receivePushNotification(userInfo)
            completionHandler(handled ? .newData : .noData)
        }
    }
}
