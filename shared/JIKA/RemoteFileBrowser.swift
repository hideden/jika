import CoreTransferable
import Foundation
#if os(iOS)
import PhotosUI
#endif
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

/// Browses the folders a Mac shares. On a Mac it is a table that lists one folder or expands folders in place.
/// On iPhone and iPad each folder is its own full-screen page.
@MainActor
struct RemoteFileBrowser: View {
    @ObservedObject private var files: FileTransferSession
    private let opening: SharedFolderLocation?
    private let inWorkspace: Bool
    private let isSelected: Bool
    private let keepOnDisappear: () -> Bool
    @State private var pendingLink: SharedFolderLocation?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    /// Entries of each folder already read, sorted by name.
    @State private var listings: [SharedFolderKey: [FileTransferEntry]] = [:]
    @State private var listingsRevision = 0
    @State private var loadingFolder: SharedFolderKey?
    @State private var unreadable: Set<SharedFolderKey> = []
    @State private var revealed: RevealedItem?
    /// A download or upload, shown with its progress. Reading a folder has no label.
    @State private var activity: String?
    @State private var operation: Task<Void, Never>?
    @State private var operationIsListing = false
    #if os(macOS)
    @State private var location: SharedFolderKey?
    @AppStorage("files.browser.layout") private var layout = MacFileBrowserLayout.list
    @State private var expanded: Set<SharedFolderKey> = []
    @State private var selection: FileBrowserRow.ID?
    @State private var sortOrder = [KeyPathComparator(\FileBrowserRow.name, comparator: .localizedStandard)]
    @State private var rows: [FileBrowserRow] = []
    @State private var dropTargeted = false
    private let allowsMultipleUploads = true
    #else
    @State private var stack: [SharedFolderKey] = []
    @AppStorage("files.browser.sort") private var phoneSort = FileBrowserSort.name
    private let allowsMultipleUploads = false
    #endif
    @State private var importing = false
    @State private var uploadTarget: SharedFolderKey?
    @State private var exporting = false
    @State private var downloaded: TransferFileCopy?
    @State private var previewCopy: TransferFileCopy?
    @State private var previewURL: URL?
    @State private var transferMessage: String?
    #if os(iOS)
    @State private var keyboardImportFailure: KeyboardImportFailure?
    @State private var pickingPhotos = false
    @State private var pickedPhotos: [PhotosPickerItem] = []
    #endif

    private struct RevealedItem: Equatable {
        let folder: SharedFolderKey
        let name: String
    }

    private struct PageLoad: Hashable {
        let key: SharedFolderKey
        let idle: Bool
    }

    init(model: SessionModel, opening: SharedFolderLocation? = nil, inWorkspace: Bool = false, isSelected: Bool = true,
         keepOnDisappear: @escaping () -> Bool = { false }) {
        self.keepOnDisappear = keepOnDisappear
        self.inWorkspace = inWorkspace
        self.isSelected = isSelected
        files = model.files
        self.opening = opening
    }

    /// The folder on screen. Uploads and drops go here.
    private var current: SharedFolderKey? {
        #if os(macOS)
        location
        #else
        stack.last ?? soleRoot
        #endif
    }

    /// With one shared folder, its root is the first page and the list of shared folders is skipped.
    private var soleRoot: SharedFolderKey? {
        guard files.sharedFolders.count == 1, let only = files.sharedFolders.first else { return nil }
        return SharedFolderKey(grant: only.grant, path: [])
    }

    private var canUpload: Bool { files.access == .readWrite }

    private func folderName(_ grant: UUID) -> String? {
        files.sharedFolders.first { $0.grant == grant }?.name
    }

