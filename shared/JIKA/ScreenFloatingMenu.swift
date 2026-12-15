import SwiftUI

#if os(iOS)
struct ViewerMenuPasteActions: View {
    static let idealHeight: CGFloat = 56

    let menuID: String
    var onPasteImage: RemotePasteImageHandler? = nil
    var readClipboard: @MainActor () -> [NSItemProvider] = readRemoteClipboard
    let onPaste: (String) -> Void
    let openHistory: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicType
    @ScaledMetric(relativeTo: .subheadline) private var iconSize: CGFloat = 19
    @State private var requestID: UUID?
    @State private var unavailableRequest: UUID?

    var body: some View {
        let layout = dynamicType >= .xxLarge ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
        let unavailable = unavailableRequest != nil
        layout {
            button(unavailable ? "paste.unavailable" : "action.paste",
                   icon: unavailable ? Image(systemName: "exclamationmark.circle") : Image(.pasteKeyIcon),
                   id: "paste", primary: true, action: paste)
                .accessibilityLabel("action.paste")
            button("paste.history.title", icon: Image(systemName: "clock.arrow.circlepath"), id: "pasteHistory") {
                requestID = nil
                openHistory()
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 12)
        .padding(.top, 4)
        .padding(.bottom, 8)
        .task(id: unavailableRequest) {
            guard unavailableRequest != nil else { return }
            do {
                try await Task.sleep(for: .seconds(2))
                unavailableRequest = nil
            } catch {}
        }
        .onDisappear {
            requestID = nil
            unavailableRequest = nil
        }
    }

    private func button(_ title: LocalizedStringKey, icon: Image, id: String,
                        primary: Bool = false, action: @escaping () -> Void) -> some View {
        let shape = RoundedRectangle(cornerRadius: JIKAStyle.buttonRadius, style: .continuous)
        return Button(action: action) {
            HStack(spacing: 6) {
                icon.renderingMode(.template).resizable().scaledToFit()
                    .frame(width: iconSize, height: iconSize)
                    .foregroundStyle(primary ? JIKAStyle.primaryButtonInk : JIKAStyle.accentText)
                    .accessibilityHidden(true)
                Text(title).multilineTextAlignment(.center)
            }
            .contentTransition(.identity)
            .font(.subheadline.weight(.semibold))
            .padding(6)
            .frame(maxWidth: .infinity, minHeight: 44, maxHeight: .infinity)
            .foregroundStyle(primary ? JIKAStyle.primaryButtonInk : JIKAStyle.ink)
            .background(primary ? JIKAStyle.primaryButtonFill : JIKAStyle.raised, in: shape)
            .overlay {
                if !primary { shape.strokeBorder(JIKAStyle.separatorStrong, lineWidth: 0.75) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(menuID + "." + id)
    }

    private func paste() {
        let request = UUID()
        requestID = request
        unavailableRequest = nil
        let imageHandler: RemotePasteImageHandler? = onPasteImage.map { handle in
            { result in if requestID == request { handle(result) } }
        }
        loadRemotePaste(from: readClipboard(), onPasteImage: imageHandler, onUnavailable: {
            guard requestID == request else { return }
            unavailableRequest = request
            AccessibilityNotification.Announcement(L("paste.unavailable")).post()
        }) { text in
            if requestID == request { onPaste(text) }
        }
    }
}

extension EnvironmentValues {
    var viewerCameraEdge: Edge.Set {
        guard #available(iOS 27.1, *), let edge = toolbarVerticalEdge else { return [] }
        return edge == .trailing ? .trailing : .leading
    }
}

@MainActor
struct ScreenFloatingMenu: View {
    enum Page: Equatable {
        case main, settings, pasteHistory(UUID)
    }
    @Binding var page: Page?
    let screen: GuestConnectionModel?
    let receivedSize: CGSize?
    var directSwipeFingerCounts: Set<Int>?
    var inputTarget: UUID?
    let onReturn: () -> Void

    @State private var showsClosedRowSettings = false
    @State private var presentationID = UUID()

    var body: some View {
        MovableViewerMenuButton(label: "screen.menu.title", identifier: "screen.floating.menu", open: {
            presentationID = UUID()
            page = .main
        }) { button in
            button.popover(isPresented: Binding(get: { page != nil }, set: { if !$0 { page = nil } })) { menu }
        }
        .onChange(of: inputTarget) { _, target in
            if case let .pasteHistory(originalTarget) = page, originalTarget != target { page = .main }
        }
    }

    var menu: some View {
        let target = inputTarget
        let layout: ViewerMenuLayout = switch page {
        case .pasteHistory: .pasteHistory
        case .settings: .menu(title: "screen.settings.title", height: 460)
        // The stream statistics take two rows of labelled values.
        case .main, nil: .menu(title: "screen.sharing.title", height: 330 + (target == nil ? 0 : ViewerMenuPasteActions.idealHeight))
        }
        let back = ViewerMenuBackButton(label: "screen.menu.back", id: "screen.controls.settings.back") { page = .main }
        return ViewerMenuPanel(layout: layout, back: page == .main ? nil : back,
                               closeID: "screen.floating.menu.close", close: { page = nil }) {
            switch page {
            case .pasteHistory(let originalTarget):
                if originalTarget == target {
                    RemotePasteHistoryList { text in
                        guard page == .pasteHistory(originalTarget),
                              screen?.pasteScreenText(text, target: originalTarget) == true else { return }
                        page = nil
                    }
                }
            case .settings:
                ScreenViewerSettings(receivedSize: receivedSize, directSwipeFingerCounts: directSwipeFingerCounts)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Divider()
                CustomKeyboardSettings(scope: .screen, session: screen?.keyboardLayout)
                Divider()
                ViewerMenuAction("keyboard.collapsed.customize", icon: "keyboard", id: "screen.settings.closedRow") {
                    showsClosedRowSettings = true
                }
                .sheet(isPresented: $showsClosedRowSettings) {
                    TerminalAccessorySettings(preferences: .screenClosed)
                }
            case .main, nil:
                if let screen {
                    ScreenAudioToggle(screen: screen)
                    ScreenMicrophoneToggle(screen: screen, microphone: screen.microphone)
                }
                ViewerMenuAction("screen.settings.title", icon: "slider.horizontal.3", id: "screen.controls.settings") {
                    page = .settings
                }
                if let target {
                    ViewerMenuPasteActions(menuID: "screen.menu") { [session = presentationID] text in
                        guard page == .main, presentationID == session,
                              screen?.pasteScreenText(text, target: target) == true else { return }
                        RemotePasteHistory.shared.record(text)
                        page = nil
                    } openHistory: {
                        page = .pasteHistory(target)
                    }
                }
                Divider()
                ScreenStreamLiveStats(screen: screen)
                    .padding(.horizontal, 16).padding(.vertical, 12)
                Divider()
                ViewerMenuAction("screen.connection.back", icon: "chevron.backward", id: "screen.controls.return") {
                    page = nil
                    onReturn()
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}

@MainActor
private struct ScreenMicrophoneToggle: View {
    @ObservedObject var screen: GuestConnectionModel
    @ObservedObject var microphone: ScreenMicrophoneSession

    var body: some View {
        Toggle(isOn: Binding(get: { microphone.state != .off }, set: { microphone.setEnabled($0) })) {
            VStack(alignment: .leading, spacing: 3) {
                Label("screen.microphone.send", systemImage: "mic")
                if microphone.state == .requesting {
                    Text("screen.microphone.preparing").font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
        .toggleStyle(.switch)
        .frame(minHeight: 44)
        .padding(.horizontal, 12)
        .disabled(!screen.canRequestScreenAudio && microphone.state == .off)
        .accessibilityIdentifier("screen.microphone.toggle")
        if let message = microphone.message {
            Text(verbatim: message)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .padding(.bottom, 6)
        }
    }
}
#endif

@MainActor
struct ScreenAudioToggle: View {
    @ObservedObject var screen: GuestConnectionModel

    var body: some View {
        #if os(iOS)
        toggle(symbol: "speaker.wave.2")
            .toggleStyle(.switch)
            .frame(minHeight: 44)
            .padding(.horizontal, 12)
        if let message = screen.screenAudioMessage {
            Text(verbatim: message)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .padding(.bottom, 6)
        }
        #else
        toggle(symbol: screen.screenAudioEnabled ? "speaker.wave.2.fill" : "speaker.slash")
            .toggleStyle(.button)
            .labelStyle(.iconOnly)
            .help("screen.audio.listen")
        #endif
    }

    private func toggle(symbol: String) -> some View {
        Toggle(isOn: Binding(get: { screen.screenAudioEnabled }, set: { screen.setScreenAudioEnabled($0) })) {
            Label("screen.audio.listen", systemImage: symbol)
        }
        .disabled(!screen.canRequestScreenAudio)
        .accessibilityIdentifier("screen.audio.toggle")
    }
}

enum ViewerMenuLayout {
    case menu(title: LocalizedStringKey, height: CGFloat)
    case pasteHistory

    var title: LocalizedStringKey {
        switch self {
        case .menu(let title, _): title
        case .pasteHistory: "paste.history.title"
        }
    }
}

@MainActor
struct ViewerMenuPanel<Content: View>: View {
    let layout: ViewerMenuLayout
    var back: ViewerMenuBackButton? = nil
    let closeID: String
    let close: () -> Void
    @ViewBuilder let content: () -> Content

    #if os(iOS)
    @Environment(\.verticalSizeClass) private var verticalSize
    #endif
    @Environment(\.dynamicTypeSize) private var dynamicType
    @ScaledMetric(relativeTo: .body) private var historyWidth: CGFloat = 320
    @ScaledMetric(relativeTo: .body) private var historyListHeight: CGFloat = 264
    @State private var contentHeight: CGFloat?

    var body: some View {
        Group {
            switch layout {
            case .menu(_, let height):
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        header
                        Divider()
                        content()
                    }
                    .padding(6)
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(idealWidth: 320, idealHeight: height)
            case .pasteHistory:
                VStack(spacing: 0) {
                    header
                    Divider()
                    ScrollView {
                        content()
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(idealHeight: min(dynamicType.isAccessibilitySize ? historyListHeight : 264, contentHeight ?? 44))
                }
                .padding(6)
                .frame(idealWidth: dynamicType.isAccessibilitySize ? historyWidth : 320, maxWidth: .infinity)
                .foregroundStyle(JIKAStyle.ink)
                .background(JIKAStyle.surface)
                .presentationBackground(JIKAStyle.surface)
            }
        }
        #if os(iOS)
        .presentationCompactAdaptation(verticalSize == .compact || dynamicType.isAccessibilitySize ? .sheet : .popover)
        #endif
        .accessibilityAction(.escape, close)
    }

    private var header: some View {
        HStack(spacing: 8) {
            if let back { back }
            Text(layout.title)
                .font(.headline).accessibilityAddTraits(.isHeader)
                .padding(.leading, back == nil ? 12 : 0)
            Spacer(minLength: 0)
            Button(action: close) {
                Image(systemName: "xmark").frame(width: 44, height: 44)
            }
            .accessibilityLabel("action.close")
            .accessibilityIdentifier(closeID)
        }
    }
}

struct ViewerMenuBackButton: View {
    let label: LocalizedStringKey
    let id: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "chevron.backward").frame(width: 44, height: 44)
        }
        .accessibilityLabel(label)
        .accessibilityIdentifier(id)
    }
}

struct ViewerMenuAction: View {
    let title: LocalizedStringKey
    let icon: String
    let id: String
    let perform: () -> Void

    init(_ title: LocalizedStringKey, icon: String, id: String, perform: @escaping () -> Void) {
        self.title = title
        self.icon = icon
        self.id = id
        self.perform = perform
    }

    var body: some View {
        Button(action: perform) {
            Label(title, systemImage: icon)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .padding(.horizontal, 12)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }
}

/// The positioning area is the currently usable content, above any accessory keys.
@MainActor
struct MovableViewerMenuButton<Content: View>: View {
    let label: LocalizedStringKey
    let identifier: String
    var avoidsDisplayOcclusions = false
    let open: () -> Void
    @ViewBuilder let content: (ViewerMenuGlyph) -> Content
    @State private var location = UnitPoint.trailing
    @GestureState private var translation = CGSize.zero

    var body: some View {
        GeometryReader { area in
            let placement = ViewerMenuPlacement(size: area.size, occlusions: occlusions(in: area))
            let origin = placement.center(for: location)
            let current = placement.center(from: origin, offset: translation)
            let drag = DragGesture(minimumDistance: 6, coordinateSpace: .global)
                .updating($translation) { event, offset, _ in offset = event.translation }
                .onEnded { event in
                    location = placement.location(for: placement.center(from: origin, offset: event.translation))
                }
            content(ViewerMenuGlyph())
                .gesture(drag.exclusively(before: TapGesture().onEnded(open)))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(label)
                .accessibilityHint("screen.menu.move.hint")
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { open() }
                .accessibilityIdentifier(identifier)
                .position(current)
        }
    }

    private func occlusions(in area: GeometryProxy) -> [CGRect] {
        #if os(iOS)
        if #available(iOS 27.1, *), avoidsDisplayOcclusions {
            return area.reservedRegions(kind: .occlusion).map(\.frame)
        }
        #endif
        return []
    }
}

struct ViewerMenuPlacement {
    static let targetSize: CGFloat = 44
    private let x: ClosedRange<CGFloat>
    private let y: ClosedRange<CGFloat>
    private let blocked: [CGRect]

    init(size: CGSize, occlusions: [CGRect]) {
        func travel(_ length: CGFloat) -> ClosedRange<CGFloat> {
            let inset = min(Self.targetSize / 2 + 4, length / 2)
            return inset...(length - inset)
        }
        x = travel(size.width)
        y = travel(size.height)
        let half = Self.targetSize / 2
        blocked = occlusions.filter { !$0.isEmpty }.map { $0.insetBy(dx: -half, dy: -half) }
    }

    func center(for location: UnitPoint) -> CGPoint {
        nearest(to: CGPoint(x: x.lowerBound + (x.upperBound - x.lowerBound) * location.x,
                            y: y.lowerBound + (y.upperBound - y.lowerBound) * location.y))
    }

    func center(from origin: CGPoint, offset: CGSize) -> CGPoint {
        nearest(to: CGPoint(x: origin.x + offset.width, y: origin.y + offset.height))
    }

    func location(for center: CGPoint) -> UnitPoint {
        func fraction(_ value: CGFloat, within range: ClosedRange<CGFloat>) -> CGFloat {
            guard range.upperBound > range.lowerBound else { return 0.5 }
            return (value - range.lowerBound) / (range.upperBound - range.lowerBound)
        }
        return UnitPoint(x: fraction(center.x, within: x), y: fraction(center.y, within: y))
    }

    private func nearest(to point: CGPoint) -> CGPoint {
        let start = CGPoint(x: min(max(x.lowerBound, point.x), x.upperBound),
                            y: min(max(y.lowerBound, point.y), y.upperBound))
        func available(_ point: CGPoint) -> Bool {
            !blocked.contains { point.x > $0.minX && point.x < $0.maxX && point.y > $0.minY && point.y < $0.maxY }
        }
        guard !available(start) else { return start }
        // The nearest allowed center is on an occlusion edge or where two edges meet.
        let xs = [start.x] + blocked.flatMap { [$0.minX, $0.maxX] }
        let ys = [start.y] + blocked.flatMap { [$0.minY, $0.maxY] }
        var best = start
        var shortest = CGFloat.infinity
        for cx in xs where x.contains(cx) {
            for cy in ys where y.contains(cy) {
                let candidate = CGPoint(x: cx, y: cy)
                let distance = hypot(cx - start.x, cy - start.y)
                if distance < shortest, available(candidate) {
                    best = candidate
                    shortest = distance
                }
            }
        }
        return best
    }
}

struct ViewerMenuGlyph: View {
    var body: some View {
        Image(systemName: "ellipsis")
            .font(.system(size: 18, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: 36, height: 36)
            .background(.black.opacity(0.56), in: Circle())
            .overlay { Circle().strokeBorder(.white.opacity(0.35)) }
            .frame(width: ViewerMenuPlacement.targetSize, height: ViewerMenuPlacement.targetSize)
            .contentShape(Rectangle())
    }
}
