import SwiftUI
#if os(iOS)
import Combine
#endif

@MainActor
struct ScreenStreamView: View {
    @ObservedObject var model: GuestConnectionModel
    var onReturn: (() -> Void)? = nil
    /// Requests the screen again when no video arrives. A session without one asks for a fresh picture.
    var reload: (() -> Void)? = nil
    #if os(macOS)
    @FocusState private var wakeButtonFocused: Bool
    @State private var presentationID = UUID()
    @AppStorage(MacScreenSharingPreferences.sendShortcutsKey) private var sendShortcuts = false
    @State private var captureStatus = MacScreenCaptureStatus.idle
    @AppStorage(MacScreenSharingPreferences.threeFingerSwipesKey) private var threeFingerSwipesEnabled = false
    @AppStorage(ScreenSwipeMode.preferenceKey) private var swipeMode = ScreenSwipeMode.shortcut
    private var directSwipesUnavailable: Bool {
        threeFingerSwipesEnabled && swipeMode == .direct && !model.directSwipeFingerCounts.contains(3)
    }
    #elseif os(iOS)
    @Environment(\.displayScale) private var displayScale
    @Environment(\.scenePhase) private var scenePhase
    var swipes = ThreeFingerSwipePreferences()
    @State private var viewportSize: CGSize = .zero
    @State private var zoom: (screen: ObjectIdentifier, factor: CGFloat)?
    @State private var panningScreen: ObjectIdentifier?

    private struct ViewportReport: Equatable {
        let screen: ObjectIdentifier
        let viewport: ScreenVideoViewport
    }

    private var showsImage: Bool { !model.isRemoteDisplayAsleep && model.receivedImage != nil }

    private var viewportReport: ViewportReport? {
        guard scenePhase == .active, model.phase != .ended else { return nil }
        let screen = ObjectIdentifier(model)
        let factor = showsImage && zoom?.screen == screen ? zoom?.factor ?? 1 : 1
        guard let viewport = ScreenVideoViewport(points: viewportSize, displayScale: displayScale, zoom: factor) else { return nil }
        return ViewportReport(screen: screen, viewport: viewport)
    }
    #endif

