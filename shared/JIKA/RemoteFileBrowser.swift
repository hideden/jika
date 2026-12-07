import CoreTransferable
import Foundation
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct RemoteFileBrowser: View {
    @ObservedObject private var files: FileTransferSession
    private let opening: SharedFolderLocation?
    private let inWorkspace: Bool
    private let isSelected: Bool
    private let keepOnDisappear: () -> Bool
    @State private var pendingLink: SharedFolderLocation?
    private let maximumPreviewBytes: Int64 = 32 * 1024 * 1024
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var folderGrant: UUID?
    @State private var path: [String] = []
    @State private var entries: [FileTransferEntry]?
    @State private var revealedFile: String?
    @State private var activity: String?
    @State private var operation: Task<Void, Never>?
    #if os(macOS)
    @State private var dropTargeted = false
    private let allowsMultipleUploads = true
    #else
    private let allowsMultipleUploads = false
    #endif
    @State private var importing = false
    @State private var uploadTarget: UploadTarget?
    @State private var exporting = false
    @State private var downloaded: TransferFileCopy?
    @State private var previewCopy: TransferFileCopy?
    @State private var previewURL: URL?
    @State private var transferMessage: String?
    #if os(iOS)
    @State private var keyboardImportFailure: KeyboardImportFailure?
    #endif

    private struct UploadTarget {
        let grant: UUID
        let path: [String]
    }

    init(model: SessionModel, opening: SharedFolderLocation? = nil, inWorkspace: Bool = false, isSelected: Bool = true,
         keepOnDisappear: @escaping () -> Bool = { false }) {
        self.keepOnDisappear = keepOnDisappear
        self.inWorkspace = inWorkspace
        self.isSelected = isSelected
        files = model.files
        self.opening = opening
    }

    private var folder: SharedFileRoot? { files.sharedFolders.first { $0.grant == folderGrant } }

    var body: some View {
        presentation
        #if os(macOS)
        .frame(minWidth: 440, idealWidth: 580, minHeight: 320, idealHeight: 440)
        .contentShape(Rectangle())
        .dropDestination(for: URL.self) { urls, _ in
            guard canAcceptDrop, let grant = folderGrant, !urls.isEmpty, urls.allSatisfy(\.isFileURL) else { return false }
            upload(urls, target: UploadTarget(grant: grant, path: path))
            return true
        } isTargeted: { dropTargeted = $0 }
        .overlay {
            if dropTargeted && canAcceptDrop {
                RoundedRectangle(cornerRadius: 8).strokeBorder(JIKAStyle.accent, lineWidth: 2)
                    .allowsHitTesting(false)
            }
        }
        #endif
        .onChange(of: files.grant, initial: true) { _, _ in
            cancel()
            pendingLink = nil
            uploadTarget = nil
            importing = false
            showFolderPicker()
            previewURL = nil
            if let opening, files.hasFolder(opening.grant) {
                loadLink(opening)
            } else if files.sharedFolders.count == 1, let first = files.sharedFolders.first {
                folderGrant = first.grant
                load([])
            }
        }
        .onChange(of: opening?.id) { _, _ in
            guard let opening, files.hasFolder(opening.grant) else { return }
            if operation == nil { loadLink(opening) }
            else { pendingLink = opening }
        }
        .onChange(of: activity) { _, label in
            if label == nil, let link = pendingLink {
                pendingLink = nil
                if files.hasFolder(link.grant) { loadLink(link) }
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.data], allowsMultipleSelection: allowsMultipleUploads) { result in
            defer { uploadTarget = nil }
            guard let target = uploadTarget, folderGrant == target.grant, files.hasFolder(target.grant), target.path == path else { return }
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
            if case .failure(let error) = result { report(error) }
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
        #endif
        .onDisappear { if !keepOnDisappear() { cancel() } }
    }

    @ViewBuilder private var presentation: some View {
        if inWorkspace {
            contents.background(JIKAStyle.canvas)
        } else {
            NavigationStack {
                contents
                    .navigationTitle("files.transfer.title")
                    #if os(iOS)
                    .navigationBarTitleDisplayMode(.inline)
                    #endif
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("action.close") { dismiss() }
                        }
                        if folder != nil, files.access == .readWrite {
                            ToolbarItem(placement: .primaryAction) { uploadButton }
                        }
                    }
            }
        }
    }

    #if os(macOS)
    private var canAcceptDrop: Bool {
        isSelected && folder != nil && files.access == .readWrite && operation == nil && !importing && !exporting
    }
    #endif

    private var uploadButton: some View {
        Button {
            guard let grant = folderGrant else { return }
            uploadTarget = UploadTarget(grant: grant, path: path)
            importing = true
        } label: { Label("files.upload", systemImage: "square.and.arrow.up") }
        .disabled(activity != nil)
    }

    private var contents: some View {
        VStack(spacing: 0) {
            if let folder {
                folderHeader(folder.name)
                    .padding(12)
                Divider()
                if let entries, !entries.isEmpty {
                    folderList(entries)
                } else if entries != nil {
                    ContentUnavailableView("files.folder.empty", systemImage: "folder")
                } else {
                    Spacer()
                }
            } else if !files.sharedFolders.isEmpty {
                folderPicker
            } else {
                ContentUnavailableView("files.folder.unavailable", systemImage: "folder.badge.questionmark",
                                       description: Text("files.transfer.permission.hint"))
            }
            if let activity {
                let progress = files.progress
                let details = downloadProgressLabel(progress)
                Divider()
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(verbatim: activity).lineLimit(1).truncationMode(.middle)
                        ProgressView(value: progress?.fractionCompleted)
                            .progressViewStyle(.linear)
                            .accessibilityHidden(details != nil)
                        if let details {
                            Text(verbatim: details)
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityElement(children: .combine)
                    Button("action.cancel") { cancel() }
                }
                .padding(12)
            }
        }
    }

    private var folderPicker: some View {
        List(files.sharedFolders) { folder in
            Button { load([], in: folder.grant) } label: {
                HStack(spacing: 10) {
                    Image(systemName: "folder").foregroundStyle(.tint)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: folder.name)
                        if let path = folder.terminalPaths?.first, files.sharedFolders.filter({ $0.name == folder.name }).count > 1 {
                            Text(verbatim: path)
                                .font(.caption).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle)
                        }
                    }
                    Spacer()
                    Image(systemName: "chevron.forward").foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .disabled(activity != nil)
    }

    private func showFolderPicker() {
        folderGrant = nil
        path = []
        entries = nil
        revealedFile = nil
    }

    private func downloadProgressLabel(_ progress: FileTransferProgress?) -> String? {
        guard let progress, progress.direction == .download else { return nil }
        let bytes = ByteCountFormatStyle(style: .file, spellsOutZero: false, locale: locale)
        let received = progress.transferredBytes.formatted(bytes)
        let total = progress.totalBytes.formatted(bytes)
        let percent = progress.fractionCompleted.formatted(.percent.precision(.fractionLength(0)).rounded(rule: .down).locale(locale))
        return "\(received) / \(total) (\(percent))"
    }

    private func folderList(_ entries: [FileTransferEntry]) -> some View {
        ScrollViewReader { proxy in
            List(entries) { entry in
                let previewable = canPreview(entry)
                HStack(spacing: 10) {
                    Button { select(entry, preview: previewable) } label: {
                        entryLabel(entry, preview: previewable)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint(entry.isDirectory ? Text("files.folder.open") :
                                       previewable ? Text("files.preview.open") : Text("files.download.save"))
                    if previewable {
                        Button { select(entry, preview: false) } label: {
                            Label("files.download.save", systemImage: "arrow.down.circle")
                                .labelStyle(.iconOnly)
                        }
                        .buttonStyle(.borderless)
                    }
                    #if os(iOS)
                    if entry.isKeyboardLayoutFile {
                        Button("keyboard.library.import") { importKeyboardLayout(entry) }
                            .buttonStyle(.borderless)
                            .accessibilityIdentifier("files.import.keyboard")
                    }
                    #endif
                }
                .listRowBackground(revealedFile == entry.name ? Color.accentColor.opacity(0.16) : Color.clear)
                .id(entry.name)
            }
            .disabled(activity != nil)
            .onChange(of: revealedFile, initial: true) { _, name in
                if let name { proxy.scrollTo(name, anchor: .center) }
            }
        }
    }

    @ViewBuilder
    private func folderHeader(_ folder: String) -> some View {
        #if os(macOS)
        let location = folderBreadcrumbs(folder)
        #else
        let location = Text(verbatim: ([folder] + path).joined(separator: " / "))
            .lineLimit(typeSize.isAccessibilitySize ? 2 : 1).truncationMode(.middle)
            .frame(maxWidth: .infinity, alignment: .leading)
        #endif
        let parent = Button {
            if path.isEmpty { showFolderPicker() }
            else { load(Array(path.dropLast())) }
        } label: {
            Label(path.isEmpty ? LocalizedStringKey("files.folder.shared") : "files.folder.parent", systemImage: "chevron.backward")
        }
        .labelStyle(.iconOnly)
        .disabled((path.isEmpty && files.sharedFolders.count == 1) || activity != nil)
        let refresh = Button { load(path) } label: {
            Label("files.folder.refresh", systemImage: "arrow.clockwise")
        }
        .labelStyle(.iconOnly)
        .disabled(activity != nil)

        if typeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 4) {
                location
                HStack {
                    parent
                    readOnlyLabel
                    Spacer()
                    if inWorkspace && files.access == .readWrite { uploadButton }
                    refresh
                }
            }
        } else {
            HStack {
                parent
                location
                readOnlyLabel
                if inWorkspace && files.access == .readWrite { uploadButton }
                refresh
            }
        }
    }

    #if os(macOS)
    private func folderBreadcrumbs(_ folder: String) -> some View {
        let components = [folder] + path
        let ancestors = components.indices.dropLast()
        let current = Text(verbatim: path.last ?? folder)
            .lineLimit(1)
            .truncationMode(.middle)
        let separator = Text("/").foregroundStyle(.secondary).accessibilityHidden(true)

        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                ForEach(ancestors, id: \.self) { depth in
                    Button { load(Array(path.prefix(depth))) } label: {
                        Text(verbatim: components[depth])
                    }
                    .buttonStyle(.borderless)
                    .tint(JIKAStyle.accentText)
                    separator
                }
                current
            }
            .fixedSize(horizontal: true, vertical: false)

            HStack(spacing: 6) {
                if !ancestors.isEmpty {
                    Menu {
                        ForEach(ancestors, id: \.self) { depth in
                            Button { load(Array(path.prefix(depth))) } label: {
                                Text(verbatim: components[depth])
                            }
                        }
                    } label: {
                        Label("files.folder.parent", systemImage: "ellipsis").labelStyle(.iconOnly)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    separator
                }
                current
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .disabled(activity != nil)
    }
    #endif

    @ViewBuilder
    private var readOnlyLabel: some View {
        if files.access == .readOnly {
            Label("files.permission.read.only.title", systemImage: "lock")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func entryLabel(_ entry: FileTransferEntry, preview: Bool) -> some View {
        let icon = Image(systemName: entry.isDirectory ? "folder" : "doc").foregroundStyle(.tint)
        let action = Image(systemName: entry.isDirectory ? "chevron.forward" : preview ? "eye" : "arrow.down.circle")
            .foregroundStyle(.secondary)
        let name = Text(verbatim: entry.name)
        let size = Text(verbatim: ByteCountFormatter.string(fromByteCount: entry.size, countStyle: .file))
            .font(.caption).foregroundStyle(.secondary)
        if typeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 6) {
                name.fixedSize(horizontal: false, vertical: true)
                HStack {
                    icon
                    if !entry.isDirectory { size }
                    Spacer()
                    action
                }
                .font(.caption)
            }
        } else {
            HStack {
                icon
                name.lineLimit(2).truncationMode(.middle)
                Spacer()
                if !entry.isDirectory { size }
                action
            }
        }
    }

    private func load(_ destination: [String], in preferredFolder: UUID? = nil) {
        guard let root = preferredFolder ?? folderGrant, files.hasFolder(root) else { return }
        run(L("files.folder.loading")) {
            let contents = await Self.sorted(try await files.list(destination, folder: root))
            try Task.checkCancellation()
            guard files.hasFolder(root) else { throw CancellationError() }
            folderGrant = root
            entries = contents
            path = destination
            revealedFile = nil
        }
    }

    private func loadLink(_ location: SharedFolderLocation) {
        run(L("files.folder.loading")) {
            let listing = try await files.list(opening: location)
            let sorted = await Self.sorted(listing.entries)
            try Task.checkCancellation()
            guard files.hasFolder(location.grant) else { throw CancellationError() }
            folderGrant = location.grant
            path = listing.path
            revealedFile = listing.revealedFile
            entries = sorted
        }
    }

    private nonisolated static func sorted(_ contents: [FileTransferEntry]) async -> [FileTransferEntry] {
        contents.sorted {
            if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    private func canPreview(_ entry: FileTransferEntry) -> Bool {
        guard !entry.isDirectory, entry.size <= maximumPreviewBytes,
              let type = UTType(filenameExtension: (entry.name as NSString).pathExtension) else { return false }
        return type.conforms(to: .image) || type.conforms(to: .pdf)
    }

    private func select(_ entry: FileTransferEntry, preview: Bool) {
        guard let root = folderGrant else { return }
        let destination = path + [entry.name]
        if entry.isDirectory {
            load(destination)
            return
        }
        run(L(.filesDownloading(entry.name))) {
            let copy = try TransferFileCopy(name: entry.name)
            try await files.download(destination, to: copy.url, maximumSize: preview ? maximumPreviewBytes : nil, folder: root)
            try Task.checkCancellation()
            guard files.hasFolder(root) else { throw CancellationError() }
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
    private func importKeyboardLayout(_ entry: FileTransferEntry) {
        guard let root = folderGrant else { return }
        let source = path + [entry.name]
        run(L(.filesDownloading(entry.name)), keyboardFileName: entry.name) {
            let layout = try await entry.importKeyboardLayout(into: .shared) { destination, limit in
                try await files.download(source, to: destination, maximumSize: limit, folder: root)
                guard files.hasFolder(root) else { throw CancellationError() }
            }
            transferMessage = L("keyboard.library.imported") + "\n" + KeyboardLayoutLibrary.shared.title(for: layout)
        }
    }
    #endif

    private func upload(_ sources: [URL], target: UploadTarget) {
        guard let first = sources.first else { return }
        run(L(.filesUploading(first.lastPathComponent))) {
            let failures = try await files.uploadFiles(sources, to: target.path, folder: target.grant) { index, name in
                let label = L(.filesUploading(name))
                activity = sources.count == 1 ? label : "(\(index + 1)/\(sources.count)) \(label)"
            } didUpload: {
                // A later cancellation must leave the completed files visible.
                let contents = await Self.sorted(try await files.list(target.path, folder: target.grant))
                try Task.checkCancellation()
                entries = contents
            }
            if !failures.isEmpty { transferMessage = failures.joined(separator: "\n") }
        }
    }

    private func run(_ label: String, keyboardFileName: String? = nil, perform: @escaping @MainActor () async throws -> Void) {
        guard operation == nil else { return }
        activity = label
        operation = Task {
            do { try await perform() }
            catch { if !Task.isCancelled { report(error, keyboardFileName: keyboardFileName) } }
            if !Task.isCancelled {
                activity = nil
                operation = nil
            }
        }
    }

    private func cancel() {
        guard let operation else { return }
        operation.cancel()
        self.operation = nil
        activity = nil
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
