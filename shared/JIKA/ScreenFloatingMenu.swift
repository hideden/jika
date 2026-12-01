#if os(iOS)
import SwiftUI

@MainActor
struct ScreenFloatingMenu: View {
    enum Page: Equatable {
        case main, settings
    }
    @Binding var page: Page?
    let screen: GuestConnectionModel?
    let receivedSize: CGSize?
    let onReturn: () -> Void

    @State private var showsClosedRowSettings = false

    var body: some View {
        MovableViewerMenuButton(label: "screen.menu.title", identifier: "screen.floating.menu", open: { page = .main }) { button in
            button.popover(isPresented: Binding(get: { page != nil }, set: { if !$0 { page = nil } })) { menu }
        }
    }

    var menu: some View {
        ViewerMenuPanel(title: page == .settings ? "screen.settings.title" : "screen.sharing.title",
                        backLabel: "screen.menu.back", backID: "screen.controls.settings.back",
                        closeID: "screen.floating.menu.close", height: page == .settings ? 460 : 258,
                        back: page == .settings ? { page = .main } : nil, close: { page = nil }) {
            if page == .settings {
                ScreenViewerSettings(receivedSize: receivedSize)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Divider()
                CustomKeyboardSettings(scope: .screen)
                Divider()
                ViewerMenuAction("keyboard.collapsed.customize", icon: "keyboard", id: "screen.settings.closedRow") {
                    showsClosedRowSettings = true
                }
                .sheet(isPresented: $showsClosedRowSettings) {
                    TerminalAccessorySettings(preferences: .screenClosed)
                }
            } else {
                ViewerMenuAction("screen.settings.title", icon: "slider.horizontal.3", id: "screen.controls.settings") {
                    page = .settings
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
    }
}

@MainActor
struct ViewerMenuPanel<Content: View>: View {
    let title: LocalizedStringKey
    let backLabel: LocalizedStringKey
    let backID: String
    let closeID: String
    let height: CGFloat
    let back: (() -> Void)?
    let close: () -> Void
    @ViewBuilder let content: () -> Content

    @Environment(\.verticalSizeClass) private var verticalSize
    @Environment(\.dynamicTypeSize) private var dynamicType

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    if let back {
                        Button(action: back) {
                            Image(systemName: "chevron.backward").frame(width: 44, height: 44)
                        }
                        .accessibilityLabel(backLabel)
                        .accessibilityIdentifier(backID)
                    }
                    Text(title)
                        .font(.headline).accessibilityAddTraits(.isHeader)
                        .padding(.leading, back == nil ? 12 : 0)
                    Spacer(minLength: 0)
                    Button(action: close) {
                        Image(systemName: "xmark").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("action.close")
                    .accessibilityIdentifier(closeID)
                }
                Divider()
                content()
            }
            .padding(6)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(idealWidth: 320, idealHeight: height)
        .presentationCompactAdaptation(verticalSize == .compact || dynamicType.isAccessibilitySize ? .sheet : .popover)
        .preferredColorScheme(.dark)
        .accessibilityAction(.escape, close)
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
        if #available(iOS 27.1, *), avoidsDisplayOcclusions {
            return area.reservedRegions(kind: .occlusion).map(\.frame)
        }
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
#endif
