import SwiftUI
import UIKit

@main
struct JIKAApp: App {
    @UIApplicationDelegateAdaptor(JIKAAppDelegate.self) private var appDelegate
    @AppStorage(JIKAStyle.appearancePreferenceKey) private var appearance = JIKAAppearance.system

    @ViewBuilder private var rootView: some View {
        #if DEBUG
        if ProcessInfo.processInfo.environment["JIKA_UNIT_TEST_HOST"] == "1" {
            // Hosted unit tests manage their own keys and WebViews.
            Color.clear
        } else {
            ContentView(connections: appDelegate.connections, lifecycle: appDelegate.connectionLifecycle)
        }
        #else
        ContentView(connections: appDelegate.connections, lifecycle: appDelegate.connectionLifecycle)
        #endif
    }

    var body: some Scene {
        WindowGroup {
            rootView
                .preferredColorScheme(appearance.colorScheme)
                .tint(JIKAStyle.accent)
        }
    }
}

final class JIKAAppDelegate: UIResponder, UIApplicationDelegate {
    lazy var connections = OutgoingConnections(resumePreferences: .standard)
    lazy var connectionLifecycle = PhoneConnectionLifecycle(connections: connections)

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        #if DEBUG
        if ProcessInfo.processInfo.environment["JIKA_UNIT_TEST_HOST"] == "1" { return true }
        #endif
        GuestDiagnostics.record("app.launch")
        connections.setup.pushProgress.recordRegistration(.requestingToken)
        application.registerForRemoteNotifications()
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        KeyExchangeBridge.localRegistration = (APNSGateway.hexToken(deviceToken), PushEnvironment.current, APNSGateway.phoneTopic)
        connections.setup.updatePushDeviceToken(deviceToken, environment: PushEnvironment.current)
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        KeyExchangeBridge.localRegistration = nil
        connections.setup.reportPushRegistrationFailure(error)
    }

    func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any],
                     fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
        Task { @MainActor in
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
