import CoreTransferable
import Foundation
import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct RemoteFileBrowser: View {
    @ObservedObject private var files: FileTransferSession
    @Environment(\.dismiss) private var dismiss
    @State private var path: [String] = []
    @State private var entries: [FileTransferEntry]?
    @State private var activity: String?
    @State private var operation: Task<Void, Never>?
    @State private var importing = false
    @State private var uploadTarget: UploadTarget?
    @State private var exporting = false
    @State private var downloaded: TransferFileCopy?
    @State private var errorMessage: String?

    private struct UploadTarget {
        let grant: UUID
        let path: [String]
    }

    init(model: SessionModel) {
        files = model.files
    }

    private var folder: String? { files.access == .off ? nil : files.rootName }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let folder {
                    HStack {
                        Button { load(Array(path.dropLast())) } label: {
                            Label("files.folder.parent", systemImage: "chevron.backward")
                        }
                        .labelStyle(.iconOnly)
                        .disabled(path.isEmpty || activity != nil)
                        Text(verbatim: ([folder] + path).joined(separator: " / "))
                            .lineLimit(1).truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if files.access == .readOnly {
                            Label("files.permission.read.only.title", systemImage: "lock")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Button { load(path) } label: {
                            Label("files.folder.refresh", systemImage: "arrow.clockwise")
                        }
                        .labelStyle(.iconOnly)
                        .disabled(activity != nil)
                    }
                    .padding(12)
                    Divider()
                    if let entries, !entries.isEmpty {
                        List(entries, id: \.name) { entry in
                            Button { select(entry) } label: {
                                HStack {
                                    Image(systemName: entry.isDirectory ? "folder" : "doc")
                                        .foregroundStyle(.tint)
                                    Text(verbatim: entry.name)
                                        .lineLimit(2).truncationMode(.middle)
                                    Spacer()
                                    if !entry.isDirectory {
                                        Text(verbatim: ByteCountFormatter.string(fromByteCount: entry.size, countStyle: .file))
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                    Image(systemName: entry.isDirectory ? "chevron.forward" : "arrow.down.circle")
                                        .foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityHint(entry.isDirectory ? Text("files.folder.open") : Text("files.download.save"))
                        }
                        .disabled(activity != nil)
                    } else if entries != nil {
                        ContentUnavailableView("files.folder.empty", systemImage: "folder")
                    } else {
                        Spacer()
                    }
                } else {
                    ContentUnavailableView("files.folder.unavailable", systemImage: "folder.badge.questionmark",
                                           description: Text("files.transfer.permission.hint"))
                }
                if let activity {
                    Divider()
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(verbatim: activity).lineLimit(1).truncationMode(.middle)
                            ProgressView(value: files.progress).progressViewStyle(.linear)
                        }
                        Button("action.cancel") { cancel() }
                    }
                    .padding(12)
                }
            }
            .navigationTitle("files.transfer.title")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("action.close") { dismiss() }
                }
                if files.access == .readWrite {
                    ToolbarItem(placement: .primaryAction) {
                        Button {
                            guard let grant = files.grant else { return }
                            uploadTarget = UploadTarget(grant: grant, path: path)
                            importing = true
                        } label: {
                            Label("files.upload", systemImage: "square.and.arrow.up")
                        }
                        .disabled(activity != nil)
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 440, idealWidth: 580, minHeight: 320, idealHeight: 440)
        #endif
        .onChange(of: files.grant, initial: true) { _, grant in
            cancel()
            uploadTarget = nil
            importing = false
            path = []
            entries = nil
            if grant != nil, files.access != .off { load([]) }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.data], allowsMultipleSelection: false) { result in
            defer { uploadTarget = nil }
            guard let target = uploadTarget, files.grant == target.grant, target.path == path else { return }
            switch result {
            case .success(let sources):
                if let source = sources.first { upload(source, target: target) }
            case .failure(let error): report(error)
            }
        } onCancellation: {
            uploadTarget = nil
        }
        .fileExporter(isPresented: $exporting, item: downloaded, defaultFilename: downloaded?.url.lastPathComponent) { result in
            downloaded = nil
            if case .failure(let error) = result { report(error) }
        } onCancellation: {
            downloaded = nil
        }
        .alert("files.transfer.title", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("action.close", role: .cancel) {}
        } message: {
            Text(verbatim: errorMessage ?? "")
        }
        .onDisappear { cancel() }
    }

    private func load(_ destination: [String]) {
        run(L("files.folder.loading")) {
            let contents = await Self.sorted(try await files.list(destination))
            try Task.checkCancellation()
            entries = contents
            path = destination
        }
    }

    private nonisolated static func sorted(_ contents: [FileTransferEntry]) async -> [FileTransferEntry] {
        contents.sorted {
            if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    private func select(_ entry: FileTransferEntry) {
        let destination = path + [entry.name]
        if entry.isDirectory {
            load(destination)
            return
        }
        run(L(.filesDownloading(entry.name))) {
            let copy = try TransferFileCopy(name: entry.name)
            try await files.download(destination, to: copy.url)
            try Task.checkCancellation()
            downloaded = copy
            exporting = true
        }
    }

    private func upload(_ source: URL, target: UploadTarget) {
        run(L(.filesUploading(source.lastPathComponent))) {
            let copy = try TransferFileCopy(name: source.lastPathComponent)
            try await copy.importFile(source)
            try Task.checkCancellation()
            guard files.grant == target.grant else { throw CancellationError() }
            try await files.upload(copy.url, to: target.path + [source.lastPathComponent])
            try Task.checkCancellation()
            let contents = await Self.sorted(try await files.list(target.path))
            try Task.checkCancellation()
            entries = contents
        }
    }

    private func run(_ label: String, perform: @escaping @MainActor () async throws -> Void) {
        guard operation == nil else { return }
        activity = label
        operation = Task {
            do { try await perform() }
            catch { if !Task.isCancelled { report(error) } }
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

    private func report(_ error: Error) {
        guard (error as? CocoaError)?.code != .userCancelled, !(error is CancellationError) else { return }
        errorMessage = error.localizedDescription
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
