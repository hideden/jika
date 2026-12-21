import SwiftUI

enum MacRegistrationSheet: Hashable, Identifiable {
    case share(KeyRegistrationMethod), connect(KeyRegistrationMethod?)
    var id: Self { self }
}

/// Why registering with a QR code or an invitation code cannot start right now.
enum MacRegistrationBlocker: Equatable {
    case pushOff, busy

    @MainActor
    init?(_ model: SessionModel) {
        guard !model.canUseRegistrationInvite else { return nil }
        self = model.isConnectionRouteEnabled(.apns) || model.isConnectionRouteEnabled(.signaling) ? .busy : .pushOff
    }

    var message: String {
        switch self {
        case .pushOff: L("registration.blocked.push.off")
        case .busy: L("registration.blocked.busy")
        }
    }

    /// Only a route that was turned off can be fixed in JIKA's settings.
    var opensSettings: Bool { self == .pushOff }
}

@MainActor
struct MacHomeSidebar: View {
    let compact: Bool
    let devices: [MacConnections.PermissionDevice]
    let pairedMacs: [OutgoingConnections.Target]
    var liveDevices: Set<String> = []
    var liveMacs: Set<String> = []
    let incomingGuests: [MacGuestReception.Entry]
    let outgoingGuests: [OutgoingGuest]
    let guestMethods: [GuestExchangeMethod]
    let canRegister: Bool
    var registrationBlocker: MacRegistrationBlocker? = nil
    var openConnectionSettings: (() -> Void)? = nil
    @Binding var destination: MacDestination
    let register: (MacRegistrationSheet) -> Void
    let joinGuest: (GuestExchangeMethod) -> Void

