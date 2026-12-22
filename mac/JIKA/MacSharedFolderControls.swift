import AppKit
import SwiftUI

@MainActor
struct MacSharedFolderControls: View {
    @ObservedObject var model: SessionModel
    let peer: String
    @Environment(\.isPermissionCard) private var inCard
    @State private var error: String?
    @State private var choosingFolder = false

    private var access: Binding<FileTransferAccess> {
        Binding(get: { model.sharedFolders(for: peer).first?.access ?? .off }, set: { level in
            let folders = model.sharedFolders(for: peer)
            if level == .off || !folders.isEmpty {
                model.changeSharedFolderAccess(level, for: peer)
            } else {
                chooseFolders(level, from: folders)
            }
        })
    }

    var body: some View {
        let folders = model.sharedFolders(for: peer)
        let picker = MacPermissionPicker(title: L("files.sharing.title"),
                                         options: [(.off, L("setting.off")), (.readOnly, L("files.access.read")),
                                                   (.readWrite, L("files.access.read.write"))],
                                         selection: access)
            .help(levelNote(folders.first?.access))
            .accessibilityHint(Text(levelNote(folders.first?.access)))
            .accessibilityIdentifier("receive.files.permission")
        let summary = folderSummary(folders)
        Group {
            if inCard {
                let title = MacPermissionCardTitle(title: "files.sharing.title", icon: "folder")
                ViewThatFits(in: .horizontal) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 0) {
                            title
                            Spacer(minLength: 8)
                            summary.fixedSize()
                        }
                        picker
                    }
                    // A long path can use its own line without moving the picker below its neighbor.
                    VStack(alignment: .leading, spacing: 10) {
                        title
                        picker
                        summary
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 5) {
                    picker
                    summary
                }
                .frame(width: MacServicePicker.width, alignment: .leading)
            }
        }
        .disabled(choosingFolder)
        .alert("files.folder.set.failed", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK") { error = nil }
        } message: { Text(verbatim: error ?? "") }
    }

    @ViewBuilder private func folderSummary(_ folders: [MacSharedFolderGrant]) -> some View {
        if let first = folders.first {
            folderMenu(folders, access: first.access)
        } else if inCard {
            Text("files.folder.unselected").font(.caption).foregroundStyle(JIKAStyle.muted)
        } else {
            Label("files.folder.unselected", systemImage: "folder")
                .font(.caption).foregroundStyle(JIKAStyle.muted)
        }
    }

    private func levelNote(_ access: FileTransferAccess?) -> LocalizedStringKey {
        switch access {
        case .readWrite: "files.level.read.write.hint"
        case .readOnly: "files.level.read.hint"
        default: "files.transfer.access.hint"
        }
    }

    private func folderMenu(_ folders: [MacSharedFolderGrant], access: FileTransferAccess) -> some View {
        let title = folders.count == 1 ? folders[0].displayPath : L("files.folder.shared")
        let label = folders.count == 1 ? MacSharedFolderGrant.lastComponents(of: title) : title
        return Menu {
            Button { chooseFolders(access, from: folders) } label: {
                Label("files.folder.add", systemImage: "plus")
            }
            Divider()
            ForEach(folders.indices, id: \.self) { index in
                let folder = folders[index]
                Menu {
                    Button("files.folder.change") { chooseFolders(access, from: folders, replacing: index) }
                    Button("files.folder.remove", role: .destructive) {
                        var remaining = folders
                        remaining.remove(at: index)
                        updateFolders(remaining, replacing: folders)
                    }
                } label: {
                    Label {
                        Text(verbatim: folder.displayPath)
                    } icon: {
                        Image(systemName: "folder")
                    }
                }
            }
        } label: {
            if inCard {
                Text(verbatim: label).lineLimit(1).truncationMode(.middle)
            } else {
                HStack(spacing: 4) {
                    Image(systemName: "folder")
                    Text(verbatim: label).lineLimit(1)
                    Image(systemName: "chevron.down").imageScale(.small)
                }
                .font(.caption)
                .foregroundStyle(JIKAStyle.accentText)
            }
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(inCard ? .visible : .hidden)
        .help(title)
        .accessibilityLabel(title)
        .accessibilityIdentifier("receive.files.folder")
    }

    private func chooseFolders(_ access: FileTransferAccess, from folders: [MacSharedFolderGrant], replacing index: Int? = nil) {
        guard !choosingFolder else { return }
        choosingFolder = true
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = index == nil
        panel.prompt = L("files.folder.share")
        panel.message = access == .readWrite
            ? L("files.folder.choose.read.write")
            : L("files.folder.choose.read.only")
        panel.begin { result in
            choosingFolder = false
            guard result == .OK, !panel.urls.isEmpty else { return }
            do {
                let selected = try panel.urls.map { try MacSharedFolderGrant(url: $0, access: access) }
                var updated = folders
                if let index { updated.replaceSubrange(index...index, with: selected) }
                else { updated.append(contentsOf: selected) }
                updateFolders(updated, replacing: folders)
            } catch { self.error = error.localizedDescription }
        }
    }

    private func updateFolders(_ folders: [MacSharedFolderGrant], replacing previous: [MacSharedFolderGrant]) {
        do { try model.setSharedFolders(folders, for: peer, replacing: previous) }
        catch { self.error = error.localizedDescription }
    }
}

extension MacSharedFolderGrant {
    /// `~/Documents/Shared` instead of only `Shared`, so folders with the same name can be told apart.
    var displayPath: String {
        guard let selectedPath else { return name }
        return Self.abbreviatingHome(in: selectedPath)
    }

    /// `…/Work/Shared` for a path more than three folders deep; the full path stays in the tooltip and the menu.
    static func lastComponents(of path: String, keeping count: Int = 2) -> String {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        let depth = parts.count - (parts.first == "~" ? 1 : 0)
        guard depth > count + 1 else { return path }
        let short = "…/" + parts.suffix(count).joined(separator: "/")
        // A long parent name would push the folder itself out of the menu button.
        return short.count <= 28 || count == 1 ? short : lastComponents(of: path, keeping: 1)
    }

    static func abbreviatingHome(
        in path: String, home: String = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath().path
    ) -> String {
        if path == home { return "~" }
        guard home.count > 1, path.hasPrefix(home + "/") else { return path }
        return "~" + String(path.dropFirst(home.count))
    }
}