    var body: some View {
        presentation
        #if os(macOS)
        // A mounted workspace already supplies its own size. Enforcing the
        // standalone window minimum here would draw over the tab sidebar.
        .frame(minWidth: inWorkspace ? 0 : 440, idealWidth: 720, minHeight: inWorkspace ? 0 : 320, idealHeight: 460)
        .contentShape(Rectangle())
        .dropDestination(for: URL.self) { urls, _ in
            guard canAcceptDrop, let target = current, !urls.isEmpty, urls.allSatisfy(\.isFileURL) else { return false }
            upload(urls, target: target)
            return true
        } isTargeted: { dropTargeted = $0 }
        .overlay {
            if dropTargeted && canAcceptDrop {
                RoundedRectangle(cornerRadius: 8).strokeBorder(JIKAStyle.accent, lineWidth: 2)
                    .allowsHitTesting(false)
            }
        }
        #endif
        .onChange(of: files.grant, initial: true) { _, _ in reset() }
        .onChange(of: opening?.id) { _, _ in
            guard let opening, files.hasFolder(opening.grant) else { return }
            if operation == nil || operationIsListing { loadLink(opening) }
            else { pendingLink = opening }
        }
        .onChange(of: operation == nil) { _, idle in
            if idle, let link = pendingLink {
                pendingLink = nil
                if files.hasFolder(link.grant) { loadLink(link) }
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.data], allowsMultipleSelection: allowsMultipleUploads) { result in
            defer { uploadTarget = nil }
            guard let target = uploadTarget, target == current, files.hasFolder(target.grant) else { return }
            switch result {
            case .success(let sources):
                upload(sources, target: target)
            case .failure(let error): report(error)
            }
        } onCancellation: {
            uploadTarget = nil
        }
        .fileExporter(isPresented: Binding(get: { isSelected && exporting }, set: { exporting = $0 }), item: downloaded, defaultFilename: downloaded?.url.lastPathComponent) { result in
            downloaded = nil
            switch result {
            case .success(let saved):
                #if os(macOS)
                // The save panel copies the download. Mark the copy itself rather than rely on the copy keeping it.
                if files.checksDownloadsWithGatekeeper { GatekeeperCheck.mark(saved) }
                #else
                _ = saved
                #endif
            case .failure(let error): report(error)
            }
        } onCancellation: {
            downloaded = nil
        }
        .quickLookPreview(Binding(get: { isSelected ? previewURL : nil }, set: { previewURL = $0 }))
        .onChange(of: previewURL) { _, url in
            if url == nil { previewCopy = nil }
        }
        .alert("files.transfer.title", isPresented: Binding(get: { isSelected && transferMessage != nil }, set: { if !$0 { transferMessage = nil } })) {
            Button("action.close", role: .cancel) {}
        } message: {
            Text(verbatim: transferMessage ?? "")
        }
        #if os(iOS)
        .keyboardImportFailureSheet(Binding(get: { isSelected ? keyboardImportFailure : nil }, set: { keyboardImportFailure = $0 }))
        // The system picker runs outside the app, so reading the chosen photos needs no access to the whole library.
        .photosPicker(isPresented: $pickingPhotos, selection: $pickedPhotos, maxSelectionCount: nil,
                      selectionBehavior: .ordered, matching: .any(of: [.images, .videos]), preferredItemEncoding: .current)
        .onChange(of: pickedPhotos) { _, items in
            guard !items.isEmpty else { return }
            pickedPhotos = []
            defer { uploadTarget = nil }
            guard let target = uploadTarget, target == current, files.hasFolder(target.grant) else { return }
            uploadPhotos(items, target: target)
        }
        #endif
        .onDisappear { if !keepOnDisappear() { cancel() } }
    }