    var body: some View {
        if compact {
            HStack {
                Menu { sections } label: { Label("keyboard.navigation", systemImage: "sidebar.left") }
                    .menuStyle(.borderlessButton).fixedSize()
                Spacer()
                brand
            }
            .padding(.horizontal, 14).frame(minHeight: 46)
            .background(JIKAStyle.sidebar)
        } else {
            VStack(alignment: .leading, spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) { sections }
                        .padding(.horizontal, 8).padding(.bottom, 12)
                }
                Divider()
                brand.padding(.horizontal, 16).padding(.vertical, 10)
            }
            .background(JIKAStyle.sidebar)
        }
    }

    private var brand: some View {
        HStack(spacing: 9) {
            JIKABrandBadge(size: 28)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: "JIKA").font(.system(size: 13, weight: .semibold)).foregroundStyle(JIKAStyle.ink)
                Text(verbatim: "Ver. \(JIKABrand.version) (\(JIKABrand.build))").font(.system(size: 11)).foregroundStyle(JIKAStyle.muted)
            }
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var sections: some View {
        section("screen.share.this.mac") {
            link(L("permissions.title"), icon: "checkmark.shield", to: .permissions, count: devices.count + incomingGuests.count)
            ForEach(devices) { device in
                link(device.name, icon: device.symbol, to: .permissionDevice(device.id), indent: 1,
                     live: liveDevices.contains(device.id))
            }
            ForEach(incomingGuests) { guest in
                link(guest.name, icon: "person", to: .permissionDevice(guest.rowID), indent: 1, live: true)
            }
            // With nothing registered yet, adding a device is the next step, so its choices start out visible.
            branch("device.add.new", icon: "plus", indent: 1, startsExpanded: devices.isEmpty && incomingGuests.isEmpty,
                   disabledReason: registrationReason) {
                action(L("qr.code.display"), icon: "qrcode", indent: 2) { register(.share(.qr)) }
                action(L("invitation.code.issue"), icon: "ticket", indent: 2) { register(.share(.code)) }
            }
            .disabled(!canRegister)
            registrationNote
        }
        section("connection.connect.other.mac", overview: .macConnections) {
            link(L("pairing.paired"), icon: "link", to: .pairedMacs, count: pairedMacs.count)
            ForEach(pairedMacs) { target in
                link(target.name, icon: "laptopcomputer", to: .device(target.id), indent: 1,
                     live: liveMacs.contains(target.id))
            }
            branch("connection.connect.new.mac", icon: "plus", indent: 1, disabledReason: registrationReason) {
                action(L("qr.code.scan"), icon: "qrcode.viewfinder", indent: 2) { register(.connect(.qr)) }
                action(L("invitation.code.enter"), icon: "ticket", indent: 2) { register(.connect(.code)) }
            }
            .disabled(!canRegister)
        }
        if !guestMethods.isEmpty {
            section("guest.connection.section.title") {
                branch("guest.invite.action", icon: "square.and.arrow.up") {
                    ForEach(guestMethods, id: \.self) { method in
                        link(guestTitle(method, hosting: true), icon: method.symbol, to: .guestInvitation(method), indent: 1)
                    }
                }
                branch("guest.connect.action", icon: "laptopcomputer") {
                    ForEach(outgoingGuests) { guest in
                        link(guest.name, icon: "person", to: .guest(guest.id), indent: 1, live: true)
                    }
                    ForEach(guestMethods, id: \.self) { method in
                        action(guestTitle(method, hosting: false), icon: method.symbol, indent: 1) { joinGuest(method) }
                    }
                }
            }
        }
    }

    private func guestTitle(_ method: GuestExchangeMethod, hosting: Bool) -> String {
        switch method {
        case .qr: L("qr.code.title")
        case .code: hosting ? L("invitation.code.issue") : L("invitation.code.enter")
        case .manual: hosting ? L("exchange.manual.receive") : L("exchange.manual.issue")
        }
    }

    @ViewBuilder private func section<Content: View>(_ title: LocalizedStringResource, overview: MacDestination? = nil,
                                                      @ViewBuilder content: () -> Content) -> some View {
        if compact {
            Section {
                if let overview { Button(L(title)) { destination = overview } }
                content()
            } header: { Text(title) }
        } else {
            let heading = Text(title).font(.system(size: 12, weight: .semibold))
                .foregroundStyle(JIKAStyle.muted).frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 8).padding(.top, 12).padding(.bottom, 4)
                .accessibilityAddTraits(.isHeader)
            if let overview {
                Button { destination = overview } label: { heading.contentShape(Rectangle()) }.buttonStyle(.plain)
            } else { heading }
            content()
        }
    }

    private func branch<Content: View>(_ title: LocalizedStringResource, icon: String, indent: Int = 0,
                                       startsExpanded: Bool = false, disabledReason: String? = nil,
                                       @ViewBuilder content: () -> Content) -> some View {
        SidebarBranch(title: title, icon: icon, compact: compact, indent: indent, startsExpanded: startsExpanded,
                      disabledReason: disabledReason, content: content())
    }

    private var registrationReason: String? { canRegister ? nil : registrationBlocker?.message }

    @ViewBuilder private var registrationNote: some View {
        if let registrationBlocker, let reason = registrationReason {
            let settings = registrationBlocker.opensSettings ? openConnectionSettings : nil
            if compact {
                Text(verbatim: reason)
                if let settings { Button("settings.open", action: settings) }
            } else {
                // Lines up with the title of the row it explains.
                MacDisabledReason(message: reason, openSettings: settings)
                    .padding(.leading, 43).padding(.trailing, 8).padding(.vertical, 3)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func link(_ title: String, icon: String, to route: MacDestination, count: Int? = nil, indent: Int = 0,
                      live: Bool = false) -> some View {
        action(title, icon: icon, count: count, indent: indent, selected: destination == route, live: live) { destination = route }
    }

    @ViewBuilder private func action(_ title: String, icon: String, count: Int? = nil, indent: Int,
                                     selected: Bool = false, live: Bool = false, perform: @escaping () -> Void) -> some View {
        if compact {
            Button(action: perform) {
                Label(count.map { "\(title)  (\($0))" } ?? title, systemImage: icon)
            }
        } else {
            Button(action: perform) {
                HStack(spacing: 7) {
                    Image(systemName: icon).frame(width: 16).foregroundStyle(selected ? JIKAStyle.accentText : JIKAStyle.muted)
                    Text(verbatim: title).lineLimit(1).minimumScaleFactor(indent == 2 ? 0.85 : 1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    if let count {
                        Text(verbatim: String(count)).font(.caption.monospacedDigit()).foregroundStyle(JIKAStyle.muted)
                    }
                    if live {
                        Circle().fill(JIKAStyle.accent).frame(width: 6, height: 6).accessibilityHidden(true)
                    }
                }
                .font(.system(size: 13, weight: selected ? .semibold : .regular))
                .foregroundStyle(selected ? JIKAStyle.accentText : JIKAStyle.ink)
                .padding(.leading, 8 + CGFloat(indent) * 12).padding(.trailing, 8)
                .frame(minHeight: 26).contentShape(Rectangle())
                .background(selected ? JIKAStyle.accentSoft : .clear, in: RoundedRectangle(cornerRadius: JIKAStyle.insetRadius))
            }
            .buttonStyle(.plain).help(title)
            .accessibilityValue(live ? Text("connection.active") : Text(verbatim: ""))
            .accessibilityAddTraits(selected ? .isSelected : [])
        }
    }
}

private struct SidebarBranch<Content: View>: View {
    let title: LocalizedStringResource
    let icon: String
    let compact: Bool
    let indent: Int
    var startsExpanded = false
    var disabledReason: String? = nil
    let content: Content
    // Follows the default until the user opens or closes the branch.
    @State private var userExpanded: Bool?

    private var expanded: Bool { userExpanded ?? startsExpanded }

    var body: some View {
        if compact {
            Menu { content } label: { Label(L(title), systemImage: icon) }
        } else {
            Button { userExpanded = !expanded } label: {
                HStack(spacing: 7) {
                    Image(systemName: icon).frame(width: 16).foregroundStyle(JIKAStyle.muted)
                    Text(title).lineLimit(1)
                    Spacer(minLength: 0)
                    Image(systemName: expanded ? "chevron.down" : "chevron.forward")
                        .font(.system(size: 9, weight: .semibold)).foregroundStyle(JIKAStyle.muted)
                }
                .font(.system(size: 13, weight: .medium)).foregroundStyle(JIKAStyle.ink)
                .padding(.leading, 8 + CGFloat(indent) * 12).padding(.trailing, 8)
                .frame(minHeight: 27).contentShape(Rectangle())
            }
            .buttonStyle(.plain).help(disabledReason ?? L(title))
            .accessibilityValue(expanded ? L("disclosure.expanded") : L("disclosure.collapsed.label"))
            if expanded { content }
        }
    }
}
