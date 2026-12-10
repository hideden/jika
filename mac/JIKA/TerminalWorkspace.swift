import AppKit
import Combine
import Network
import SwiftUI

@MainActor
final class TerminalWorkspace: ObservableObject {
    struct RemotePeer: Identifiable, Equatable {
        let session: SessionModel
        let name: String
        var guest: GuestConnectionModel? = nil

        var id: ObjectIdentifier { ObjectIdentifier(session) }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.session === rhs.session && lhs.name == rhs.name && lhs.guest === rhs.guest
        }

        @MainActor func allows(_ kind: MacPeerToolTab.Kind) -> Bool {
            switch kind {
            case .browser: session.browser.allowed
            case .files: session.files.access != .off
            case .screen:
                if let guest { !guest.isHost && guest.phase == .connected && guest.remoteScreenAvailable }
                else { session.remoteScreenAvailable }
            }
        }

        @MainActor func availability(of kind: MacPeerToolTab.Kind) -> AnyPublisher<Bool, Never> {
            switch kind {
            case .browser: return session.browser.$allowed.eraseToAnyPublisher()
            case .files: return session.files.$access.map { $0 != .off }.eraseToAnyPublisher()
            case .screen:
                if let guest {
                    return guest.$phase.combineLatest(guest.$remoteScreenAvailable)
                        .map { $0 == .connected && $1 && !guest.isHost }.eraseToAnyPublisher()
                }
                return session.remoteScreenAvailability
            }
        }
    }

    struct ToolDestination: Equatable, Identifiable {
        struct ID: Hashable {
            let peer: ObjectIdentifier
            let kind: MacPeerToolTab.Kind
        }
        var id: ID { ID(peer: peer.id, kind: kind) }
        let peer: RemotePeer
        let kind: MacPeerToolTab.Kind
    }

    struct RemoteTab {
        let id: UUID
        let peer: RemotePeer
        let shell: TerminalTabInfo?
    }

    enum Tab: Identifiable {
        case local(LocalTerminalSession)
        case remote(RemoteTab)
        case tool(MacPeerToolTab)

        var id: UUID {
            switch self {
            case let .local(terminal): return terminal.id
            case let .remote(tab): return tab.id
            case let .tool(tab): return tab.id
            }
        }

        @MainActor var tooltip: String {
            switch self {
            case let .local(terminal): return terminal.directory.path
            case let .remote(tab): return tab.peer.name
            case let .tool(tab): return tab.label
            }
        }

        var tool: MacPeerToolTab? {
            if case let .tool(tab) = self { return tab }
            return nil
        }

        var remote: RemoteTab? {
            if case let .remote(tab) = self { return tab }
            return nil
        }
    }

    private final class RemoteGroup {
        weak var catalogWindow: TerminalWorkspace?
        weak var requestingWindow: TerminalWorkspace?
        let placeholderID = UUID()
        var tabIDs: [UUID: UUID] = [:]
        var hiddenShells: Set<UUID> = []
        var createWhenReady: (() -> Void)?
        var reconnect: ((UUID) -> Void)?
        var recoveryPathObservation: AnyCancellable?
        var subscriptions: Set<AnyCancellable> = []
    }

    @MainActor
    private final class Family {
        private struct Member { weak var workspace: TerminalWorkspace? }
        private var windows: [Member] = []
        var remoteGroups: [ObjectIdentifier: RemoteGroup] = [:]
        var toolViews: [UUID: NSHostingView<MacPeerToolPane>] = [:]
        var members: [TerminalWorkspace] { windows.compactMap(\.workspace) }

        func register(_ workspace: TerminalWorkspace) {
            windows.removeAll { $0.workspace == nil }
            windows.append(Member(workspace: workspace))
        }

        func unregister(_ workspace: TerminalWorkspace) {
            windows.removeAll { $0.workspace == nil || $0.workspace === workspace }
        }

        func owner(of id: UUID) -> TerminalWorkspace? {
            members.first { $0.tabs.contains { $0.id == id } }
        }
    }

    private let family: Family
    private var attachments: [ObjectIdentifier: RemoteTerminalAttachment] = [:]
    var onActivate: (() -> Void)?
    var finishExternalDrag: ((UUID, NSPoint) -> Bool)?
    weak var stripAnchor: NSView?
    var tabSlotWidth: CGFloat = 0
    @Published fileprivate(set) var incomingTabInsertion: Int?

    func insertionIndex(at point: NSPoint) -> Int {
        guard let stripAnchor, let window = stripAnchor.window, tabSlotWidth > 0 else { return tabs.count }
        let x = stripAnchor.convert(window.convertPoint(fromScreen: point), from: nil).x
        return min(tabs.count, max(0, Int((x / tabSlotWidth).rounded())))
    }
    let model: SessionModel
    var onRequestCloseTab: ((UUID) -> Void)?
    private var knownRemotes: [RemotePeer] = []
    private var peerSubscriptions: [ObjectIdentifier: AnyCancellable] = [:]
    @Published private(set) var remoteDestinations: [RemotePeer] = []
    @Published private(set) var toolDestinations: [ToolDestination] = []
    @Published private(set) var tabs: [Tab] = []
    @Published private(set) var selectedTabID: UUID?
    @Published var showingNewTabDestinations = false
    @Published var tabCreationError: String?

    convenience init(model: SessionModel) { self.init(model: model, family: Family()) }

    private init(model: SessionModel, family: Family) {
        self.model = model
        self.family = family
        family.register(self)
    }

    func makeSibling() -> TerminalWorkspace {
        let sibling = TerminalWorkspace(model: model, family: family)
        sibling.setRemotePeers(knownRemotes)
        return sibling
    }

    func closeHostedTab(_ id: UUID) { family.owner(of: id)?.closeTab(id) }

    func attachment(for peer: RemotePeer) -> RemoteTerminalAttachment? { attachments[peer.id] }

    private func canAddAttachment(for peer: RemotePeer) -> Bool {
        family.members.filter { $0.attachments[peer.id] != nil }.count < peer.session.remoteAttachmentLimit
    }

    private func acquireAttachment(for peer: RemotePeer) -> RemoteTerminalAttachment? {
        if let current = attachments[peer.id] { return current }
        let primary = peer.session.primaryTerminal
        let inUse = family.members.contains { $0.attachments[peer.id] === primary }
        guard let stream = inUse ? peer.session.newWindowTerminal() : primary else { return nil }
        attachments[peer.id] = stream
        return stream
    }

    var hasTabs: Bool { !tabs.isEmpty }
    // A remote catalog can list every shell on that Mac while using one viewer.
    var canAddTab: Bool {
        let localCount = family.members.reduce(0) { $0 + $1.localTerminals.count }
        return localCount + family.remoteGroups.count < TerminalTabInfo.maximumOpenTabs
    }
    var hasRemoteTabChoices: Bool { !remoteDestinations.isEmpty || !toolDestinations.isEmpty }
    var canRequestNewTab: Bool { canAddTab || !toolDestinations.isEmpty || remoteDestinations.contains(where: canCreateOnRemote) }
    var selectedTab: Tab? { tabs.first { $0.id == selectedTabID } }
    var selectedDisplay: TerminalDisplay? {
        switch selectedTab {
        case let .local(session): session.display
        case let .remote(tab): attachments[tab.peer.id]?.display
        case .tool, nil: nil
        }
    }
    var localTerminals: [LocalTerminalSession] {
        tabs.compactMap { tab in
            if case let .local(terminal) = tab { return terminal }
            return nil
        }
    }
    var openRemotes: [RemotePeer] {
        var seen = Set<ObjectIdentifier>()
        return tabs.compactMap(\.remote?.peer).filter { seen.insert($0.id).inserted }
    }

    var toolTabs: [MacPeerToolTab] { tabs.compactMap(\.tool) }

    func mountTool(_ tab: MacPeerToolTab, in container: NSView, selected: Bool) {
        guard tabs.contains(where: { $0.id == tab.id }) else { return }
        let pane = MacPeerToolPane(tab: tab, isSelected: selected) { [weak family, id = tab.id] in
            family?.owner(of: id)?.closeTab(id)
        }
        let view: NSHostingView<MacPeerToolPane>
        if let existing = family.toolViews[tab.id] {
            view = existing
            if view.rootView.isSelected != selected { view.rootView = pane }
        } else {
            view = NSHostingView(rootView: pane)
            view.sizingOptions = []
            family.toolViews[tab.id] = view
        }
        guard view.superview !== container else { return }
        view.removeFromSuperview()
        view.frame = container.bounds
        view.autoresizingMask = [.width, .height]
        container.addSubview(view)
    }

    @discardableResult
    func openTool(_ kind: MacPeerToolTab.Kind, for peer: RemotePeer) -> MacPeerToolTab? {
        guard peer.allows(kind) else { return nil }
        if let existing = family.members.flatMap(\.toolTabs).first(where: { $0.peer.id == peer.id && $0.kind == kind }) {
            let owner = family.owner(of: existing.id)
            owner?.selectTab(existing.id)
            if owner !== self { owner?.onActivate?() }
            return existing
        }
        let tab = MacPeerToolTab(kind: kind, peer: peer)
        tabs.append(.tool(tab))
        selectTab(tab.id)
        family.members.forEach { $0.updateRemoteDestinations() }
        tab.grantObservation = peer.availability(of: kind).first(where: { !$0 })
            .sink { [weak family, id = tab.id] _ in family?.owner(of: id)?.closeTab(id) }
        return tab
    }

    func setRemotePeers(_ peers: [RemotePeer]) {
        knownRemotes = peers
        let ids = Set(peers.map(\.id))
        peerSubscriptions = peerSubscriptions.filter { ids.contains($0.key) }
        for peer in peers where peerSubscriptions[peer.id] == nil {
            let session = peer.session
            let terminalChanges = Publishers.CombineLatest3(session.$phase, session.$terminalChannelReady, session.$remoteTerminalAllowed)
                .map { _ in () }.eraseToAnyPublisher()
            let toolChanges = MacPeerToolTab.Kind.allCases.map { kind in
                peer.availability(of: kind).removeDuplicates().dropFirst().map { _ in () }.eraseToAnyPublisher()
            }
            peerSubscriptions[peer.id] = Publishers.MergeMany([terminalChanges] + toolChanges)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.updateRemoteDestinations() }
        }
        for peer in peers where family.remoteGroups[peer.id] != nil { updateRemoteTabs(for: peer) }
        updateRemoteDestinations()
    }

    private func updateRemoteDestinations() {
        let available = (knownRemotes + openRemotes).filter { canUseRemote($0.session) }
        var byID = Dictionary(available.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let ordered = (remoteDestinations + available).compactMap { byID.removeValue(forKey: $0.id) }
        if remoteDestinations != ordered { remoteDestinations = ordered }
        let openTools = family.members.flatMap(\.toolTabs)
        let tools = knownRemotes.filter { $0.session.phase == .connected }.flatMap { peer in
            MacPeerToolTab.Kind.allCases.compactMap { kind -> ToolDestination? in
                guard peer.allows(kind), !openTools.contains(where: { $0.peer.id == peer.id && $0.kind == kind }) else { return nil }
                return ToolDestination(peer: peer, kind: kind)
            }
        }
        if toolDestinations != tools { toolDestinations = tools }
        if !hasRemoteTabChoices && showingNewTabDestinations { showingNewTabDestinations = false }
    }

    private func canUseRemote(_ session: SessionModel) -> Bool {
        session.canOpenRemoteTerminal && session.remoteTerminalAllowed && session.terminalChannelReady
    }

    func remoteNumber(_ peer: RemotePeer) -> Int? {
        guard remoteDestinations.count > 1 else { return nil }
        return remoteDestinations.firstIndex { $0.id == peer.id }.map { $0 + 1 }
    }

    func remoteTitle(_ tab: RemoteTab) -> String {
        let number = remoteNumber(tab.peer)
        if let shell = tab.shell {
            let tabNumber = number.map { "\($0)-\(shell.number)" } ?? String(shell.number)
            return "\(tabNumber) \(shell.title)"
        }
        return number.map { "\($0) \(tab.peer.name)" } ?? tab.peer.name
    }

    func openLocal() { openLocal(in: FileManager.default.homeDirectoryForCurrentUser) }

    func openLocal(in directory: URL) {
        openLocal(in: directory, environment: nil, forPeer: false)
    }

    var activeLocalTerminals: [LocalTerminalSession] {
        family.members.flatMap(\.localTerminals).filter { $0.state == .active }
    }

    /// Quitting ends every window's shells, so a command in any of them counts.
    var hasRunningCommand: Bool {
        family.members.flatMap(\.localTerminals).contains { $0.isRunningCommand }
    }

    /// What this Mac has open on a peer it connected to, across every window.
    func openTools(on session: SessionModel) -> (terminal: Bool, tools: [MacPeerToolTab.Kind]) {
        let windows = family.members
        let open = windows.flatMap(\.toolTabs).filter { $0.peer.session === session }.map(\.kind)
        return (windows.contains { $0.openRemotes.contains { $0.session === session } },
                MacPeerToolTab.Kind.allCases.filter { open.contains($0) })
    }

    func ensureLocalTerminalForPeer(in directory: URL = FileManager.default.homeDirectoryForCurrentUser,
                                    environment: [String: String]? = nil) {
        guard !family.members.flatMap(\.localTerminals).contains(where: { $0.state == .active }) else { return }
        _ = createLocalTerminalForPeer(in: directory, environment: environment)
    }

    func createLocalTerminalForPeer(in directory: URL = FileManager.default.homeDirectoryForCurrentUser,
                                    environment: [String: String]? = nil) -> UUID? {
        openLocal(in: directory, environment: environment, forPeer: true)
    }

    @discardableResult
    private func openLocal(in directory: URL, environment: [String: String]?, forPeer: Bool) -> UUID? {
        guard canAddTab else { return nil }
        // A guest is not one of this Mac's people. Its commands keep asking the owner, whose other Macs it could reach.
        let terminal = LocalTerminalSession(directory: directory, trusted: model.isGuestTerminal ? nil : .shared)
        let id = terminal.id
        terminal.onShellExit = { [weak family] in family?.owner(of: id)?.closeTab(id) }
        terminal.start(environment: environment)
        guard !forPeer || terminal.state == .active else { return nil }
        tabs.append(.local(terminal))
        if !forPeer || selectedTabID == nil { selectedTabID = terminal.id }
        publishLocalTerminals()
        return terminal.id
    }

    @discardableResult
    func openRemote(_ peer: SessionModel, name: String) -> Bool {
        let destination = RemotePeer(session: peer, name: name)
        guard let group = prepareRemote(destination) else { return false }
        group.hiddenShells.removeAll()
        updateRemoteTabs(for: destination)
        if tabs.contains(where: { $0.remote?.peer.id == destination.id }) {
            selectRemoteGroup(destination)
        } else if let catalogWindow = group.catalogWindow {
            let owners = [catalogWindow] + family.members.filter { $0 !== catalogWindow }
            for owner in owners {
                let available = owner.tabs.compactMap(\.remote).first { tab in
                    tab.peer.id == destination.id && owner.selectedTabID != tab.id
                }
                if let available {
                    return owner.transferTab(available.id, to: self, at: tabs.count)
                }
            }
            catalogWindow.selectRemoteGroup(destination)
            catalogWindow.onActivate?()
        }
        peer.requestWorkspaceCatalogIfNeeded()
        return true
    }

    func hasRoomToOpenRemote(_ peer: SessionModel) -> Bool {
        canAddTab || family.remoteGroups[ObjectIdentifier(peer)] != nil
    }

    func canCreateOnRemote(_ peer: RemotePeer) -> Bool {
        guard canUseRemote(peer.session), peer.session.remoteTerminalInputAllowed else { return false }
        if let group = family.remoteGroups[peer.id] {
            guard attachments[peer.id] != nil || canAddAttachment(for: peer) else { return false }
            return group.createWhenReady == nil &&
                (peer.session.canCreateRemoteTerminalTab || !peer.session.remoteTerminalTabsAvailable)
        }
        return canAddTab
    }

    @discardableResult
    func createOnRemote(_ peer: RemotePeer, onOpen: ((UUID) -> Void)? = nil) -> Bool {
        guard canCreateOnRemote(peer), let group = prepareRemote(peer) else { return false }
        group.requestingWindow = self
        let selection = selectedTabID
        let create = { [weak self, weak group] in
            guard let group, let requester = group.requestingWindow ?? group.catalogWindow else { return }
            guard peer.session.canCreateRemoteTerminalTab else {
                requester.tabCreationError = L("terminal.tab.create.failed")
                group.requestingWindow = nil
                return
            }
            peer.session.createRemoteTerminalTab { [weak self, weak group] shellID in
                guard let group, let destination = group.requestingWindow ?? group.catalogWindow,
                      destination.family.remoteGroups[peer.id] === group else { return }
                group.requestingWindow = nil
                destination.updateRemoteTabs(for: peer)
                guard let id = group.tabIDs[shellID] else { return }
                let shouldSelect = self === destination && destination.selectedTabID == selection
                if let owner = destination.family.owner(of: id), owner !== destination {
                    guard owner.transferTab(id, to: destination, at: destination.tabs.count, select: shouldSelect) else { return }
                } else if shouldSelect { destination.selectTab(id) }
                if shouldSelect { onOpen?(id) }
            }
        }
        if peer.session.canCreateRemoteTerminalTab {
            create()
        } else {
            group.createWhenReady = create
            peer.session.requestWorkspaceCatalogIfNeeded()
            updateRemoteTabs(for: peer)
        }
        return true
    }

    // Keep tab and shell identities across a transport interruption. The new connection
    // must deliver its own permission and complete catalog before any pane can send input.
    func suspendTerminal(on session: SessionModel, reconnect: @escaping (UUID) -> Void) {
        let id = ObjectIdentifier(session)
        guard let group = family.remoteGroups[id],
              let peer = family.members.flatMap(\.openRemotes).first(where: { $0.id == id }),
              let shell = preferredShell(for: peer) else { return }
        group.reconnect = reconnect
        group.createWhenReady = nil
        group.requestingWindow = nil
        for window in family.members {
            window.attachments.removeValue(forKey: id)
            window.objectWillChange.send()
        }
        if session.phase == .ended, group.recoveryPathObservation == nil {
            // The first attempt can start while Wi-Fi is still offline. Retry when a
            // usable path appears, as long as the user still has this group open.
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { [weak group] path in
                guard path.status == .satisfied else { return }
                Task { @MainActor in
                    guard let owner = group?.catalogWindow, owner.isRecovering(peer),
                          session.phase == .ended, session.connectionRejectionReason == nil else { return }
                    owner.retryTerminal(peer)
                }
            }
            group.recoveryPathObservation = AnyCancellable { monitor.cancel() }
            monitor.start(queue: .main)
        }
        reconnect(shell)
    }

    private func preferredShell(for peer: RemotePeer) -> UUID? {
        let selected = family.members.compactMap { $0.selectedTab?.remote }
        return selected.first(where: { $0.peer.id == peer.id })?.shell?.id ??
            family.members.flatMap(\.tabs).compactMap(\.remote).first(where: { $0.peer.id == peer.id })?.shell?.id
    }

    func endTerminalRecovery(on session: SessionModel) {
        let id = ObjectIdentifier(session)
        guard family.remoteGroups[id]?.reconnect != nil,
              let peer = family.members.flatMap(\.openRemotes).first(where: { $0.id == id }) else { return }
        removeRemote(peer)
    }

    fileprivate func isRecovering(_ peer: RemotePeer) -> Bool { family.remoteGroups[peer.id]?.reconnect != nil }

    fileprivate func retryTerminal(_ peer: RemotePeer) {
        if let shell = preferredShell(for: peer) { family.remoteGroups[peer.id]?.reconnect?(shell) }
    }

    private func prepareRemote(_ peer: RemotePeer) -> RemoteGroup? {
        guard canUseRemote(peer.session) else { return nil }
        if let group = family.remoteGroups[peer.id] { return group }
        guard canAddTab else { return nil }
        let group = RemoteGroup()
        group.catalogWindow = self
        family.remoteGroups[peer.id] = group
        peer.session.workspaceManagesTerminalSelection = true
        _ = acquireAttachment(for: peer)
        tabs.append(.remote(RemoteTab(id: group.placeholderID, peer: peer, shell: nil)))
        let session = peer.session
        Publishers.CombineLatest4(session.$remoteTerminalTabs, session.$remoteTerminalTabsAvailable,
                                  session.$remoteTerminalAllowed, session.$terminalChannelReady)
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak group] _ in
                guard let owner = group?.catalogWindow else { return }
                if owner.canUseRemote(session) { owner.updateRemoteTabs(for: peer) }
                else if group?.reconnect == nil { owner.removeRemote(peer) }
            }
            .store(in: &group.subscriptions)
        session.primaryTerminal.$state.dropFirst().receive(on: DispatchQueue.main)
            .sink { [weak group] state in
                guard let group, group.createWhenReady != nil,
                      case .closed(let reason) = state, session.terminalState == state else { return }
                group.createWhenReady = nil
                (group.requestingWindow ?? group.catalogWindow)?.tabCreationError = reason
                group.requestingWindow = nil
            }
            .store(in: &group.subscriptions)
        session.$remoteTabCreationError.dropFirst().compactMap { $0 }.receive(on: DispatchQueue.main)
            .sink { [weak group] error in
                (group?.requestingWindow ?? group?.catalogWindow)?.tabCreationError = error
                group?.requestingWindow = nil
            }
            .store(in: &group.subscriptions)
        updateRemoteTabs(for: peer)
        updateRemoteDestinations()
        publishLocalTerminals()
        return group
    }

    private func updateRemoteTabs(for peer: RemotePeer) {
        guard let group = family.remoteGroups[peer.id] else { return }
        let peer = knownRemotes.first { $0.id == peer.id } ?? peer
        let restoring = group.reconnect != nil
        if restoring {
            guard canUseRemote(peer.session) else { return }
            guard peer.session.remoteTerminalTabsAvailable else {
                peer.session.preferredTerminalTabOnReconnect = preferredShell(for: peer)
                peer.session.requestWorkspaceCatalogIfNeeded()
                return
            }
            group.reconnect = nil
            group.recoveryPathObservation = nil
        }
        let catalog = peer.session.remoteTerminalTabs
        let shellIDs = Set(catalog.map(\.id))
        group.tabIDs = group.tabIDs.filter { shellIDs.contains($0.key) }
        group.hiddenShells.formIntersection(shellIDs)
        let shells = catalog.filter { !group.hiddenShells.contains($0.id) }
        let old = family.members.flatMap(\.tabs).compactMap(\.remote).filter { $0.peer.id == peer.id }
        let replacement: [RemoteTab] = shells.isEmpty
            ? [RemoteTab(id: group.placeholderID, peer: peer, shell: nil)]
            : shells.map { shell in
                let id = group.tabIDs[shell.id] ?? UUID()
                group.tabIDs[shell.id] = id
                return RemoteTab(id: id, peer: peer, shell: shell)
            }
        // Refresh metadata by ID. A user can place other peers, local shells or tools between these tabs.
        let byID = Dictionary(uniqueKeysWithValues: replacement.map { ($0.id, $0) })
        let oldIDs = Set(old.map(\.id))
        if old.count != replacement.count || old.contains(where: { byID[$0.id]?.shell != $0.shell || byID[$0.id]?.peer != peer }) {
            let additions = replacement.filter { !oldIDs.contains($0.id) }
            for window in family.members {
                let last = window.tabs.last { $0.remote?.peer.id == peer.id }?.id
                guard let last else { continue }
                let previous = window.selectedTabID
                window.tabs = window.tabs.flatMap { tab -> [Tab] in
                    guard tab.remote?.peer.id == peer.id else { return [tab] }
                    var updated = byID[tab.id].map { [Tab.remote($0)] } ?? []
                    if window === group.catalogWindow && tab.id == last { updated += additions.map(Tab.remote) }
                    return updated
                }
                if let previous, !window.tabs.contains(where: { $0.id == previous }) {
                    window.selectedTabID = nil
                    if window.tabs.contains(where: { $0.remote?.peer.id == peer.id }) { window.selectRemoteGroup(peer) }
                    else if let next = window.tabs.first { window.selectTab(next.id) }
                }
                window.releaseUnusedAttachment(for: peer)
            }
            if group.catalogWindow?.openRemotes.contains(where: { $0.id == peer.id }) != true {
                group.catalogWindow = family.members.first { $0.openRemotes.contains { $0.id == peer.id } }
            }
        }
        if restoring {
            for window in family.members {
                if let tab = window.selectedTab?.remote, tab.peer.id == peer.id { window.selectTab(tab.id) }
                window.objectWillChange.send()
            }
        }
        if let create = group.createWhenReady, peer.session.remoteTerminalTabsAvailable {
            group.createWhenReady = nil
            create()
        }
    }

    private func selectRemoteGroup(_ peer: RemotePeer) {
        let remote = tabs.compactMap(\.remote).filter { $0.peer.id == peer.id }
        let selected = remote.first { $0.shell?.id == attachments[peer.id]?.tabID } ?? remote.first
        if let selected { selectTab(selected.id) }
    }

    private func publishLocalTerminals() {
        // The incoming shell catalog is built from this Mac's PTYs only.
        model.setLocalTerminals(family.members.flatMap(\.localTerminals), workspaceHasCapacity: canAddTab)
        for window in family.members where window !== self { window.objectWillChange.send() }
    }

    func selectTab(_ id: UUID) {
        guard let tab = tabs.first(where: { $0.id == id }) else { return }
        if let remote = tab.remote, !isRecovering(remote.peer) {
            guard let stream = acquireAttachment(for: remote.peer) else {
                tabCreationError = L("terminal.split.unavailable")
                return
            }
            if let shell = remote.shell {
                if stream === remote.peer.session.primaryTerminal { remote.peer.session.selectRemoteTerminalTab(shell.id) }
                else { stream.open(shell.id) }
            }
        }
        selectedTabID = id
    }

    private func releaseUnusedAttachment(for peer: RemotePeer) {
        guard !tabs.contains(where: { $0.remote?.peer.id == peer.id }),
              let stream = attachments.removeValue(forKey: peer.id) else { return }
        peer.session.releaseWindowTerminal(stream)
    }

    /// Transfer ownership without ever removing a local PTY from the published host catalog.
    @discardableResult
    func transferTab(_ id: UUID, to destination: TerminalWorkspace, at index: Int, select: Bool = true) -> Bool {
        guard family === destination.family, destination !== self,
              let source = tabs.firstIndex(where: { $0.id == id }) else { return false }
        let tab = tabs[source]
        let selected = selectedTabID == id
        if let remote = tab.remote {
            let peer = remote.peer
            let sourceStream = attachments[peer.id]
            let ownsStream = sourceStream != nil && sourceStream?.tabID == remote.shell?.id
            let last = tabs.filter { $0.remote?.peer.id == peer.id }.count == 1
            let remaining = tabs.filter { $0.id != id }
            let next = selected ? (remaining.isEmpty ? nil : remaining[min(source, remaining.count - 1)]) : selectedTab
            let needsBoth = next?.remote?.peer.id == peer.id
            let destinationNeedsStream = (select || destination.selectedTabID == nil) && destination.attachments[peer.id] == nil
            let reuseSource = destinationNeedsStream && !needsBoth && !canAddAttachment(for: peer)
            if select && destinationNeedsStream && !last && !canAddAttachment(for: peer) && (needsBoth || sourceStream == nil) {
                tabCreationError = L("terminal.split.unavailable")
                return false
            }
            if let stream = sourceStream, (ownsStream || last || reuseSource), select || destination.attachments[peer.id] == nil {
                let previous = destination.attachments.updateValue(stream, forKey: peer.id)
                attachments.removeValue(forKey: peer.id)
                if let previous { peer.session.releaseWindowTerminal(previous) }
            }
            if last, family.remoteGroups[peer.id]?.catalogWindow === self {
                family.remoteGroups[peer.id]?.catalogWindow = destination
            }
        }
        tabs.remove(at: source)
        destination.tabs.insert(tab, at: min(max(0, index), destination.tabs.count))
        if select || destination.selectedTabID == nil { destination.selectTab(id) }
        if selected {
            selectedTabID = nil
            if !tabs.isEmpty { selectTab(tabs[min(source, tabs.count - 1)].id) }
        }
        if let remote = tab.remote { releaseUnusedAttachment(for: remote.peer) }
        if case .local = tab { publishLocalTerminals() }
        return true
    }

    func returnTabsOnWindowClose(to destination: TerminalWorkspace) {
        guard family === destination.family, self !== destination else { return }
        selectedTabID = nil
        for tab in tabs {
            transferTab(tab.id, to: destination, at: destination.tabs.count, select: false)
        }
        for group in family.remoteGroups.values where group.requestingWindow === self {
            group.requestingWindow = destination
        }
        peerSubscriptions.removeAll()
        family.unregister(self)
    }

    @discardableResult
    func moveTab(_ id: UUID, relativeTo target: UUID, after: Bool) -> Bool {
        guard let source = tabs.firstIndex(where: { $0.id == id }),
              let destination = tabs.firstIndex(where: { $0.id == target }) else { return false }
        let insertion = destination + (after ? 1 : 0)
        guard insertion != source && insertion != source + 1 else { return true }
        let moved = tabs[source]
        tabs.move(fromOffsets: IndexSet(integer: source), toOffset: insertion)
        if case .local = moved { publishLocalTerminals() }
        return true
    }

    func selectAdjacentTab(forward: Bool) {
        guard let index = tabs.firstIndex(where: { $0.id == selectedTabID }), tabs.count > 1 else { return }
        let offset = forward ? 1 : tabs.count - 1
        selectTab(tabs[(index + offset) % tabs.count].id)
    }

    func closeTab(_ id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        switch tabs[index] {
        case let .tool(tab):
            tab.grantObservation = nil
            tab.close()
            family.toolViews.removeValue(forKey: id)
            removeTabs(at: IndexSet(integer: index))
            family.members.forEach { $0.updateRemoteDestinations() }
        case let .local(terminal):
            removeTabs(at: IndexSet(integer: index))
            publishLocalTerminals()
            terminal.onShellExit = nil
            terminal.close()
        case let .remote(tab):
            guard let shell = tab.shell, let group = family.remoteGroups[tab.peer.id],
                  family.members.flatMap(\.tabs).compactMap(\.remote).filter({ $0.peer.id == tab.peer.id }).count > 1 else {
                removeRemote(tab.peer)
                return
            }
            group.hiddenShells.insert(shell.id)
            removeTabs(at: IndexSet(integer: index))
            releaseUnusedAttachment(for: tab.peer)
            if group.catalogWindow === self, !openRemotes.contains(where: { $0.id == tab.peer.id }) {
                group.catalogWindow = family.members.first { $0.openRemotes.contains { $0.id == tab.peer.id } }
            }
            if let stream = attachments[tab.peer.id], stream.tabID == shell.id {
                stream.clear(sendClose: true)
            }
        }
    }

    private func removeTabs(at indices: IndexSet) {
        let selected = tabs.firstIndex { $0.id == selectedTabID }
        tabs.remove(atOffsets: indices)
        guard let selected, indices.contains(selected) else { return }
        let next = selected - indices.count(in: 0..<selected)
        if tabs.isEmpty { selectedTabID = nil }
        else { selectTab(tabs[min(next, tabs.count - 1)].id) }
    }

    private func removeRemote(_ peer: RemotePeer) {
        guard family.remoteGroups.removeValue(forKey: peer.id) != nil else { return }
        peer.session.workspaceManagesTerminalSelection = false
        for window in family.members {
            window.attachments.removeValue(forKey: peer.id)
            window.removeTabs(at: IndexSet(window.tabs.indices.filter { window.tabs[$0].remote?.peer.id == peer.id }))
            window.updateRemoteDestinations()
        }
        peer.session.closeTerminal()
        updateRemoteDestinations()
        publishLocalTerminals()
    }

    func closeAll() {
        for window in family.members {
            for id in window.tabs.map(\.id) { window.closeTab(id) }
        }
    }
}