    @ViewBuilder private var presentation: some View {
        #if os(macOS)
        if inWorkspace {
            macBrowser
        } else {
            NavigationStack {
                macBrowser
                    .navigationTitle("files.transfer.title")
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("action.close") { dismiss() }
                        }
                    }
            }
        }
        #else
        phoneBrowser
        #endif
    }

    private func reset() {
        cancel()
        pendingLink = nil
        uploadTarget = nil
        importing = false
        listings = [:]
        listingsRevision += 1
        unreadable = []
        revealed = nil
        previewURL = nil
        #if os(iOS)
        pickingPhotos = false
        stack = []
        #else
        location = nil
        expanded = []
        selection = nil
        #endif
        if let opening, files.hasFolder(opening.grant) {
            loadLink(opening)
        } else {
            #if os(macOS)
            // The iPhone's first page loads itself when it appears.
            if let soleRoot { navigate(to: soleRoot) }
            #endif
        }
    }

    // MARK: - Mac

    #if os(macOS)
    private var canAcceptDrop: Bool {
        isSelected && location != nil && canUpload && activity == nil && !importing && !exporting
    }

    private struct RowsInput: Equatable {
        let revision: Int
        let location: SharedFolderKey?
        let expanded: Set<SharedFolderKey>
        let layout: MacFileBrowserLayout
        let order: [KeyPathComparator<FileBrowserRow>]
    }

    private var macBrowser: some View {
        VStack(spacing: 0) {
            macHeader
            macContents
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .disabled(activity != nil)
            MacFileStatusBar(activity: activity, fraction: files.progress?.fractionCompleted,
                             details: downloadProgressLabel(files.progress),
                             dropHint: location != nil && canUpload, cancel: cancel)
        }
        .background(JIKAStyle.canvas)
        .onChange(of: rowsInput, initial: true) { _, _ in rebuildRows() }
    }

    private var rowsInput: RowsInput {
        RowsInput(revision: listingsRevision, location: location, expanded: expanded, layout: layout, order: sortOrder)
    }

    private var macHeader: MacFileBrowserHeader {
        let canGoUp: Bool = location.map { !$0.path.isEmpty || files.sharedFolders.count > 1 } ?? false
        let refreshAction: (() -> Void)? = location == nil ? nil : { refresh() }
        return MacFileBrowserHeader(
            rootName: location.flatMap { folderName($0.grant) },
            path: location?.path ?? [],
            canGoUp: canGoUp,
            busy: activity != nil,
            readOnly: location != nil && files.access == .readOnly,
            layout: $layout,
            goUp: { goUp() },
            navigate: { openAncestor($0) },
            refresh: refreshAction,
            upload: macUpload)
    }

    /// A breadcrumb. Depth zero is the shared folder itself.
    private func openAncestor(_ depth: Int) {
        guard let location else { return }
        navigate(to: SharedFolderKey(grant: location.grant, path: Array(location.path.prefix(depth))))
    }

    private var macUpload: (() -> Void)? {
        guard location != nil, canUpload else { return nil }
        return { chooseUploads { importing = true } }
    }

    @ViewBuilder private var macContents: some View {
        if let location {
            if let entries = listings[location] {
                MacFileTable(rows: rows, layout: layout, expanded: expanded, loadingFolder: loadingFolder,
                             selection: $selection, sortOrder: $sortOrder, locale: locale,
                             activate: activate, toggle: toggle, openFolder: { navigate(to: $0.key) },
                             preview: { select($0.entry, in: $0.folder, preview: true) },
                             download: { select($0.entry, in: $0.folder, preview: false) })
                    .overlay {
                        if entries.isEmpty {
                            ContentUnavailableView {
                                Label("files.folder.empty", systemImage: "folder")
                            } description: {
                                if canUpload { Text("files.drop.hint") }
                            }
                        }
                    }
            } else {
                ProgressView().controlSize(.small)
            }
        } else if loadingFolder != nil && soleRoot != nil {
            ProgressView().controlSize(.small)
        } else if !files.sharedFolders.isEmpty {
            List(files.sharedFolders) { folder in
                Button { navigate(to: SharedFolderKey(grant: folder.grant, path: [])) } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "folder.fill")
                            .font(.title3)
                            .foregroundStyle(JIKAStyle.accentText)
                            .frame(width: 26)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: folder.name).foregroundStyle(JIKAStyle.ink)
                            if let path = folder.terminalPaths?.first, files.sharedFolders.filter({ $0.name == folder.name }).count > 1 {
                                Text(verbatim: path)
                                    .font(.caption).foregroundStyle(JIKAStyle.muted)
                                    .lineLimit(1).truncationMode(.middle)
                            }
                        }
                        Spacer()
                        if loadingFolder == SharedFolderKey(grant: folder.grant, path: []) {
                            ProgressView().controlSize(.mini)
                        }
                        Image(systemName: "chevron.forward").foregroundStyle(JIKAStyle.tertiary)
                    }
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .scrollContentBackground(.hidden)
        } else {
            ContentUnavailableView("files.folder.unavailable", systemImage: "folder.badge.questionmark",
                                   description: Text("files.transfer.permission.hint"))
        }
    }

    private func rebuildRows() {
        guard let location else { rows = []; return }
        func flatten(_ key: SharedFolderKey, depth: Int) -> [FileBrowserRow] {
            guard let entries = listings[key] else { return [] }
            return entries.map { FileBrowserRow(folder: key, entry: $0, depth: depth) }
                .foldersFirst(sortedBy: sortOrder)
                .flatMap { row -> [FileBrowserRow] in
                    guard layout == .outline, row.entry.isDirectory, expanded.contains(row.key) else { return [row] }
                    return [row] + flatten(row.key, depth: depth + 1)
                }
        }
        rows = flatten(location, depth: 0)
    }

    /// Lists a folder and shows it. The previous folder stays on screen until it arrives.
    private func navigate(to key: SharedFolderKey) {
        load(key) {
            location = key
            selection = nil
            revealed = nil
            // Folders are read again when they are shown again. Only the ones still expanded here stay.
            expanded = expanded.filter { key.contains($0) }
            listings = listings.filter { $0.key == key || expanded.contains($0.key) }
            listingsRevision += 1
        }
    }

    private func goUp() {
        guard let location else { return }
        if let parent = location.parent {
            navigate(to: parent)
        } else if files.sharedFolders.count > 1 {
            if operationIsListing { cancel() }
            self.location = nil
            selection = nil
        }
    }

    /// Double-click or Return. A folder opens in the list and expands in the outline.
    private func activate(_ row: FileBrowserRow) {
        if row.entry.isDirectory {
            if layout == .outline { toggle(row) } else { navigate(to: row.key) }
        } else {
            select(row.entry, in: row.folder, preview: row.entry.canPreview)
        }
    }

    private func toggle(_ row: FileBrowserRow) {
        let key = row.key
        if expanded.contains(key) {
            expanded.remove(key)
        } else if listings[key] != nil {
            expanded.insert(key)
        } else {
            load(key) { expanded.insert(key) }
        }
    }

    /// Reads the folder again, and every folder expanded inside it.
    private func refresh() {
        guard let location else { return }
        let open = layout == .outline
            ? expanded.filter { location.contains($0) }.sorted { $0.path.count < $1.path.count } : []
        run(nil, listing: location) {
            store(try await listFolder(location), for: location)
            var stillOpen: Set<SharedFolderKey> = []
            for key in open {
                guard let parent = key.parent, let name = key.path.last,
                      listings[parent]?.contains(where: { $0.isDirectory && $0.name == name }) == true else { continue }
                store(try await listFolder(key), for: key)
                stillOpen.insert(key)
            }
            expanded = expanded.filter { !location.contains($0) || stillOpen.contains($0) }
            listings = listings.filter { $0.key == location || stillOpen.contains($0.key) || !location.contains($0.key) }
            listingsRevision += 1
        }
    }
    #endif

    // MARK: - iPhone and iPad

    #if os(iOS)
    private var phoneBrowser: some View {
        NavigationStack(path: $stack) {
            Group {
                if let soleRoot {
                    folderPage(soleRoot)
                } else if !files.sharedFolders.isEmpty {
                    sharedFoldersPage
                } else {
                    ContentUnavailableView("files.folder.unavailable", systemImage: "folder.badge.questionmark",
                                           description: Text("files.transfer.permission.hint"))
                        .navigationTitle("files.transfer.title")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar { closeButton }
                }
            }
            .navigationDestination(for: SharedFolderKey.self) { folderPage($0) }
        }
        .tint(JIKAStyle.accentText)
        .onChange(of: stack) { _, levels in
            // A folder is read again when it is opened again, so it is never older than the last visit.
            let kept = Set(levels + [soleRoot].compactMap { $0 })
            listings = listings.filter { kept.contains($0.key) }
            unreadable = unreadable.filter { kept.contains($0) }
            listingsRevision += 1
            if let revealed, !kept.contains(revealed.folder) { self.revealed = nil }
            if let loadingFolder, !kept.contains(loadingFolder), operationIsListing { cancel() }
        }
        .onChange(of: phoneSort) { _, sort in
            listings = listings.mapValues { sort.sorted($0) }
        }
    }

    @ToolbarContentBuilder
    private var closeButton: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button("action.close") { dismiss() }
                .accessibilityIdentifier("files.close")
        }
    }

    private var sharedFoldersPage: some View {
        List(files.sharedFolders) { folder in
            NavigationLink(value: SharedFolderKey(grant: folder.grant, path: [])) {
                let duplicate = files.sharedFolders.filter { $0.name == folder.name }.count > 1
                PhoneFileRow(entry: FileTransferEntry(name: folder.name, isDirectory: true, size: 0), locale: locale,
                             caption: duplicate ? folder.terminalPaths?.first : nil)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(JIKAStyle.canvas)
        .navigationTitle("files.transfer.title")
        .navigationBarTitleDisplayMode(.large)
        .toolbar { closeButton }
    }

    private func folderPage(_ key: SharedFolderKey) -> some View {
        let entries = listings[key]
        return ScrollViewReader { proxy in
            List {
                if let entries {
                    Section {
                        ForEach(entries) { entry in fileRow(entry, in: key) }
                    } header: {
                        if files.access == .readOnly && !entries.isEmpty {
                            Label("files.permission.read.only.title", systemImage: "lock.fill")
                                .font(.footnote)
                                .foregroundStyle(JIKAStyle.muted)
                                .accessibilityIdentifier("files.readOnly")
                        }
                    }
                    .listSectionSeparator(.hidden, edges: .top)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .disabled(activity != nil)
            .refreshable { await reload(key) }
            .overlay { folderPlaceholder(key, entries: entries) }
            .onChange(of: revealed, initial: true) { _, item in
                if let item, item.folder == key { proxy.scrollTo(item.name, anchor: .center) }
            }
        }
        .background(JIKAStyle.canvas)
        .navigationTitle(Text(verbatim: key.path.last ?? folderName(key.grant) ?? ""))
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            if key == soleRoot { closeButton }
            ToolbarItemGroup(placement: .primaryAction) {
                sortMenu
                if canUpload { uploadMenu(prominent: false) }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let activity {
                PhoneTransferBar(activity: activity, fraction: files.progress?.fractionCompleted,
                                 details: downloadProgressLabel(files.progress), cancel: cancel)
            }
        }
        // A page reads its folder once nothing else is running, so it never cancels a link that is still opening.
        .task(id: PageLoad(key: key, idle: operation == nil)) {
            // A folder that failed waits for Try Again, or for the page to be opened again.
            if listings[key] == nil, !unreadable.contains(key), operation == nil { load(key) }
        }
    }

    @ViewBuilder
    private func folderPlaceholder(_ key: SharedFolderKey, entries: [FileTransferEntry]?) -> some View {
        if let entries {
            if entries.isEmpty {
                ContentUnavailableView {
                    Label("files.folder.empty", systemImage: "folder")
                } description: {
                    if canUpload { Text("files.empty.upload.hint") }
                } actions: {
                    if canUpload {
                        uploadMenu(prominent: true)
                            .buttonStyle(.borderedProminent)
                    }
                }
            }
        } else if unreadable.contains(key) && loadingFolder != key {
            ContentUnavailableView {
                Label("files.folder.load.failed", systemImage: "exclamationmark.triangle")
            } actions: {
                Button("action.try.again") { load(key) }
                    .buttonStyle(.bordered)
                    .disabled(activity != nil)
            }
        } else {
            ProgressView()
        }
    }

    @ViewBuilder
    private func fileRow(_ entry: FileTransferEntry, in key: SharedFolderKey) -> some View {
        let highlighted = revealed == RevealedItem(folder: key, name: entry.name)
        Group {
            if entry.isDirectory {
                NavigationLink(value: key.child(entry.name)) {
                    PhoneFileRow(entry: entry, locale: locale)
                }
                .accessibilityHint(Text("files.folder.open"))
            } else {
                HStack(spacing: 2) {
                    Button { select(entry, in: key, preview: entry.canPreview) } label: {
                        PhoneFileRow(entry: entry, locale: locale)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint(entry.canPreview ? Text("files.preview.open") : Text("files.download.save"))
                    if entry.isKeyboardLayoutFile {
                        Button("keyboard.library.import") { importKeyboardLayout(entry, in: key) }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .fixedSize()
                            .accessibilityIdentifier("files.import.keyboard")
                    }
                    Button { select(entry, in: key, preview: false) } label: {
                        Image(systemName: "arrow.down.circle")
                            .font(.title3)
                            .foregroundStyle(JIKAStyle.accentText)
                            .frame(width: 40, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(Text("files.download.save"))
                }
                .contextMenu {
                    if entry.canPreview {
                        Button("files.preview.open", systemImage: "eye") { select(entry, in: key, preview: true) }
                    }
                    Button("files.download.save", systemImage: "arrow.down.circle") { select(entry, in: key, preview: false) }
                    if entry.isKeyboardLayoutFile {
                        Button("keyboard.library.import", systemImage: "keyboard") { importKeyboardLayout(entry, in: key) }
                    }
                }
            }
        }
        .listRowBackground(highlighted ? JIKAStyle.accentSoft : Color.clear)
        .id(entry.name)
    }

    private var sortMenu: some View {
        Menu {
            Picker(selection: $phoneSort) {
                ForEach(FileBrowserSort.allCases) { option in
                    Text(option.title).tag(option)
                }
            } label: {
                Text("files.sort")
            }
        } label: {
            Label("files.sort", systemImage: "arrow.up.arrow.down")
        }
        .accessibilityIdentifier("files.sort")
    }

    private func uploadMenu(prominent: Bool) -> some View {
        // Screenshots and camera photos live in Photos, which the Files picker cannot reach.
        Menu {
            Button { chooseUploads { pickingPhotos = true } } label: {
                Label("files.upload.photos", systemImage: "photo.on.rectangle")
            }
            .accessibilityIdentifier("files.upload.photos")
            Button { chooseUploads { importing = true } } label: {
                Label("files.upload.files", systemImage: "folder")
            }
            .accessibilityIdentifier("files.upload.files")
        } label: {
            Label("files.upload", systemImage: prominent ? "arrow.up.doc" : "plus")
        }
        .menuOrder(.fixed)
        .disabled(activity != nil)
        .accessibilityIdentifier(prominent ? "files.upload.empty" : "files.upload")
    }

    /// Pull to refresh waits until the folder has been read again.
    private func reload(_ key: SharedFolderKey) async {
        guard activity == nil, load(key) else { return }
        await operation?.value
    }

    private func levels(for key: SharedFolderKey) -> [SharedFolderKey] {
        let levels = (0...key.path.count).map { SharedFolderKey(grant: key.grant, path: Array(key.path.prefix($0))) }
        return soleRoot?.grant == key.grant ? Array(levels.dropFirst()) : levels
    }
    #endif

    // MARK: - Operations

    private func chooseUploads(_ present: () -> Void) {
        guard let current else { return }
        uploadTarget = current
        present()
    }

    private func downloadProgressLabel(_ progress: FileTransferProgress?) -> String? {
        guard let progress, progress.direction == .download else { return nil }
        let bytes = ByteCountFormatStyle(style: .file, spellsOutZero: false, locale: locale)
        let received = progress.transferredBytes.formatted(bytes)
        let total = progress.totalBytes.formatted(bytes)
        let percent = progress.fractionCompleted.formatted(.percent.precision(.fractionLength(0)).rounded(rule: .down).locale(locale))
        return "\(received) / \(total) (\(percent))"
    }

    private func store(_ entries: [FileTransferEntry], for key: SharedFolderKey) {
        listings[key] = entries
        listingsRevision += 1
        unreadable.remove(key)
    }

    /// Reads one folder. `then` runs once its entries are stored.
    @discardableResult
    private func load(_ key: SharedFolderKey, then: @escaping @MainActor () -> Void = {}) -> Bool {
        guard files.hasFolder(key.grant) else { return false }
        return run(nil, listing: key) {
            do {
                store(try await listFolder(key), for: key)
            } catch {
                if !Task.isCancelled { unreadable.insert(key) }
                throw error
            }
            then()
        }
    }

    private func listFolder(_ key: SharedFolderKey) async throws -> [FileTransferEntry] {
        try await files.waitUntilIdle()
        let entries = try await files.list(key.path, folder: key.grant)
        #if os(iOS)
        let contents = await Self.sorted(entries, by: phoneSort)
        #else
        let contents = await Self.sorted(entries, by: .name)
        #endif
        try Task.checkCancellation()
        guard files.hasFolder(key.grant) else { throw CancellationError() }
        return contents
    }

    private nonisolated static func sorted(_ entries: [FileTransferEntry], by sort: FileBrowserSort) async -> [FileTransferEntry] {
        sort.sorted(entries)
    }

    private func loadLink(_ link: SharedFolderLocation) {
        run(nil, listing: SharedFolderKey(grant: link.grant, path: Array(link.path.dropLast()))) {
            try await files.waitUntilIdle()
            let listing = try await files.list(opening: link)
            #if os(iOS)
            let entries = await Self.sorted(listing.entries, by: phoneSort)
            #else
            let entries = await Self.sorted(listing.entries, by: .name)
            #endif
            try Task.checkCancellation()
            guard files.hasFolder(link.grant) else { throw CancellationError() }
            let key = SharedFolderKey(grant: link.grant, path: listing.path)
            #if os(macOS)
            location = key
            expanded = []
            selection = listing.revealedFile.map { key.path + [$0] }
            #else
            stack = levels(for: key)
            #endif
            store(entries, for: key)
            revealed = listing.revealedFile.map { RevealedItem(folder: key, name: $0) }
        }
    }

    private func select(_ entry: FileTransferEntry, in folder: SharedFolderKey, preview: Bool) {
        guard !entry.isDirectory else { return }
        let source = folder.path + [entry.name]
        run(L(.filesDownloading(entry.name))) {
            let copy = try TransferFileCopy(name: entry.name)
            try await files.waitUntilIdle()
            try await files.download(source, to: copy.url, maximumSize: preview ? FileTransferEntry.maximumPreviewBytes : nil,
                                     folder: folder.grant)
            try Task.checkCancellation()
            guard files.hasFolder(folder.grant) else { throw CancellationError() }
            if preview {
                previewCopy = copy
                previewURL = copy.url
            } else {
                downloaded = copy
                exporting = true
            }
        }
    }

    #if os(iOS)
    private func importKeyboardLayout(_ entry: FileTransferEntry, in folder: SharedFolderKey) {
        let source = folder.path + [entry.name]
        run(L(.filesDownloading(entry.name)), keyboardFileName: entry.name) {
            try await files.waitUntilIdle()
            let before = KeyboardLayoutLibrary.shared.revisions
            let layout = try await entry.importKeyboardLayout(into: .shared) { destination, limit in
                try await files.download(source, to: destination, maximumSize: limit, folder: folder.grant)
                guard files.hasFolder(folder.grant) else { throw CancellationError() }
            }
            let replaced = KeyboardLayoutLibrary.isReplacement(before: before, imported: layout)
            transferMessage = (replaced ? L("keyboard.library.replaced") : L("keyboard.library.imported"))
                + "\n" + KeyboardLayoutLibrary.shared.title(for: layout)
        }
    }
    #endif

    private func upload(_ sources: [URL], target: SharedFolderKey) {
        guard let first = sources.first else { return }
        run(L(.filesUploading(first.lastPathComponent))) {
            try await files.waitUntilIdle()
            let failures = try await files.uploadFiles(sources, to: target.path, folder: target.grant) { index, name in
                let label = L(.filesUploading(name))
                activity = sources.count == 1 ? label : "(\(index + 1)/\(sources.count)) \(label)"
            } didUpload: {
                // A later cancellation must leave the completed files visible.
                store(try await listFolder(target), for: target)
            }
            if !failures.isEmpty { transferMessage = failures.joined(separator: "\n") }
        }
    }

    #if os(iOS)
    private func uploadPhotos(_ items: [PhotosPickerItem], target: SharedFolderKey) {
        run(L("files.photos.loading")) {
            try await files.waitUntilIdle()
            let failures = try await files.uploadPhotos(items, to: target.path, folder: target.grant) { index, name in
                let label = name.map { L(.filesUploading($0)) } ?? L("files.photos.loading")
                activity = items.count == 1 ? label : "(\(index + 1)/\(items.count)) \(label)"
            } didUpload: {
                store(try await listFolder(target), for: target)
            }
            if !failures.isEmpty { transferMessage = failures.joined(separator: "\n") }
        }
    }
    #endif

    /// One request at a time. Reading a folder gives way to anything newer; a transfer does not.
    @discardableResult
    private func run(_ label: String?, listing key: SharedFolderKey? = nil, keyboardFileName: String? = nil,
                     perform: @escaping @MainActor () async throws -> Void) -> Bool {
        if let running = operation {
            guard operationIsListing else { return false }
            running.cancel()
        }
        activity = label
        loadingFolder = key
        operationIsListing = label == nil
        operation = Task {
            do { try await perform() }
            catch { if !Task.isCancelled { report(error, keyboardFileName: keyboardFileName) } }
            if !Task.isCancelled {
                activity = nil
                loadingFolder = nil
                operation = nil
                operationIsListing = false
            }
        }
        return true
    }

    private func cancel() {
        guard let operation else { return }
        operation.cancel()
        self.operation = nil
        activity = nil
        loadingFolder = nil
        operationIsListing = false
    }

    private func report(_ error: Error, keyboardFileName: String? = nil) {
        guard (error as? CocoaError)?.code != .userCancelled, !(error is CancellationError) else { return }
        #if os(iOS)
        if let keyboardFileName {
            keyboardImportFailure = KeyboardImportFailure(fileName: keyboardFileName, error: error)
            return
        }
        #endif
        transferMessage = error.localizedDescription
    }
}


#if os(iOS)
extension FileTransferEntry {
    var isKeyboardLayoutFile: Bool {
        !isDirectory && FileTransferSession.validComponent(name) && KeyboardLayoutLibrary.accepts(URL(fileURLWithPath: name))
    }

    @MainActor
    func importKeyboardLayout(into library: KeyboardLayoutLibrary,
                              download: (URL, Int64) async throws -> Void) async throws -> KeyboardLayoutFile {
        guard isKeyboardLayoutFile else { throw CocoaError(.fileReadUnsupportedScheme) }
        let limit = Int64(KeyboardLayoutFile.maximumBytes)
        guard size <= limit else { throw KeyboardLayoutError.limit }
        let copy = try TransferFileCopy(name: name)
        defer { withExtendedLifetime(copy) {} }
        do { try await download(copy.url, limit) }
        catch FileTransferError.previewTooLarge { throw KeyboardLayoutError.limit }
        try Task.checkCancellation()
        return try await library.importFile(at: copy.url)
    }
}
#endif

extension FileTransferSession {
    /// The picker and Finder share the same ordered queue and permission checks.
    func uploadFiles(_ sources: [URL], to path: [String], folder: UUID,
                     willUpload: (Int, String) -> Void, didUpload: () async throws -> Void) async throws -> [String] {
        var failures: [String] = []
        for (index, source) in sources.enumerated() {
            try Task.checkCancellation()
            guard hasFolder(folder), access == .readWrite else { throw FileTransferError.unavailable }
            let name = source.lastPathComponent
            willUpload(index, name)
            do {
                let copy = try TransferFileCopy(name: name)
                try await copy.importFile(source)
                try Task.checkCancellation()
                try await upload(copy.url, to: path + [name], folder: folder)
            } catch {
                try Task.checkCancellation()
                guard hasFolder(folder), access == .readWrite else { throw FileTransferError.unavailable }
                failures.append("\(name) — \(error.localizedDescription)")
                continue
            }
            try Task.checkCancellation()
            try await didUpload()
        }
        return failures
    }
}

#if os(iOS)
extension FileTransferSession {
    /// Each photo is copied out of Photos just before it is sent, so a long selection never holds every copy at once.
    func uploadPhotos(_ items: [PhotosPickerItem], to path: [String], folder: UUID,
                      willUpload: (Int, String?) -> Void, didUpload: () async throws -> Void) async throws -> [String] {
        var failures: [String] = []
        for (index, item) in items.enumerated() {
            try Task.checkCancellation()
            guard hasFolder(folder), access == .readWrite else { throw FileTransferError.unavailable }
            willUpload(index, nil)
            var name = L(.filesPhotoNumbered(index + 1))
            do {
                guard let photo = try await item.loadTransferable(type: PickedPhoto.self) else {
                    throw CocoaError(.fileReadNoSuchFile)
                }
                try Task.checkCancellation()
                guard hasFolder(folder), access == .readWrite else { throw FileTransferError.unavailable }
                name = photo.copy.url.lastPathComponent
                willUpload(index, name)
                try await upload(photo.copy.url, to: path + [name], folder: folder)
            } catch {
                try Task.checkCancellation()
                guard hasFolder(folder), access == .readWrite else { throw FileTransferError.unavailable }
                failures.append("\(name) — \(error.localizedDescription)")
                continue
            }
            try Task.checkCancellation()
            try await didUpload()
        }
        return failures
    }
}

/// The original file from Photos, such as `IMG_0123.PNG` or `IMG_0124.HEIC`, under its own name.
private struct PickedPhoto: Transferable {
    let copy: TransferFileCopy

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { try await PickedPhoto($0) }
        FileRepresentation(importedContentType: .movie) { try await PickedPhoto($0) }
    }

    init(_ received: ReceivedTransferredFile) async throws {
        let original = received.file.lastPathComponent
        let suffix = received.file.pathExtension.isEmpty ? "" : "." + received.file.pathExtension
        let name = FileTransferSession.validComponent(original)
            ? original : "Photo-" + UUID().uuidString.prefix(8) + suffix
        copy = try TransferFileCopy(name: name)
        try await copy.importFile(received.file)
    }
}
#endif

// Keep the bytes on disk until the system's save picker finishes exporting them.
private final class TransferFileCopy: Transferable, Sendable {
    let url: URL

    init(name: String) throws {
        guard FileTransferSession.validComponent(name) else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        url = directory.appendingPathComponent(name, isDirectory: false)
    }

    deinit { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .data) { item in
            SentTransferredFile(item.url)
        }
        .suggestedFileName { $0.url.lastPathComponent }
    }

    func importFile(_ source: URL) async throws {
        // A File Provider can materialize an iCloud document during coordinated reading.
        let coordinator = NSFileCoordinator()
        let reader = Task.detached(priority: .userInitiated) { [self] in
            let scoped = source.startAccessingSecurityScopedResource()
            defer { if scoped { source.stopAccessingSecurityScopedResource() } }
            var coordinationError: NSError?
            var result: Result<Void, Error>?
            coordinator.coordinate(readingItemAt: source, options: [], error: &coordinationError) { readable in
                result = Result {
                    try Task.checkCancellation()
                    let values = try readable.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                    guard values.isRegularFile == true, values.isSymbolicLink != true else {
                        throw CocoaError(.fileReadUnsupportedScheme)
                    }
                    let input = try FileHandle(forReadingFrom: readable)
                    defer { try? input.close() }
                    guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
                        throw CocoaError(.fileWriteUnknown)
                    }
                    let output = try FileHandle(forWritingTo: url)
                    defer { try? output.close() }
                    while true {
                        try Task.checkCancellation()
                        guard let block = try input.read(upToCount: 1_048_576), !block.isEmpty else { break }
                        try output.write(contentsOf: block)
                    }
                }
            }
            if let coordinationError { throw coordinationError }
            guard let result else { throw CocoaError(.fileReadUnknown) }
            try result.get()
        }
        try await withTaskCancellationHandler {
            try await reader.value
        } onCancel: {
            reader.cancel()
            coordinator.cancel()
        }
    }
}
