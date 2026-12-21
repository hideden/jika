import SwiftUI
#if os(iOS)
import UIKit
#endif

@MainActor
struct RegisteredPeerScreenContent: View {
    @ObservedObject var model: SessionModel
    var onReturn: (() -> Void)? = nil
    var keepOnDisappear: () -> Bool = { false }
    var isVisible = true
    @State private var didRequestScreen = false
    @State private var screen: GuestConnectionModel?
    @State private var failure: String?
    @State private var request = UUID()
    #if os(iOS)
    @Environment(\.scenePhase) private var scenePhase
    @State private var suspendedScreen: GuestConnectionModel.ScreenCheckpoint?
    @State private var reloadIfStalled: GuestConnectionModel.ScreenCheckpoint?
    #endif

    var body: some View {
        Group {
            #if os(iOS)
            PhoneScreenViewerLayout(screen: screen, onReturn: onReturn) { viewer }
            #else
            VStack(spacing: 0) {
                if (screen == nil || screen?.phase == .ended), let onReturn {
                    Button("action.back", systemImage: "chevron.backward", action: onReturn)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(10)
                }
                if isVisible { viewer.frame(maxWidth: .infinity, maxHeight: .infinity) }
            }
            #endif
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: isVisible ? request : nil) {
            guard !Task.isCancelled else { return }
            if !isVisible {
                guard didRequestScreen else { return }
                // An open may already have installed its session while still awaiting the transport.
                let hiddenScreen = screen ?? model.registeredScreen
                do { try await Task.sleep(for: GuestConnectionModel.hiddenScreenDelay) } catch { return }
                guard !Task.isCancelled else { return }
                #if os(macOS)
                if let hiddenScreen, hiddenScreen.keepsHiddenScreenForClipboard() {
                    // Without video, the screen stays open until the sync stops or the tab is shown again.
                    for await enabled in hiddenScreen.$clipboardEnabled.values where !enabled { break }
                    guard !Task.isCancelled else { return }
                }
                #endif
                if let hiddenScreen { model.closeRegisteredScreen(hiddenScreen) }
                screen = nil
                failure = nil
                didRequestScreen = false
                return
            }
            #if os(iOS)
            if let checkpoint = reloadIfStalled {
                reloadIfStalled = nil
                guard let screen, canReload(screen, checkpoint) else { return }
                GuestDiagnostics.record("viewer.screen.foreground-reload")
                model.closeRegisteredScreen(screen)
                self.screen = nil
            }
            #endif
            didRequestScreen = true
            do {
                let opened = try await model.openRegisteredScreen()
                if Task.isCancelled {
                    if !keepOnDisappear() { model.closeRegisteredScreen(opened) }
                } else {
                    screen = opened
                }
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
        #if os(iOS)
        .onChange(of: scenePhase) { _, phase in
            guard phase == .background else { return }
            suspendedScreen = isVisible && model.remoteScreenAvailable ? screen?.screenCheckpoint : nil
        }
        .task(id: scenePhase) {
            guard scenePhase == .active, let checkpoint = suspendedScreen else { return }
            suspendedScreen = nil
            // Let the normal unpause and keyframe requests win. A route change
            // has its own recovery period during which a new subscription cannot open.
            let deadline = ContinuousClock.now + .seconds(40)
            repeat {
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                guard !Task.isCancelled, let screen, screen.screenCheckpoint == checkpoint else { return }
                if model.transport.isRecoveringRoute { continue }
                guard canReload(screen, checkpoint) else { return }
                reloadIfStalled = checkpoint
                request = UUID()
                return
            } while .now < deadline
        }
        #endif
        .onDisappear {
            if !keepOnDisappear(), let active = screen ?? model.registeredScreen { model.closeRegisteredScreen(active) }
        }
    }

    #if os(iOS)
    private func canReload(_ original: GuestConnectionModel, _ checkpoint: GuestConnectionModel.ScreenCheckpoint) -> Bool {
        isVisible && scenePhase == .active && UIApplication.shared.applicationState == .active &&
            model.registeredScreen === original && model.remoteScreenAvailable && !model.transport.isRecoveringRoute &&
            original.receivedImage == nil && original.screenCheckpoint == checkpoint
    }
    #endif

    @ViewBuilder private var viewer: some View {
        if let screen {
            RegisteredScreenContent(screen: screen, retry: openAgain, onReturn: onReturn)
        } else if let failure {
            ScreenUnavailable(title: L("screen.sharing.start.failed"), reason: failure, retry: openAgain)
        } else {
            ProgressView("screen.sharing.requesting")
        }
    }

    private func openAgain() {
        #if os(iOS)
        suspendedScreen = nil
        reloadIfStalled = nil
        #endif
        if let screen { model.closeRegisteredScreen(screen) }
        screen = nil
        failure = nil
        request = UUID()
    }
}

@MainActor
private struct RegisteredScreenContent: View {
    @ObservedObject var screen: GuestConnectionModel
    let retry: () -> Void
    var onReturn: (() -> Void)? = nil

    var body: some View {
        if screen.phase == .ended {
            ScreenUnavailable(title: L("screen.sharing.ended.title"), reason: screen.errorMessage, retry: retry)
        } else {
            ScreenStreamView(model: screen, onReturn: onReturn, reload: retry)
        }
    }
}

@MainActor
private struct ScreenUnavailable: View {
    let title: String
    let reason: String?
    let retry: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label(title, systemImage: "display")
        } description: {
            if let reason { Text(reason) }
        } actions: {
            Button("action.request.again", action: retry)
                .accessibilityIdentifier("peer.screen.retry")
        }
    }
}