enum MacWorkspacePage {
    case home, terminal, settings
}

private let remoteTerminalIcon = "cloud"

struct MacTabInsertion {
    let index: Int
    let after: Bool

    var offset: Int { index + (after ? 1 : 0) }

    init?(at point: CGPoint, slotWidth: CGFloat, rowHeight: CGFloat, count: Int) {
        guard count > 0, (-12...rowHeight + 12).contains(point.y) else { return nil }
        index = min(count - 1, max(0, Int(floor(point.x / slotWidth))))
        after = point.x > (CGFloat(index) + 0.5) * slotWidth
    }
}

struct MacTabDrag {
    let source: UUID
    let location: CGPoint
    let grabOffset: CGFloat
}

/// A non-activating drag image in screen coordinates. The original tab keeps the mouse gesture.
@MainActor
final class MacWorkspaceTabDragPanel: NSPanel {
    let tabID: UUID
    private let grab: NSPoint
    private weak var destination: TerminalWorkspace?
    private var escapeMonitor: Any?

    init(tab: TerminalWorkspace.Tab, remoteTitle: String?, width: CGFloat, grab: NSPoint, cancel: @escaping () -> Void) {
        tabID = tab.id
        self.grab = grab
        let size = NSSize(width: width, height: 28)
        super.init(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        ignoresMouseEvents = true
        isExcludedFromWindowsMenu = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        level = .floating
        animationBehavior = .none
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        let shape = RoundedRectangle(cornerRadius: JIKAStyle.buttonRadius)
        contentView = NSHostingView(rootView:
            WorkspaceTabTitle(tab: tab, remoteTitle: remoteTitle)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(JIKAStyle.ink)
                .lineLimit(1)
                .padding(.horizontal, 8)
                .frame(width: size.width, height: size.height)
                .background { shape.fill(JIKAStyle.sessionToolbar).overlay { shape.fill(.white.opacity(0.14)) } }
                .overlay { shape.strokeBorder(.white.opacity(0.4), lineWidth: 1) }
                .environment(\.colorScheme, .dark)
                .accessibilityHidden(true))
        setAccessibilityElement(false)
        escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.keyCode == 53 else { return event }
            MainActor.assumeIsolated { cancel() }
            return nil
        }
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func follow(_ point: NSPoint, from window: NSWindow) {
        setFrameTopLeftPoint(NSPoint(x: point.x - grab.x, y: point.y + grab.y + 4))
        if !isVisible { orderFrontRegardless() }
        if let source = window as? UnifiedWorkspaceWindow, case let .insert(target, index) = source.tabDrop(at: point) {
            if destination !== target.workspace {
                destination?.incomingTabInsertion = nil
                destination = target.workspace
            }
            if destination?.incomingTabInsertion != index { destination?.incomingTabInsertion = index }
        } else {
            clearDestination()
        }
    }

    private func clearDestination() {
        destination?.incomingTabInsertion = nil
        destination = nil
    }

    func dismiss() {
        if let escapeMonitor {
            NSEvent.removeMonitor(escapeMonitor)
            self.escapeMonitor = nil
        }
        clearDestination()
        orderOut(nil)
    }
}

@MainActor
private struct TabStripAnchor: NSViewRepresentable {
    final class Anchor: NSView {
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
    let workspace: TerminalWorkspace
    let slotWidth: CGFloat

