import SwiftUI
#if os(iOS)
import Combine
#endif

@MainActor
struct ScreenStreamView: View {
    @ObservedObject var model: GuestConnectionModel
    var onReturn: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 0) {
            #if os(macOS)
            GuestRemoteControlBar(screen: model, onReturn: onReturn)
            #endif
            ZStack {
                Color.black
                if model.isRemoteDisplayAsleep {
                    if model.canSendRemoteControl {
                        Button(action: model.requestRemoteDisplayWake) {
                            sleepingDisplay
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("消灯中のMacのディスプレイを点灯")
                        .accessibilityIdentifier("screen.wake")
                    } else {
                        sleepingDisplay
                            .accessibilityElement(children: .combine)
                            .accessibilityIdentifier("screen.asleep")
                    }
                } else if let image = model.receivedImage {
                    #if os(iOS)
                    GuestRemoteTouchSurface(image: image, controlEnabled: model.canSendRemoteControl,
                                            cursorMode: model.activeCursorMode, remoteCursor: model.remoteCursorPosition,
                                            didPresentImage: model.didPresentScreenImage,
                                            send: model.accessoryInput.send)
                        .accessibilityLabel("Mac の共有画面")
                        .accessibilityIdentifier("screen.image")
                    #else
                    MacRemoteControlSurface(image: image, controlEnabled: model.canSendRemoteControl,
                                            send: model.enqueueRemoteControl)
                        .accessibilityLabel("Mac の共有画面")
                        .accessibilityIdentifier("screen.image")
                    #endif
                } else {
                    ProgressView("Mac からの映像を待っています")
                        .tint(.white)
                        .foregroundStyle(.white)
                        .padding()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("screen.viewport")
            if let message = model.errorMessage {
                Text(message).font(.callout).foregroundStyle(JIKAStyle.danger).padding()
            }
        }
        .onAppear { GuestDiagnostics.record("viewer.screen.visible") }
        #if os(iOS)
        .onDisappear { model.endScreenPresentation() }
        #endif
    }

    private var sleepingDisplay: some View {
        VStack(spacing: 8) {
            Image(systemName: "moon.zzz")
                .font(.title2)
                .accessibilityHidden(true)
            Text("Macのディスプレイは消灯中です")
                .font(.headline)
            if model.canSendRemoteControl {
                #if os(iOS)
                Text("タップして点灯").font(.subheadline)
                #else
                Text("クリックして点灯").font(.subheadline)
                #endif
            } else {
                Text("点灯すると映像が再開します").font(.subheadline)
            }
        }
        .multilineTextAlignment(.center)
        .foregroundStyle(.white)
        .padding()
    }
}

#if os(iOS)
@MainActor
struct PhoneScreenViewerLayout<Content: View>: View {
    let screen: GuestConnectionModel?
    @ViewBuilder let content: () -> Content
    @AppStorage(JIKAStyle.appearancePreferenceKey) private var appAppearance = JIKAAppearance.system
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var stream = StreamState()
    @State private var menuPage: ScreenFloatingMenu.Page?
    @State private var draft: DraftRequest?

    private struct DraftRequest {
        let screen: GuestConnectionModel
        let grant: UUID
        let openWithSystemKeyboard: Bool
        var controlsHeight: CGFloat = 48 // The collapsed row is 44 pt plus 2 pt of padding on each edge.
    }

    private struct StreamState: Equatable {
        var hasControlGrant = false
        var displayIsAsleep = false
        var imageSize: CGSize?
        var allowsInput: Bool { hasControlGrant && !displayIsAsleep && imageSize != nil }
    }

    // Keep the accessory independent of the frame rate. It only needs the
    // current image dimensions, display power state, and host's control grant.
    private var streamUpdates: AnyPublisher<StreamState, Never> {
        guard let screen else { return Just(StreamState()).eraseToAnyPublisher() }
        let sizes = screen.$receivedImage.map { image in
            image.map { CGSize(width: $0.width, height: $0.height) }
        }.removeDuplicates()
        return screen.$canSendRemoteControl
            .combineLatest(screen.$isRemoteDisplayAsleep, sizes)
            .map { allowed, asleep, size in
                StreamState(hasControlGrant: allowed, displayIsAsleep: asleep, imageSize: asleep ? nil : size)
            }
            .removeDuplicates()
            .eraseToAnyPublisher()
    }

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { viewport in
                content()
                    .frame(width: viewport.size.width, height: viewport.size.height)
                    .overlay(alignment: .bottomLeading) {
                        if stream.allowsInput, let input = screen?.accessoryInput, menuPage == nil, draft == nil {
                            ScreenCommandPalette(input: input, available: viewport.size)
                        }
                    }
                    .overlay {
                        if draft == nil {
                            ScreenFloatingMenu(page: $menuPage, screen: screen, receivedSize: stream.imageSize,
                                               onReturn: { dismiss() })
                        }
                    }
            }
            .environment(\.colorScheme, .dark)
            if stream.allowsInput, let input = screen?.accessoryInput {
                GuestRemoteControlBar(controlEnabled: stream.allowsInput, hasControlGrant: stream.hasControlGrant,
                                      input: input, menuPresented: menuPage != nil,
                                      draftPresented: draft != nil, openDictation: { keyboardOpen in
                                          guard draft == nil, let screen, let grant = screen.draftInputGrant else { return false }
                                          draft = DraftRequest(screen: screen, grant: grant, openWithSystemKeyboard: keyboardOpen)
                                          return true
                                      })
                    .fixedSize(horizontal: false, vertical: true)
                    // The draft's local controls overlay the viewer. Reserve their space
                    // in the video layout so its image and touch coordinates resize together.
                    .frame(height: draft?.controlsHeight, alignment: .bottom)
            }
        }
        // Leave the keyboard region intact: presenting the software keyboard resizes the
        // UIKit touch surface and its aspect-fit transform together.
        .overlay {
            if stream.allowsInput, let request = draft, request.screen === screen {
                ScreenDictationDraft(screen: request.screen, openWithSystemKeyboard: request.openWithSystemKeyboard,
                                     originalGrant: request.grant, onControlsHeightChange: { height in
                    if draft?.grant == request.grant, height > 0, draft?.controlsHeight != height {
                        draft?.controlsHeight = height
                    }
                }) {
                    draft = nil
                }
            }
        }
        .ignoresSafeArea(.container, edges: .bottom)
        .background(Color.black.ignoresSafeArea())
        .immersiveScreenPresentation(prefersHorizontalBars: true)
        .preferredColorScheme(appAppearance.colorScheme)
        .onReceive(streamUpdates) { next in
            if stream != next { stream = next }
            if !next.allowsInput {
                draft = nil
                screen?.accessoryInput.releaseAll()
            }
        }
        .onChange(of: screen.map(ObjectIdentifier.init)) { _, _ in draft = nil }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { screen?.accessoryInput.releaseAll() }
        }
        .onChange(of: menuPage != nil) { _, presented in
            if presented { screen?.accessoryInput.releaseAll() }
        }
        .onDisappear { screen?.accessoryInput.releaseAll() }
    }

}

extension View {
    @ViewBuilder func immersiveScreenPresentation(prefersHorizontalBars: Bool = false) -> some View {
        if #available(iOS 27.1, *) {
            self.toolbarVerticalBehavior(prefersHorizontalBars ? .disabled : .automatic)
                .toolbarVisibility(.hidden, for: .navigationBar, .statusBar)
                .persistentSystemOverlays(.hidden)
        } else if #available(iOS 27.0, *) {
            self.toolbarVisibility(.hidden, for: .navigationBar, .statusBar)
                .persistentSystemOverlays(.hidden)
        } else {
            self.statusBarHidden(true)
                .persistentSystemOverlays(.hidden)
        }
    }
}

@MainActor
struct ScreenStreamPage: View {
    let screen: GuestConnectionModel

    var body: some View {
        PhoneScreenViewerLayout(screen: screen) {
            ScreenStreamView(model: screen)
        }
    }
}
#endif