    var body: some View {
        let inputGrant = model.draftInputGrant
        #if os(iOS)
        let report = viewportReport
        let screen = ObjectIdentifier(model)
        #endif
        VStack(spacing: 0) {
            #if os(macOS)
            GuestRemoteControlBar(screen: model, onReturn: onReturn, sendShortcuts: $sendShortcuts,
                                  threeFingerSwipesEnabled: $threeFingerSwipesEnabled, captureStatus: captureStatus,
                                  directSwipesUnavailable: directSwipesUnavailable)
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
                        .accessibilityLabel("screen.display.wake")
                        .accessibilityIdentifier("screen.wake")
                        #if os(macOS)
                        .focused($wakeButtonFocused)
                        .onAppear { wakeButtonFocused = true }
                        .onKeyPress(phases: .down) { press in
                            guard !press.modifiers.contains(.command), press.key != .tab, press.key != .escape else {
                                return .ignored
                            }
                            model.requestRemoteDisplayWake()
                            return .handled
                        }
                        #endif
                    } else {
                        sleepingDisplay
                            .accessibilityElement(children: .combine)
                            .accessibilityIdentifier("screen.asleep")
                    }
                } else if let image = model.receivedImage {
                    #if os(iOS)
                    GuestRemoteTouchSurface(image: image, controlEnabled: model.canSendRemoteControl && scenePhase == .active,
                                            inputGrant: inputGrant,
                                            swipeMode: swipes.effectiveMode(supportedFingerCounts: model.directSwipeFingerCounts),
                                            cursorMode: model.activeCursorMode, remoteCursor: model.remoteCursorPosition,
                                            didPresentImage: model.didPresentScreenImage,
                                            didChangeZoom: { zoom = (screen, $0) },
                                            didChangePanning: { active in
                                                // A grant change can end the gesture during updateUIView.
                                                Task { @MainActor in
                                                    if active { panningScreen = screen }
                                                    else if panningScreen == screen { panningScreen = nil }
                                                }
                                            },
                                            send: { frame in
                                                guard let inputGrant, model.draftInputGrant == inputGrant else { return }
                                                model.accessoryInput.send(frame)
                                            })
                        .accessibilityLabel("screen.sharing.mac.display")
                        .accessibilityIdentifier("screen.image")
                        .preference(key: ScreenPanningKey.self, value: panningScreen == screen && scenePhase == .active)
                        .id(screen)
                    #else
                    MacRemoteControlSurface(image: image, inputGrant: inputGrant, sendShortcuts: sendShortcuts,
                                            swipeMode: threeFingerSwipesEnabled && !directSwipesUnavailable ? swipeMode : nil,
                                            captureChanged: { captureStatus = $0 }) { frame in
                        if let inputGrant { model.enqueueViewerInput(frame, grant: inputGrant) }
                    }
                        .accessibilityLabel("screen.sharing.mac.display")
                        .accessibilityIdentifier("screen.image")
                        .id(model.inputTargetRevision)
                    #endif
                } else {
                    // An overlay cannot enlarge the viewport that is reported to the Mac.
                    Color.clear.overlay { ScreenVideoWaiting(counting: waitsForVideo, reload: reloadVideo) }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("screen.viewport")
            #if os(iOS)
            // Measure the video area even before the first frame. This excludes
            // the controls and keyboard without depending on the decoded size.
            .onGeometryChange(for: CGSize.self) { $0.size } action: { viewportSize = $0 }
            #endif
            if let message = model.errorMessage {
                Text(message).font(.callout).foregroundStyle(JIKAStyle.danger).padding()
            }
        }
        .onAppear {
            GuestDiagnostics.record("viewer.screen.visible")
            #if os(macOS)
            model.setGuestScreenVisible(true, presentation: presentationID)
            #endif
        }
        #if os(iOS)
        .task(id: report) {
            guard !Task.isCancelled, let report else { return }
            model.setViewerViewport(report.viewport)
        }
        .onChange(of: showsImage) { _, visible in
            if !visible { zoom = nil }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                model.setScreenAudioEnabled(false)
                model.microphone.stop()
            }
        }
        #endif
        .onDisappear {
            model.setScreenAudioEnabled(false)
            #if os(macOS)
            // Clipboard sync continues out of view. Closing the screen or the connection ends it.
            model.setGuestScreenVisible(false, presentation: presentationID)
            #elseif os(iOS)
            model.microphone.stop()
            zoom = nil
            model.endScreenPresentation()
            #endif
        }
    }

    // A suspended scene receives no video, and returning to it starts the wait again.
    private var waitsForVideo: Bool {
        #if os(iOS)
        return model.phase == .connected && scenePhase == .active
        #else
        return model.phase == .connected
        #endif
    }

    private func reloadVideo() {
        if let reload { reload(); return }
        // A guest session has no screen request to repeat. Ask its Mac for a complete picture.
        let transport = model.transport, screenID = model.registeredScreenID
        Task { try? await transport.requestGuestVideoKeyframe(screenID: screenID) }
    }

    private var sleepingDisplay: some View {
        VStack(spacing: 8) {
            Image(systemName: "moon.zzz")
                .font(.title2)
                .accessibilityHidden(true)
            Text("screen.display.asleep")
                .font(.headline)
            if model.canSendRemoteControl {
                #if os(iOS)
                Text("screen.wake.tap.hint").font(.subheadline)
                #else
                Text("screen.wake.click.hint").font(.subheadline)
                #endif
            } else {
                Text("screen.video.resume.on.wake").font(.subheadline)
            }
        }
        .multilineTextAlignment(.center)
        .foregroundStyle(.white)
        .padding()
    }
}

/// Shown until the first picture arrives. A Mac that cannot capture its screen may send
/// nothing at all, so after a while say what usually causes that and offer another request.
@MainActor
private struct ScreenVideoWaiting: View {
    static let patience = Duration.seconds(5)
    let counting: Bool
    let reload: () -> Void
    @State private var attempt = 0
    @State private var overdue = false

    private struct Wait: Equatable {
        let attempt: Int
        let counting: Bool
    }

    var body: some View {
        VStack(spacing: 14) {
            ProgressView("screen.video.waiting")
                .tint(.white)
            if overdue {
                Text("screen.video.delayed.hint")
                    .font(.subheadline)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("screen.video.delayed")
                Button {
                    overdue = false
                    attempt += 1
                    reload()
                } label: {
                    Label("screen.video.reload", systemImage: "arrow.clockwise")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 16)
                        #if os(iOS)
                        .frame(minHeight: 44)
                        #else
                        .frame(minHeight: 28)
                        #endif
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .overlay { Capsule().strokeBorder(Color.white.opacity(0.55)).allowsHitTesting(false) }
                .accessibilityIdentifier("screen.video.reload")
            }
        }
        .foregroundStyle(.white)
        .padding()
        .frame(maxWidth: 440)
        .task(id: Wait(attempt: attempt, counting: counting)) {
            overdue = false
            guard counting else { return }
            do { try await Task.sleep(for: Self.patience) } catch { return }
            overdue = true
        }
    }
}

