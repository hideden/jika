import SwiftUI

@MainActor
struct PhoneHomeHeader: ViewModifier {
    let title: String
    let openSettings: () -> Void

    func body(content: Content) -> some View {
        let page = content
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if #available(iOS 26.0, *) {
                    ToolbarItem(placement: .topBarLeading) { brand }
                        .sharedBackgroundVisibility(.hidden)
                } else {
                    ToolbarItem(placement: .topBarLeading) { brand }
                }
            }

        if #available(iOS 27.1, *) {
            page.toolbar {
                ToolbarItem(placement: .topBarPinnedTrailing) {
                    settingsButton
                }
                .axisBehavior(.verticalPreferred)
                .visibilityPriority(.high)
                .sharedBackgroundVisibility(.hidden)
            }
        } else if #available(iOS 26.0, *) {
            page.toolbar {
                ToolbarItem(placement: .topBarTrailing) { settingsButton }
                    .sharedBackgroundVisibility(.hidden)
            }
        } else {
            page.toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    settingsButton
                }
            }
        }
    }

    private var brand: some View {
        HStack(spacing: 10) {
            JIKABrandBadge(size: 28)
            Text(verbatim: title).font(.title3.bold()).foregroundStyle(JIKAStyle.ink)
        }
        .fixedSize(horizontal: true, vertical: false)
        .compositingGroup()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityAddTraits(.isHeader)
    }

    private var settingsButton: some View {
        Button(action: openSettings) {
            Image(systemName: "gearshape")
                .font(.title3.weight(.medium))
                .foregroundStyle(JIKAStyle.ink)
                .frame(width: 42, height: 42)
                .background(JIKAStyle.raised, in: Circle())
                .overlay { Circle().strokeBorder(JIKAStyle.separator) }
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("settings.title")
        .accessibilityIdentifier("home.settings")
    }
}

/// The app's settings, one step away from a connected Mac as they are from the home screen. It is kept apart from the
/// connection's own "…" button, which holds this Mac's settings.
private struct PhoneSettingsToolbarButton: ViewModifier {
    let id: String
    let action: (() -> Void)?

    func body(content: Content) -> some View {
        if let action {
            if #available(iOS 26.0, *) {
                content.toolbar {
                    ToolbarSpacer(.fixed, placement: .topBarTrailing)
                    ToolbarItem(placement: .topBarTrailing) { button(action) }
                }
            } else {
                content.toolbar {
                    ToolbarItem(placement: .topBarTrailing) { button(action) }
                }
            }
        } else {
            content
        }
    }

    private func button(_ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "gearshape")
                .font(.body.weight(.semibold))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("settings.title")
        .accessibilityIdentifier(id)
    }
}

extension View {
    func phoneSettingsToolbarButton(id: String, action: (() -> Void)?) -> some View {
        modifier(PhoneSettingsToolbarButton(id: id, action: action))
    }

    @MainActor
    func phoneHomeHeader(openSettings: @escaping () -> Void) -> some View {
        modifier(PhoneHomeHeader(title: JIKABrand.name, openSettings: openSettings))
    }

    func phoneGroupedSurface() -> some View {
        scrollContentBackground(.hidden)
            .background(JIKAStyle.canvas)
            .listSectionSpacing(16)
    }
}

struct PhonePeerOverview<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        ScrollView {
            VStack(spacing: 16, content: content)
                .frame(maxWidth: 620)
                .padding(.horizontal, 20)
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity)
        }
        .background(JIKAStyle.canvas)
    }
}

struct PhoneDisconnectButton: View {
    let title: LocalizedStringKey
    let action: () -> Void

    var body: some View {
        Button(role: .destructive, action: action) {
            Text(title)
                .font(.body.weight(.semibold))
                .foregroundStyle(JIKAStyle.danger)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, minHeight: 52)
                .background(JIKAStyle.dangerSoft, in: RoundedRectangle(cornerRadius: JIKAStyle.buttonRadius))
        }
        .buttonStyle(.plain)
        .frame(maxWidth: 620)
        .padding(.horizontal, 20)
        .padding(.top, 12).padding(.bottom, 6)
        .frame(maxWidth: .infinity)
        .background(JIKAStyle.canvas)
    }
}

struct PhoneConnectedHeader: View {
    let name: String
    let transport: Transport

    var body: some View {
        VStack(spacing: 8) {
            ConnectionGlyph(systemName: phoneMacSymbol(for: name), connected: true, size: 68)
            Text(verbatim: name)
                .font(.title.bold())
                .padding(.top, 6)
                .foregroundStyle(JIKAStyle.ink)
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 5) {
                    connectedLabel
                    Text(verbatim: "·")
                    ConnectionLatencyLabel(transport: transport, includePath: true)
                }
                .fixedSize()
                VStack(spacing: 3) {
                    connectedLabel
                    ConnectionLatencyLabel(transport: transport, includePath: true)
                        .multilineTextAlignment(.center)
                }
            }
            .font(.footnote)
            .foregroundStyle(JIKAStyle.muted)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 4)
        .accessibilityElement(children: .combine)
    }

    private var connectedLabel: some View {
        HStack(spacing: 5) {
            Circle().fill(JIKAStyle.accent).frame(width: 8, height: 8)
                .background { Circle().fill(JIKAStyle.accentSoft).padding(-3) }
            Text("connection.state.connected")
        }
    }
}