    func makeNSView(context: Context) -> Anchor { Anchor() }
    func updateNSView(_ view: Anchor, context: Context) {
        workspace.stripAnchor = view
        workspace.tabSlotWidth = slotWidth
    }
}

struct MacWorkspaceBar<Incoming: View>: View {
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var workspace: TerminalWorkspace
    let page: MacWorkspacePage
    let openHome: () -> Void
    let openSettings: () -> Void
    let openTab: (UUID) -> Void
    let newTab: () -> Void
    @ViewBuilder let incoming: () -> Incoming
    private let buttonWidth: CGFloat = 30
    @GestureState private var tabDrag: (source: UUID, location: CGPoint)?
    @State private var dragPanel: MacWorkspaceTabDragPanel?
    @State private var dragCancelled = false

    var body: some View {
        HStack(spacing: 4) {
            Button(action: openHome) {
                JIKAMark()
                    .frame(width: 15, height: 15)
                    .frame(width: buttonWidth, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(WorkspaceIconStyle(selected: page == .home, tint: page == .home ? JIKAStyle.brandGreen : nil))
            .accessibilityLabel(Text(L("home.title")))
            .accessibilityAddTraits(page == .home ? .isSelected : [])
            .accessibilityIdentifier("mac.workspace.home")
            .help(L("home.title"))
            barButton(L("settings.title"), icon: "gearshape", selected: page == .settings,
                      id: "mac.workspace.settings", action: openSettings)
            Rectangle().fill(Color.white.opacity(0.14))
                .frame(width: 1 / displayScale, height: 16).padding(.horizontal, 5)
                .accessibilityHidden(true)
            tabStrip
            incoming()
        }
        .padding(.leading, 78)
        .padding(.trailing, 10)
        .frame(height: 32)
        .background(JIKAStyle.sessionToolbar)
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color.white.opacity(0.10)).frame(height: 1 / displayScale).allowsHitTesting(false)
        }
        .environment(\.colorScheme, .dark)
        .onChange(of: tabDrag?.source) { _, source in
            if source == nil { endDrag() }
        }
        .onChange(of: workspace.tabs.map(\.id)) { _, ids in
            if let panel = dragPanel, !ids.contains(panel.tabID) { cancelDrag() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            if dragPanel != nil { cancelDrag() }
        }
        .onDisappear { endDrag() }
    }

    private var tabStrip: some View {
        GeometryReader { area in
            let spacing: CGFloat = 4
            let minimumDragWidth: CGFloat = 24
            HStack(spacing: spacing) {
                if workspace.hasTabs {
                    let availableWidth = max(0, area.size.width - buttonWidth - minimumDragWidth - 2 * spacing)
                    let count = CGFloat(workspace.tabs.count)
                    let tabWidth = min(184, max(108, availableWidth / count))
                    let viewportWidth = min(availableWidth, tabWidth * count)
                    let displayedTabs = previewOrder(width: tabWidth)
                    ScrollViewReader { proxy in
                        ScrollView(.horizontal) {
                            HStack(spacing: 0) { tabs(displayedTabs, width: tabWidth, proxy: proxy) }
                                .frame(height: area.size.height)
                                .animation(reduceMotion || tabDrag == nil ? nil : .easeOut(duration: 0.14),
                                           value: displayedTabs.map(\.id))
                                .background(TabStripAnchor(workspace: workspace, slotWidth: tabWidth))
                                .coordinateSpace(name: "workspace.tabStrip")
                        }
                        .frame(width: viewportWidth)
                        .overlay(alignment: .leading) {
                            if let index = workspace.incomingTabInsertion {
                                let x = CGFloat(index) * tabWidth - (workspace.stripAnchor?.visibleRect.minX ?? 0)
                                insertionMark.offset(x: max(0, min(viewportWidth - 3, x - 1.5)))
                            }
                        }
                        .scrollIndicators(.hidden)
                        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                        .onChange(of: workspace.selectedTabID, initial: true) { _, id in
                            if let id { proxy.scrollTo(id) }
                        }
                        .onChange(of: availableWidth) { _, _ in
                            if let id = workspace.selectedTabID { proxy.scrollTo(id) }
                        }
                        .onChange(of: workspace.tabs.count) { _, _ in
                            if let id = workspace.selectedTabID { proxy.scrollTo(id) }
                        }
                    }
                }
                addButton.overlay(alignment: .leading) {
                    if !workspace.hasTabs && workspace.incomingTabInsertion != nil { insertionMark }
                }
                MacTitleBarDragRegion()
                    .frame(minWidth: minimumDragWidth, maxWidth: .infinity)
                    .frame(height: area.size.height)
            }
            .frame(height: area.size.height)
        }
    }

    private var addButton: some View {
        let hasRemotes = workspace.hasRemoteTabChoices
        let help = hasRemotes ? L("workspace.tab.choose") :
            workspace.canAddTab ? L("terminal.tab.open.on.mac") : L(.terminalTabLimit(TerminalTabInfo.maximumOpenTabs))
        return barButton(L("workspace.tab.new"), icon: "plus", selected: workspace.showingNewTabDestinations,
                         id: "terminal.workspace.new", help: help) {
            if !workspace.hasRemoteTabChoices { newTab() }
            else { workspace.showingNewTabDestinations.toggle() }
        }
        .fixedSize()
        .disabled(!hasRemotes && !workspace.canAddTab)
        .popover(isPresented: Binding(get: { workspace.showingNewTabDestinations }, set: { presented in
            guard workspace.showingNewTabDestinations != presented else { return }
            Task { @MainActor in workspace.showingNewTabDestinations = presented }
        }), arrowEdge: .bottom) {
            WorkspaceTabDestinations(workspace: workspace, openLocal: newTab, openTab: openTab)
        }
    }

    private func tabs(_ displayedTabs: [TerminalWorkspace.Tab], width: CGFloat, proxy: ScrollViewProxy) -> some View {
        ForEach(Array(displayedTabs.enumerated()), id: \.element.id) { index, tab in
            let lifted = !dragCancelled && tabDrag?.source == tab.id
            MacWorkspaceTab(tab: tab, position: index + 1,
                            remoteTitle: tab.remote.map { workspace.remoteTitle($0) },
                            selected: page == .terminal && workspace.selectedTabID == tab.id,
                            lifted: lifted,
                            activate: { openTab(tab.id) }, close: { workspace.onRequestCloseTab?(tab.id) },
                            reorder: reorderGesture(for: tab.id, width: width, proxy: proxy))
                .frame(width: width)
                .overlay(alignment: .trailing) {
                    if !lifted && index < displayedTabs.count - 1 {
                        Rectangle().fill(Color.white.opacity(0.16))
                            .frame(width: 1 / displayScale, height: 16)
                            .allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
                .id(tab.id)
        }
    }

    private func previewOrder(width: CGFloat) -> [TerminalWorkspace.Tab] {
        var tabs = workspace.tabs
        guard !dragCancelled, let drag = tabDrag, overTabStrip(drag.location),
              let source = tabs.firstIndex(where: { $0.id == drag.source }),
              let insertion = insertion(at: drag.location, width: width) else { return tabs }
        tabs.move(fromOffsets: IndexSet(integer: source), toOffset: insertion.offset)
        return tabs
    }

    private var insertionMark: some View {
        Capsule().fill(JIKAStyle.brandGreen).frame(width: 3, height: 28)
            .allowsHitTesting(false).accessibilityHidden(true)
    }

    private func overTabStrip(_ location: CGPoint) -> Bool {
        workspace.stripAnchor?.visibleRect.insetBy(dx: -6, dy: -12).contains(location) == true
    }

    private func endDrag() {
        dragPanel?.dismiss()
        dragPanel = nil
        dragCancelled = false
    }

    private func cancelDrag() {
        endDrag()
        dragCancelled = true
    }

    private func insertion(at point: CGPoint, width: CGFloat) -> MacTabInsertion? {
        MacTabInsertion(at: point, slotWidth: width, rowHeight: 32, count: workspace.tabs.count)
    }

    private func reorderGesture(for source: UUID, width: CGFloat, proxy: ScrollViewProxy) -> some Gesture {
        DragGesture(minimumDistance: 5, coordinateSpace: .named("workspace.tabStrip"))
            .updating($tabDrag) { value, drag, _ in
                drag = (source, value.location)
            }
            .onChanged { value in
                guard !dragCancelled, let anchor = workspace.stripAnchor, let window = anchor.window,
                      let index = workspace.tabs.firstIndex(where: { $0.id == source }) else { return }
                if dragPanel == nil {
                    let tab = workspace.tabs[index]
                    let grab = NSPoint(x: value.startLocation.x - CGFloat(index) * width - 4, y: value.startLocation.y - 2)
                    dragPanel = MacWorkspaceTabDragPanel(tab: tab, remoteTitle: tab.remote.map { workspace.remoteTitle($0) },
                                                        width: width - 8, grab: grab, cancel: cancelDrag)
                }
                dragPanel?.follow(window.convertPoint(toScreen: anchor.convert(value.location, to: nil)), from: window)
                guard overTabStrip(value.location) else { return }
                // Reveal the next tab as the pointer approaches it in an overflowing strip.
                let direction: CGFloat = value.translation.width < 0 ? -1 : 1
                let point = CGPoint(x: value.location.x + direction * width / 2, y: value.location.y)
                if let neighbor = insertion(at: point, width: width) {
                    proxy.scrollTo(workspace.tabs[neighbor.index].id)
                }
            }
            .onEnded { value in
                let cancelled = dragCancelled
                endDrag()
                guard !cancelled else { return }
                if let anchor = workspace.stripAnchor, let window = anchor.window {
                    let point = window.convertPoint(toScreen: anchor.convert(value.location, to: nil))
                    if workspace.finishExternalDrag?(source, point) == true { return }
                }
                if let insertion = insertion(at: value.location, width: width) {
                    workspace.moveTab(source, relativeTo: workspace.tabs[insertion.index].id, after: insertion.after)
                }
            }
    }

    private func barButton(_ name: String, icon: String, selected: Bool, id: String,
                           tint: Color? = nil, help: String? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: selected ? .medium : .regular))
                .frame(width: buttonWidth, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(WorkspaceIconStyle(selected: selected, tint: tint))
        .accessibilityLabel(Text(name))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(id)
        .help(help ?? name)
    }
}

@MainActor
private struct WorkspaceTabDestinations: View {
    @ObservedObject var workspace: TerminalWorkspace
    let openLocal: () -> Void
    let openTab: (UUID) -> Void
    private let visibleRemoteRows = 6
    private let rowSpacing: CGFloat = 3

    var body: some View {
        VStack(spacing: 5) {
            Button {
                workspace.showingNewTabDestinations = false
                openLocal()
            } label: {
                WorkspaceDestinationLabel(name: Text(verbatim: L(.terminalTabDestinationLabel("local"))),
                                          icon: "desktopcomputer")
            }
            .disabled(!workspace.canAddTab)
            .accessibilityIdentifier("terminal.workspace.new.local")
            if workspace.hasRemoteTabChoices {
                Rectangle().fill(JIKAStyle.separatorStrong)
                    .frame(height: 1)
                    .padding(.horizontal, 10)
                    .accessibilityHidden(true)
                if workspace.remoteDestinations.count + workspace.toolDestinations.count > visibleRemoteRows {
                    ScrollView { remoteRows }
                        .frame(height: CGFloat(visibleRemoteRows) * WorkspaceDestinationStyle.rowHeight +
                               CGFloat(visibleRemoteRows - 1) * rowSpacing)
                } else {
                    remoteRows
                }
            }
        }
        .buttonStyle(WorkspaceDestinationStyle())
        .focusEffectDisabled()
        .padding(8)
        .frame(width: 268)
    }

    private var remoteRows: some View {
        VStack(spacing: rowSpacing) {
            ForEach(workspace.remoteDestinations) { peer in
                RemoteTabDestinationRow(workspace: workspace, peer: peer, openTab: openTab)
            }
            ForEach(workspace.toolDestinations) { destination in
                Button {
                    workspace.showingNewTabDestinations = false
                    if let tab = workspace.openTool(destination.kind, for: destination.peer) { openTab(tab.id) }
                } label: {
                    WorkspaceDestinationLabel(name: Text(verbatim: "\(destination.kind.openTitle) · \(destination.peer.name)"),
                                              icon: destination.kind.icon, tint: JIKAStyle.brandGreen)
                }
                .help(destination.peer.name)
            }
        }
    }
}

@MainActor
private struct RemoteTabDestinationRow: View {
    @ObservedObject var workspace: TerminalWorkspace
    @ObservedObject private var session: SessionModel
    let peer: TerminalWorkspace.RemotePeer
    let openTab: (UUID) -> Void

    init(workspace: TerminalWorkspace, peer: TerminalWorkspace.RemotePeer, openTab: @escaping (UUID) -> Void) {
        self.workspace = workspace
        session = peer.session
        self.peer = peer
        self.openTab = openTab
    }

    var body: some View {
        let number = workspace.remoteNumber(peer)
        let title = L(.terminalTabDestinationLabel(peer.name))
        Button {
            workspace.showingNewTabDestinations = false
            workspace.createOnRemote(peer, onOpen: openTab)
        } label: {
            WorkspaceDestinationLabel(name: Text(verbatim: title), icon: remoteTerminalIcon,
                                      tint: JIKAStyle.brandGreen, number: number)
        }
        .disabled(!workspace.canCreateOnRemote(peer))
        .accessibilityLabel(Text(verbatim: number.map { "\($0) \(title)" } ?? title))
        .accessibilityIdentifier("terminal.workspace.new.R\(number.map(String.init) ?? "")")
        .help(peer.name)
    }
}

private struct WorkspaceDestinationLabel: View {
    let name: Text
    let icon: String
    var tint = JIKAStyle.muted
    var number: Int?

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: 22)
                .accessibilityHidden(true)
            if let number {
                Text(verbatim: String(number))
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(JIKAStyle.ink)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 3)
                    .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: JIKAStyle.smallRadius))
            }
            name.font(.system(size: 13, weight: .medium))
                .foregroundStyle(JIKAStyle.ink)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct WorkspaceDestinationStyle: ButtonStyle {
    static let rowHeight: CGFloat = 36

    @Environment(\.isEnabled) private var enabled
    @Environment(\.isFocused) private var focused
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: JIKAStyle.buttonRadius)
        let highlight = configuration.isPressed ? 0.18 : (hovered || focused ? 0.10 : 0)
        configuration.label
            .padding(.horizontal, 9)
            .frame(height: Self.rowHeight)
            .background(Color.white.opacity(enabled ? highlight : 0), in: shape)
            .overlay {
                if focused && enabled {
                    shape.strokeBorder(JIKAStyle.accentLine).allowsHitTesting(false)
                }
            }
            .contentShape(shape)
            .opacity(enabled ? 1 : 0.45)
            .onHover { hovered = $0 }
    }
}