#if os(iOS)
private struct ScreenPanningKey: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}

@MainActor
struct PhoneScreenViewerLayout<Content: View>: View {
    let screen: GuestConnectionModel?
    var onReturn: (() -> Void)? = nil
    @ViewBuilder let content: () -> Content
    @AppStorage(JIKAStyle.appearancePreferenceKey) private var appAppearance = JIKAAppearance.system
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var stream = StreamState()
    @State private var menuPage: ScreenFloatingMenu.Page?
    @State private var draft: DraftRequest?
    @State private var password: PasswordRequest?

    private struct PasswordRequest {
        let screen: GuestConnectionModel
        let target: UUID
    }

    private struct DraftRequest {
        let screen: GuestConnectionModel
        let grant: UUID
        let openWithSystemKeyboard: Bool
        var controlsHeight: CGFloat = 48 // The collapsed row is 44 pt plus 2 pt of padding on each edge.
    }

    private struct StreamState: Equatable {
        var hasControlGrant = false
        var directSwipeFingerCounts: Set<Int> = []
        var supportsDefinitionInput = false
        var displayIsAsleep = false
        var imageSize: CGSize?
        var inputTarget: UUID?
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
            .combineLatest(screen.$isRemoteDisplayAsleep, sizes, screen.$directSwipeFingerCounts)
            .combineLatest(screen.$inputTargetRevision, screen.$supportsDefinitionInput)
            .map { video, revision, supportsDefinitionInput in
                let (allowed, asleep, size, direct) = video
                return StreamState(hasControlGrant: allowed, directSwipeFingerCounts: direct,
                                   supportsDefinitionInput: supportsDefinitionInput,
                                   displayIsAsleep: asleep, imageSize: asleep ? nil : size,
                                   inputTarget: allowed && !asleep && size != nil ? revision : nil)
            }
            .removeDuplicates()
            .eraseToAnyPublisher()
    }

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { viewport in
                content()
                    .frame(width: viewport.size.width, height: viewport.size.height)
                    .disabled(password != nil)
                    .allowsHitTesting(password == nil)
                    .overlay(alignment: .bottomLeading) {
                        if stream.allowsInput, let input = screen?.accessoryInput, menuPage == nil, draft == nil, password == nil {
                            ScreenCommandPalette(input: input, available: viewport.size)
                        }
                    }
                    .overlay {
                        if draft == nil, password == nil {
                            ScreenFloatingMenu(page: $menuPage, screen: screen, receivedSize: stream.imageSize,
                                               directSwipeFingerCounts: stream.allowsInput ? stream.directSwipeFingerCounts : nil,
                                               inputTarget: scenePhase == .background ? nil : stream.inputTarget,
                                               onReturn: { if let onReturn { onReturn() } else { dismiss() } })
                        }
                    }
            }
            .environment(\.colorScheme, .dark)
            if stream.allowsInput, let currentScreen = screen {
                let input = currentScreen.accessoryInput
                let grant = screen?.draftInputGrant
                GuestRemoteControlBar(controlEnabled: stream.allowsInput, hasControlGrant: stream.hasControlGrant,
                                      input: input, menuPresented: menuPage != nil,
                                      supportsDefinitionInput: stream.supportsDefinitionInput,
                                      supportsDirectThreeFingerSwipes: { [weak screen] in screen?.directSwipeFingerCounts.contains(3) == true },
                                      draftPresented: draft != nil || password != nil, inputGrant: grant,
                                      isCurrentGrant: { [weak screen] in screen?.draftInputGrant == $0 },
                                      openDictation: { keyboardOpen in
                                          guard draft == nil, password == nil, let screen, let grant = screen.draftInputGrant else { return false }
                                          draft = DraftRequest(screen: screen, grant: grant, openWithSystemKeyboard: keyboardOpen)
                                          return true
                                      }, openPassword: {
                                          guard draft == nil, password == nil, let screen, let target = screen.screenInputTarget else { return false }
                                          password = PasswordRequest(screen: screen, target: target)
                                          return true
                                      })
                    .modifier(SessionKeyboardLayout(currentScreen.keyboardLayout))
                    .id(grant)
                    .fixedSize(horizontal: false, vertical: true)
                    // The draft's local controls overlay the viewer. Reserve their space
                    // in the video layout so its image and touch coordinates resize together.
                    .frame(height: draft?.controlsHeight, alignment: .bottom)
            } else if stream.displayIsAsleep && stream.hasControlGrant, let screen {
                ScreenWakeKeyboard(enabled: menuPage == nil && password == nil && scenePhase == .active,
                                   wake: screen.requestRemoteDisplayWake)
                    .id(ObjectIdentifier(screen))
            }
        }
        .accessibilityHidden(password != nil)
        .overlay {
            if let request = password {
                PasswordInputEditor(onCancel: { password = nil }) { text in
                    guard scenePhase == .active, request.screen === screen, password?.target == request.target,
                          request.screen.submitScreenPassword(text, target: request.target) else { return false }
                    password = nil
                    return true
                }
            } else if stream.allowsInput, let request = draft, request.screen === screen {
                ScreenDictationDraft(screen: request.screen, openWithSystemKeyboard: request.openWithSystemKeyboard,
                                     originalGrant: request.grant, onControlsHeightChange: { height in
                    if draft?.grant == request.grant, height > 0, draft?.controlsHeight != height {
                        draft?.controlsHeight = height
                    }
                }) {
                    draft = nil
                }
                .modifier(SessionKeyboardLayout(request.screen.keyboardLayout))
            }
        }
        .ignoresSafeArea(.container, edges: .bottom)
        .overlayPreferenceValue(ScreenPanningKey.self, alignment: .topLeading) { panning in
            if let screen {
                ScreenViewerIndicators(microphone: screen.microphone, panning: panning)
            }
        }
        .modifier(DockedKeyboardAvoidance())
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
        .onChange(of: screen.map(ObjectIdentifier.init)) { _, _ in
            draft = nil
            menuPage = nil
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active {
                // The system paste permission alert can temporarily make the scene inactive.
                if phase == .background || menuPage != .main { menuPage = nil }
                screen?.accessoryInput.releaseAll()
            }
        }
        .onChange(of: menuPage != nil) { _, presented in
            if presented { screen?.accessoryInput.releaseAll() }
        }
        .onDisappear {
            menuPage = nil
            screen?.accessoryInput.releaseAll()
        }
    }

}

