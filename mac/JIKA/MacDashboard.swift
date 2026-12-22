import SwiftUI

struct MacDashboardToolbarButton: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: JIKAStyle.buttonRadius)
        return configuration.label
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(configuration.role == .destructive ? JIKAStyle.danger : JIKAStyle.ink)
            .padding(.horizontal, 12).frame(height: 28)
            .background(JIKAStyle.raised, in: shape)
            .overlay { shape.strokeBorder(JIKAStyle.separator).allowsHitTesting(false) }
            .opacity(enabled ? (configuration.isPressed ? 0.78 : 1) : 0.45)
    }
}

extension View {
    func dashboardSurface() -> some View {
        background(JIKAStyle.surface, in: RoundedRectangle(cornerRadius: JIKAStyle.cardRadius))
            .overlay {
                RoundedRectangle(cornerRadius: JIKAStyle.cardRadius)
                    .strokeBorder(JIKAStyle.separator)
                    .allowsHitTesting(false)
            }
    }
}

/// Says why a nearby control is unavailable, with the way to JIKA's settings when the fix is there.
struct MacDisabledReason: View {
    let message: String
    var centered = false
    var openSettings: (() -> Void)? = nil

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                text
                settings
            }
            VStack(alignment: centered ? .center : .leading, spacing: 3) {
                text.fixedSize(horizontal: false, vertical: true)
                settings
            }
        }
        .font(.system(size: 11.5))
        .multilineTextAlignment(centered ? .center : .leading)
        .accessibilityElement(children: .contain)
    }

    private var text: some View {
        Text(verbatim: message).foregroundStyle(JIKAStyle.muted)
    }

    @ViewBuilder private var settings: some View {
        if let openSettings {
            Button(action: openSettings) {
                Text("settings.open").fontWeight(.semibold).foregroundStyle(JIKAStyle.accentText)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain).fixedSize()
            .accessibilityIdentifier("disabled.reason.settings")
        }
    }
}

struct MacDeviceListHeader: View {
    let title: LocalizedStringKey
    let total: Int
    let matching: Int
    let width: CGFloat
    let searchID: String
    @Binding var search: String

    var body: some View {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let showSearch = total > 0 || !search.isEmpty
        let inlineSearch = width >= 540
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Text(title).font(.system(size: 15, weight: .semibold)).foregroundStyle(JIKAStyle.ink)
                    .fixedSize()
                Text(query.isEmpty ? L(.deviceCount(total)) : L(.deviceCountLimit(matching, total)))
                    .font(.system(size: 12)).monospacedDigit().foregroundStyle(JIKAStyle.muted)
                    .fixedSize()
                Spacer(minLength: 0)
                if showSearch && inlineSearch { searchField.frame(width: min(190, width * 0.30)) }
            }
            .padding(.horizontal, 18).frame(height: 52)
            Divider()
            if showSearch && !inlineSearch {
                searchField.padding(.horizontal, 16).padding(.top, 14)
            }
        }
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").accessibilityHidden(true)
            TextField("device.search", text: $search)
                .textFieldStyle(.plain).foregroundStyle(JIKAStyle.ink)
                .accessibilityIdentifier(searchID)
            if !search.isEmpty {
                Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).accessibilityLabel("search.clear")
            }
        }
        .font(.system(size: 13)).foregroundStyle(JIKAStyle.muted)
        .padding(.horizontal, 8).frame(height: 28)
        .background(JIKAStyle.raised, in: RoundedRectangle(cornerRadius: JIKAStyle.buttonRadius))
        .overlay { RoundedRectangle(cornerRadius: JIKAStyle.buttonRadius).strokeBorder(JIKAStyle.separator).allowsHitTesting(false) }
    }
}

struct MacDeviceTable<Header: View, Rows: View>: View {
    @ViewBuilder let header: () -> Header
    @ViewBuilder let rows: () -> Rows
    @State private var rowsHeight: CGFloat?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header()
                .font(.system(size: 11, weight: .semibold)).foregroundStyle(JIKAStyle.muted)
                .padding(.horizontal, 16).frame(height: 34)
                .background(JIKAStyle.raised, in: UnevenRoundedRectangle(topLeadingRadius: JIKAStyle.cardRadius, topTrailingRadius: JIKAStyle.cardRadius))
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 0, content: rows)
                    .padding(.horizontal, 16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { rowsHeight = $0 }
            }
            .frame(maxHeight: rowsHeight)
            .clipShape(UnevenRoundedRectangle(bottomLeadingRadius: JIKAStyle.cardRadius, bottomTrailingRadius: JIKAStyle.cardRadius))
        }
        .dashboardSurface()
    }
}

/// Keeps the device identity and primary actions in the same place as the connection changes state.
struct MacPeerDetailPage<Actions: View, Content: View>: View {
    let name: String
    var symbol = "desktopcomputer"
    let status: LocalizedStringResource
    var transport: Transport? = nil
    var relayed = false
    var contentWidth: CGFloat = .infinity
    var showsConnectionCard = false
    @ViewBuilder let actions: () -> Actions
    @ViewBuilder let content: () -> Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if showsConnectionCard {
                    VStack(alignment: .leading, spacing: 16) {
                        heading
                        actions()
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(20)
                    .dashboardSurface()
                } else {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 12) {
                            heading.fixedSize(horizontal: true, vertical: false)
                            Spacer()
                            actions()
                        }
                        VStack(alignment: .leading, spacing: 10) {
                            heading
                            actions()
                        }
                    }
                }
                content()
            }
            .frame(maxWidth: showsConnectionCard ? 720 : contentWidth, alignment: .leading)
            .padding(.horizontal, 26).padding(.vertical, 24)
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(JIKAStyle.canvas)
    }

    private var heading: some View {
        HStack(spacing: 16) {
            ConnectionGlyph(systemName: symbol, connected: transport != nil, size: showsConnectionCard ? 54 : 68)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: name).font(.system(size: 24, weight: .bold))
                    .lineLimit(2).truncationMode(.middle).accessibilityAddTraits(.isHeader)
                HStack(spacing: 6) {
                    Circle().fill(transport == nil ? JIKAStyle.muted : JIKAStyle.accent).frame(width: 6, height: 6)
                    Text(status)
                    if let transport {
                        Text(verbatim: "·")
                        ConnectionLatencyLabel(transport: transport, includePath: true, relayed: relayed)
                            .id(ObjectIdentifier(transport))
                    }
                }
                .font(.system(size: 12)).foregroundStyle(JIKAStyle.muted)
            }
        }
    }
}
