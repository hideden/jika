import Combine
import SwiftUI

@MainActor
final class MacGuestReception: ObservableObject {
    struct Entry: Identifiable {
        let exchangeID = UUID()
        let id: Int
        let method: GuestExchangeMethod
        let stunURL: String?
        /// Every method starts with nothing allowed. The host chooses access in Permissions once the guest has connected.
        let model: GuestConnectionModel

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
        let entry = Entry(id: nextID, method: method, stunURL: server, model: model)
        nextID += 1
        entries.append(entry)
        observations[entry.id] = entry.model.$phase.removeDuplicates()
            .combineLatest(entry.model.$peerDisplayName.removeDuplicates())
            .receive(on: DispatchQueue.main)
            .sink { [weak self] phase, _ in
                guard let self else { return }
                if phase == .ended { discard(entry.id) }
                else { objectWillChange.send() }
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
                    // A short window keeps its height for the QR code.
                    Text("guest.permissions.after.connect.hint")
                        .font(.callout).foregroundStyle(JIKAStyle.muted)
                        .fixedSize(horizontal: false, vertical: true)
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