@MainActor
private struct ScreenViewerIndicators: View {
    @ObservedObject var microphone: ScreenMicrophoneSession
    let panning: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if microphone.state == .active {
                Button(action: microphone.stop) {
                    HStack(spacing: 6) {
                        Label("screen.microphone.sending", systemImage: "mic.fill")
                        Image(systemName: "stop.circle.fill")
                    }
                    .screenStatusCapsule()
                }
                .buttonStyle(.plain)
                .accessibilityLabel("screen.microphone.sending")
                .accessibilityHint("screen.microphone.stop")
                .accessibilityIdentifier("screen.microphone.live.stop")
            }
            if panning {
                Label("screen.viewport.panning", systemImage: "arrow.up.and.down.and.arrow.left.and.right")
                    .screenStatusCapsule()
                    .allowsHitTesting(false)
                    .accessibilityIdentifier("screen.viewport.panning")
            }
        }
        .padding(.horizontal, 6)
    }
}

private extension View {
    func screenStatusCapsule() -> some View {
        font(.caption.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(.black.opacity(0.82), in: Capsule())
            .frame(minHeight: 44)
    }
}

/// A separate responder keeps composition, held keys and queued paste from
/// crossing into the remote input session when the first desktop frame arrives.
@MainActor
struct ScreenWakeKeyboard: View {
    let enabled: Bool
    let wake: () -> Void
    @State private var keyboardRequest: UUID?

    var body: some View {
        let showing = keyboardRequest != nil
        HStack(spacing: 0) {
            Button {
                keyboardRequest = showing ? nil : UUID()
            } label: {
                Label(showing ? L("screen.keyboard.hide") : L("keyboard.system.open"), systemImage: "keyboard")
                    .font(.callout)
                    .padding(.horizontal, 10)
            }
            .buttonStyle(ScreenKeyStyle(isKeyboardControl: true))
            .accessibilityIdentifier("screen.wake.keyboard")
            .disabled(!enabled)
            Spacer()
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(JIKAStyle.canvas)
        .background {
            ScreenKeyboardInput(softwareKeyboardVisible: showing, presentationRequest: keyboardRequest,
                                isEnabled: enabled, send: { _ in wake() }, wakeOnInput: true,
                                onSoftwareKeyboardDismissed: { keyboardRequest = nil })
                .frame(width: 1, height: 1)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .onChange(of: enabled) { _, enabled in
            if !enabled { keyboardRequest = nil }
        }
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
