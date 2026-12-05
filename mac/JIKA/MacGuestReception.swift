import Combine
import SwiftUI

@MainActor
final class MacGuestReception: ObservableObject {
    @MainActor
    final class InvitationServices: ObservableObject {
        @Published var terminal = MacServiceLevel.off
        @Published var screenControl = false
        @Published var displayID: CGDirectDisplayID?
        private var applied = false
        private var terminalReady: AnyCancellable?
        private var pendingScreen: Task<Void, Never>?

        func cancelPendingTerminal() { terminalReady = nil }
        func cancelPendingScreen() { pendingScreen?.cancel(); pendingScreen = nil }

        func apply(to guest: GuestConnectionModel) {
            guard !applied, guest.phase == .connected, guest.isHost else { return }
            applied = true
            if terminal != .off, let session = guest.terminalSession {
                let level = terminal
                terminalReady = session.$terminalChannelReady.filter { $0 }.prefix(1)
                    .receive(on: DispatchQueue.main)
                    .sink { [weak session, weak guest] _ in
                        guard guest?.phase == .connected, let session else { return }
                        session.setGuestTerminalAllowed(true, acceptsInput: level == .interact)
                    }
            }
            if let displayID {
                let allowControl = screenControl
                pendingScreen = Task {
                    guard !Task.isCancelled, guest.phase == .connected else { return }
                    await guest.startSharingAndWaitForDisplay(displayID: displayID)
                    if allowControl, !Task.isCancelled, guest.sharingDisplayID == displayID { await guest.setRemoteControlAllowed(true) }
                }
            }
        }
    }

    struct Entry: Identifiable {
        let exchangeID = UUID()
        let id: Int
        let method: GuestExchangeMethod
        let stunURL: String?
        let model: GuestConnectionModel
        let services: InvitationServices

        @MainActor var name: String { model.peerDisplayName ?? L(.guestNumber(id)) }
        var rowID: String { "guest-in-\(id)" }
    }

    @Published private(set) var entries: [Entry] = []
    private var observations: [Int: AnyCancellable] = [:]
    private var nextID = 1
    private let preferences: UserDefaults

    init(preferences: UserDefaults = .standard) {
        self.preferences = preferences
    }

    var connected: [Entry] { entries.filter { $0.model.phase == .connected } }

    func pending(_ method: GuestExchangeMethod) -> Entry? {
        entries.first { $0.method == method && $0.model.phase != .connected && $0.model.phase != .ended }
    }

    func open(_ method: GuestExchangeMethod, stunURL: () throws -> String?) throws -> Entry {
        guard method.isEnabled(in: preferences) else { throw GuestExchangeMethod.Disabled() }
        if let pending = pending(method) { return pending }
        let server = method == .manual ? nil : try stunURL()
        let model = GuestConnectionModel(qualityPreferences: preferences, method: method)
        let entry = Entry(id: nextID, method: method, stunURL: server, model: model, services: InvitationServices())
        nextID += 1
        entries.append(entry)
        observations[entry.id] = entry.model.$phase.removeDuplicates()
            .combineLatest(entry.model.$peerDisplayName.removeDuplicates())
            .receive(on: DispatchQueue.main)
            .sink { [weak self] phase, _ in
                guard let self else { return }
                if phase == .ended { discard(entry.id) }
                else {
                    if phase == .connected { entry.services.apply(to: entry.model) }
                    objectWillChange.send()
                }
            }
        return entry
    }

    func remove(_ entry: Entry) {
        entry.model.stop()
        discard(entry.id)
    }

    func handleKeyExchange(_ notice: KeyExchangeNotice, setup: SessionModel) async -> Bool {
        guard notice.mode == .guest,
              let entry = entries.first(where: { $0.model.keyInvitation?.id == notice.id }) else { return false }
        return await entry.model.acceptGuestKeyRequest(notice, stunURL: entry.stunURL) { invite, notice in
            try await setup.openGuestKeyChannel(invite, notice: notice)
        }
    }

    func releaseUnused() {
        for entry in entries where entry.model.phase == .idle || entry.model.phase == .ended {
            discard(entry.id)
        }
    }

    private func discard(_ id: Int) {
        if let entry = entries.first(where: { $0.id == id }) {
            entry.services.cancelPendingTerminal()
            entry.services.cancelPendingScreen()
        }
        observations.removeValue(forKey: id)
        entries.removeAll { $0.id == id }
    }
}

struct MacReceivingGuestTransports: View {
    @ObservedObject var reception: MacGuestReception

    var body: some View {
        ForEach(reception.entries) { entry in
            MacGuestHostTransport(model: entry.model)
        }
    }

    private struct MacGuestHostTransport: View {
        @ObservedObject var model: GuestConnectionModel
        var body: some View {
            TransportView(transport: model.transport).id(ObjectIdentifier(model.transport))
        }
    }
}

