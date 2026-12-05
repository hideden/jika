import AppKit
import SwiftUI

@MainActor
struct MacSharedFolderControls: View {
    @ObservedObject var model: SessionModel
    let peer: String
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
        VStack(alignment: .leading, spacing: 5) {
            MacPermissionPicker(title: L("files.sharing.title"),
                                options: [(.off, L("setting.off")), (.readOnly, "DL"), (.readWrite, "DL/UL")],
                                selection: access)
            .help("files.transfer.access.hint")
            .accessibilityIdentifier("receive.files.permission")
            if let first = folders.first {
                folderMenu(folders, access: first.access)
            } else {
                Label("files.folder.unselected", systemImage: "folder")
                    .font(.caption).foregroundStyle(JIKAStyle.muted)
            }
        }
        .frame(width: MacServicePicker.width, alignment: .leading)
        .disabled(choosingFolder)
        .alert("files.folder.set.failed", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK") { error = nil }
        } message: { Text(verbatim: error ?? "") }
    }

    private func folderMenu(_ folders: [MacSharedFolderGrant], access: FileTransferAccess) -> some View {
        let title = folders.count == 1 ? folders[0].name : L("files.folder.shared")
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
                        Text(verbatim: folder.selectedPath ?? folder.name)
                    } icon: {
                        Image(systemName: "folder")
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "folder")
                Text(verbatim: title).lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.down").imageScale(.small)
            }
            .font(.caption)
            .foregroundStyle(JIKAStyle.accentText)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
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