private struct WorkspaceIconStyle: ButtonStyle {
    let selected: Bool
    let tint: Color?
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(tint ?? (selected ? JIKAStyle.ink : JIKAStyle.muted))
            .background(Color.white.opacity(configuration.isPressed ? 0.17 : selected ? 0.11 : 0),
                        in: RoundedRectangle(cornerRadius: JIKAStyle.insetRadius))
            .opacity(enabled ? 1 : 0.4)
    }
}

@MainActor
private struct MacWorkspaceTab<Reorder: Gesture>: View {
    let tab: TerminalWorkspace.Tab
    let position: Int
    let remoteTitle: String?
    let selected: Bool
    let lifted: Bool
    let activate: () -> Void
    let close: () -> Void
    let reorder: Reorder
    @State private var hovered = false

    var body: some View {
        Button(action: activate) {
            WorkspaceTabTitle(tab: tab, remoteTitle: remoteTitle)
                .lineLimit(1).truncationMode(.tail)
                .opacity(lifted ? 0 : 1)
                .padding(.leading, 8)
                .padding(.trailing, 26)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .simultaneousGesture(reorder)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityAction(named: Text("terminal.tab.close"), close)
        .accessibilityIdentifier("terminal.workspace.tab.\(position)")
        .help(position <= 9 ? L(.terminalTabPositionShortcut(tab.tooltip, position, position)) : tab.tooltip)
        .overlay(alignment: .trailing) {
            Group {
                if hovered && !lifted {
                    Button(action: close) {
                        Image(systemName: "xmark").font(.system(size: 9, weight: .semibold))
                            .frame(width: 20, height: 24).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(JIKAStyle.muted)
                    .accessibilityLabel(closeLabel)
                    .accessibilityIdentifier("terminal.workspace.tab.\(position).close")
                    .help("terminal.tab.close")
                } else {
                    Color.clear.frame(width: 20, height: 24).allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .padding(.trailing, 4)
        }
        .font(.system(size: 12, weight: selected ? .medium : .regular))
        .foregroundStyle(selected ? JIKAStyle.ink : JIKAStyle.muted)
        .background {
            if lifted {
                RoundedRectangle(cornerRadius: JIKAStyle.insetRadius)
                    .strokeBorder(.white.opacity(0.18), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                    .padding(.horizontal, 4).padding(.vertical, 3)
            } else {
                Color.white.opacity(selected ? 0.095 : hovered ? 0.05 : 0)
            }
        }
        .overlay(alignment: .bottom) {
            if selected && !lifted {
                Rectangle().fill(JIKAStyle.brandGreen).frame(height: 2).allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .onHover { hovered = $0 }
    }

    private var closeLabel: Text {
        switch tab {
        case let .local(terminal): Text(.terminalTabCloseNumber(terminal.number))
        case let .remote(tab): Text(.terminalTabCloseNamed(remoteTitle ?? tab.peer.name))
        case let .tool(tab): Text(.terminalTabCloseNamed(tab.label))
        }
    }

}

private struct WorkspaceTabTitle: View {
    let tab: TerminalWorkspace.Tab
    let remoteTitle: String?

    var body: some View {
        switch tab {
        case let .local(terminal):
            LocalProcessTitle(terminal: terminal)
        case let .tool(tab):
            HStack(spacing: 5) {
                Image(systemName: tab.kind.icon).foregroundStyle(JIKAStyle.brandGreen).fixedSize()
                Text(verbatim: tab.peer.name)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: tab.label))
        case let .remote(tab):
            let name = remoteTitle ?? tab.peer.name
            HStack(spacing: 5) {
                Image(systemName: remoteTerminalIcon)
                    .foregroundStyle(JIKAStyle.brandGreen)
                    .font(.system(size: 11, weight: .medium))
                    .fixedSize()
                    .accessibilityHidden(true)
                Text(verbatim: name)
                    .accessibilityLabel(Text(verbatim: tab.shell == nil ? name : "\(name), \(tab.peer.name)"))
            }
        }
    }
}


@MainActor
struct TerminalWorkspaceView: View {
    @ObservedObject var workspace: TerminalWorkspace
    let isVisible: Bool
    @ObservedObject private var profiles: TerminalProfileStore

    init(workspace: TerminalWorkspace, isVisible: Bool = true, profiles: TerminalProfileStore? = nil) {
        self.workspace = workspace
        self.isVisible = isVisible
        self.profiles = profiles ?? .shared
    }

    var body: some View {
        ZStack {
            ForEach(workspace.localTerminals) { terminal in
                let selected = isVisible && workspace.selectedTabID == terminal.id
                ShellTerminalPane(terminal: terminal, isSelected: selected)
                    .modifier(WorkspacePaneVisibility(selected: selected))
            }
            ForEach(workspace.openRemotes) { peer in
                let selected = isVisible && workspace.selectedTab?.remote?.peer.id == peer.id
                if workspace.isRecovering(peer) {
                    MacTerminalRecoveryView(model: peer.session, retry: { workspace.retryTerminal(peer) })
                        .modifier(WorkspacePaneVisibility(selected: selected))
                } else if let attachment = workspace.attachment(for: peer) {
                    RemoteTerminalPane(model: peer.session, attachment: attachment, isSelected: selected, showsTabBar: false,
                                       onOpenURL: { url in
                        workspace.openTool(.browser, for: peer)?.browserTabs?.openTerminalLink(url)
                    }, onOpenFile: { location in
                        workspace.openTool(.files, for: peer)?.fileOpening = location
                    })
                    .modifier(WorkspacePaneVisibility(selected: selected))
                }
            }
            ForEach(workspace.toolTabs) { tab in
                let selected = isVisible && workspace.selectedTabID == tab.id
                MacPeerToolMount(workspace: workspace, tab: tab, selected: selected)
                    .disabled(!selected)
                    .modifier(WorkspacePaneVisibility(selected: selected))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(terminalHex: profiles.profile.background).opacity(Double(profiles.profile.backgroundOpacity) / 100))
        .overlay(alignment: .topTrailing) {
            if isVisible { MacTerminalFindBar(workspace: workspace) }
        }
    }
}

private struct MacTerminalRecoveryView: View {
    @ObservedObject var model: SessionModel
    let retry: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            if model.phase == .ended || model.phase == .idle || model.phase == .connected {
                Text("terminal.reconnect.unavailable")
                if let error = model.error { Text(verbatim: error).font(.caption) }
                Button("action.try.again", action: retry)
            } else {
                ProgressView("connection.restoring")
            }
        }
        .padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
    }
}

private struct WorkspacePaneVisibility: ViewModifier {
    let selected: Bool

    func body(content: Content) -> some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .opacity(selected ? 1 : 0)
            .allowsHitTesting(selected)
            .accessibilityHidden(!selected)
            .zIndex(selected ? 1 : 0)
    }
}

private struct LocalProcessTitle: View {
    @ObservedObject var terminal: LocalTerminalSession

    var body: some View { Text(verbatim: "\(terminal.number)  \(terminal.title)") }
}

/// Let the unused space in a custom title bar act like a window title bar.
struct MacTitleBarDragRegion: NSViewRepresentable {
    final class DragView: NSView {
        private var dragStart: (frame: NSRect, pointer: NSPoint)?

        override func mouseDown(with event: NSEvent) {
            guard let window else { return }
            dragStart = nil
            if event.clickCount == 2 {
                window.performZoom(nil)
            } else if !window.styleMask.contains(.fullScreen) {
                dragStart = (window.frame, event.cgEvent?.unflippedLocation ?? window.convertPoint(toScreen: event.locationInWindow))
            }
        }

        override func mouseDragged(with event: NSEvent) {
            guard let window, let dragStart else { return }
            let pointer = event.cgEvent?.unflippedLocation ?? window.convertPoint(toScreen: event.locationInWindow)
            let frame = dragStart.frame.offsetBy(dx: pointer.x - dragStart.pointer.x, dy: pointer.y - dragStart.pointer.y)
            let screen = NSScreen.screens.first { $0.frame.contains(pointer) } ?? window.screen
            window.setFrameOrigin(window.constrainFrameRect(frame, to: screen).origin)
        }

        override func mouseUp(with event: NSEvent) { dragStart = nil }
    }

    func makeNSView(context: Context) -> DragView { DragView() }
    func updateNSView(_ view: DragView, context: Context) {}
}