@MainActor
struct MacGuestReceptionSection: View {
    @ObservedObject var reception: MacGuestReception
    @ObservedObject var setup: SessionModel
    let showConnected: (MacGuestReception.Entry) -> Void
    @State private var showing: MacGuestReception.Entry?
    @State private var error: String?
    @State private var method: GuestExchangeMethod = .qr
    let initialMethod: GuestExchangeMethod?
    private var pushEnabled: Bool { setup.isConnectionRouteEnabled(.apns) }
    @State private var editingPermissions = false

    init(reception: MacGuestReception, setup: SessionModel, initialMethod: GuestExchangeMethod? = nil,
         showConnected: @escaping (MacGuestReception.Entry) -> Void) {
        self.reception = reception
        self.setup = setup
        self.initialMethod = initialMethod
        self.showConnected = showConnected
        _method = State(initialValue: initialMethod ?? .qr)
    }

    var body: some View {
        GeometryReader { area in
            invitation(compactQR: method == .qr && area.size.height < 540)
        }
        .onAppear { if initialMethod != nil { start() } }
        .onChange(of: pushEnabled, initial: true) { _, enabled in
            if !enabled { method = .manual }
        }
    }

    private func invitation(compactQR: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("guest.invite.action").font(.headline)
                Spacer()
                if let showing {
                    if compactQR {
                        Button { editingPermissions = true } label: {
                            Label("guest.permissions", systemImage: "slider.horizontal.3")
                        }
                        .help("guest.permissions")
                        .popover(isPresented: $editingPermissions) {
                            InvitationServiceEditor(services: showing.services)
                                .frame(width: 360).padding(12)
                        }
                    }
                    Button("invitation.cancel", role: .destructive) {
                        reception.remove(showing)
                        self.showing = nil
                    }
                }
            }
            .padding(.horizontal, 18).frame(height: 48)
            Divider()
            if pushEnabled && initialMethod == nil {
                Picker("invitation.method", selection: $method) {
                    ForEach(GuestExchangeMethod.allCases, id: \.self) {
                        Text($0 == .manual ? L("exchange.method.manual") : $0.sourceTitle).tag($0)
                    }
                }
                .pickerStyle(.segmented).labelsHidden().frame(maxWidth: 320)
                .padding([.horizontal, .top], 16)
            }
            if let showing {
                if !compactQR {
                    InvitationServiceEditor(services: showing.services)
                        .padding(.horizontal, 16).padding(.top, 10)
                }
                GuestConnectionView(hosting: true, stunURL: showing.stunURL, method: showing.method,
                                    retainedModel: showing.model, onReturn: { self.showing = nil })
                    .id(showing.id)
            } else {
                VStack(alignment: .leading, spacing: 16) {
                    Label(method.hostTitle, systemImage: method.symbol).font(.title3.weight(.semibold))
                    let pending = reception.pending(method)
                    Button(pending == nil ? method.hostTitle : L("invitation.continue"), action: start)
                        .buttonStyle(JIKAPrimaryButtonStyle())
                        .accessibilityIdentifier(buttonID)
                    if let error { Text(error).font(.callout).foregroundStyle(JIKAStyle.danger) }
                }
                .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                .dashboardSurface().padding(16)
                Spacer()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onChange(of: method) { _, next in
            showing = reception.pending(next)
            error = nil
        }
        .onChange(of: reception.connected.map(\.id)) { _, ids in
            if let showing, ids.contains(showing.id) { showConnected(showing) }
        }
    }

    private var buttonID: String {
        switch method {
        case .qr: "guest.host"
        case .code: "guest.code.host"
        case .manual: "guest.manual.receive"
        }
    }

    private func start() {
        do {
            let entry = try reception.open(method, stunURL: setup.configuredSTUN)
            if method != .manual && entry.model.phase == .idle {
                try entry.model.issueGuestKeyInvitation { code in
                    try setup.makeGuestKeyInvite(guestCode: code, method: method == .code ? .code : .qr)
                }
            }
            showing = entry
            error = nil
        } catch APNSGatewayError.unpaired {
            reception.releaseUnused()
            error = L("guest.invitation.reload.keys.hint")
        } catch {
            reception.releaseUnused()
            self.error = error.localizedDescription
        }
    }
}

@MainActor
private struct InvitationServiceEditor: View {
    @ObservedObject var services: MacGuestReception.InvitationServices

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("guest.permissions").font(.subheadline.weight(.semibold))
            LazyVGrid(columns: [GridItem(.adaptive(minimum: MacServicePicker.width), spacing: 18, alignment: .topLeading)],
                      alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("terminal.title").font(.caption).foregroundStyle(JIKAStyle.muted)
                    MacServicePicker(title: L("terminal.title"), interaction: L("terminal.input.title"), level: $services.terminal)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("screen.sharing.title").font(.caption).foregroundStyle(JIKAStyle.muted)
                    ReceiverScreenControls(enabled: services.displayID != nil, displayID: services.displayID,
                                           allowsControl: services.screenControl,
                                           setDisplay: { services.displayID = $0; if $0 == nil { services.screenControl = false } },
                                           setControl: { services.screenControl = $0 && services.displayID != nil })
                }
            }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading).dashboardSurface()
    }
}
