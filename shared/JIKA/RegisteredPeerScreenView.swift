import SwiftUI

@MainActor
struct RegisteredPeerScreenContent: View {
    @ObservedObject var model: SessionModel
    var onReturn: (() -> Void)? = nil
    @State private var screen: GuestConnectionModel?
    @State private var failure: String?
    @State private var request = UUID()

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
                viewer.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            #endif
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: request) {
            guard !Task.isCancelled else { return }
            do {
                let opened = try await model.openRegisteredScreen()
                if Task.isCancelled {
                    model.closeRegisteredScreen(opened)
                } else {
                    screen = opened
                }
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
        .onDisappear {
            if let active = screen ?? model.registeredScreen { model.closeRegisteredScreen(active) }
        }
    }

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
            ScreenStreamView(model: screen, onReturn: onReturn)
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
