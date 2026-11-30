import AppKit
import SwiftUI

@MainActor
struct MacSharedFolderControls: View {
    @ObservedObject var model: SessionModel
    let peer: String
    @State private var error: String?
    @State private var choosingFolder = false

    private var access: Binding<FileTransferAccess> {
        Binding(get: { model.sharedFolder(for: peer)?.access ?? .off }, set: { level in
            if model.sharedFolder(for: peer) != nil {
                model.changeSharedFolderAccess(level, for: peer)
            } else if level != .off {
                chooseFolder(level, replacing: nil)
            }
        })
    }

    var body: some View {
        let grant = model.sharedFolder(for: peer)
        VStack(alignment: .leading, spacing: 5) {
            MacPermissionPicker(title: L("ファイル共有"),
                                options: [(.off, L("オフ")), (.readOnly, "DL"), (.readWrite, "DL/UL")],
                                selection: access)
            .help("DLはダウンロード、DL/ULはダウンロードとアップロードを許可します。")
            .accessibilityIdentifier("receive.files.permission")
            if let grant {
                Button { chooseFolder(grant.access, replacing: grant) } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "folder")
                        Text(verbatim: grant.name).lineLimit(1).truncationMode(.middle)
                        Image(systemName: "chevron.down").imageScale(.small)
                    }
                    .font(.caption)
                    .foregroundStyle(JIKAStyle.accentText)
                }
                .buttonStyle(.plain)
                .help("共有フォルダを変更")
                .accessibilityLabel(L("共有フォルダを変更") + " " + grant.name)
                .accessibilityIdentifier("receive.files.folder")
            } else {
                Label("フォルダ未選択", systemImage: "folder")
                    .font(.caption).foregroundStyle(JIKAStyle.muted)
            }
        }
        .frame(width: MacServicePicker.width, alignment: .leading)
        .disabled(choosingFolder)
        .alert("共有フォルダを設定できません", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK") { error = nil }
        } message: { Text(verbatim: error ?? "") }
    }

    private func chooseFolder(_ access: FileTransferAccess, replacing previous: MacSharedFolderGrant?) {
        guard !choosingFolder else { return }
        choosingFolder = true
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = L("このフォルダを共有")
        panel.message = access == .readWrite
            ? L("この端末にダウンロードとアップロードを許可するフォルダを選んでください。")
            : L("この端末にダウンロードを許可するフォルダを選んでください。")
        panel.begin { result in
            choosingFolder = false
            guard result == .OK, let url = panel.url, model.sharedFolder(for: peer) == previous else { return }
            do { try model.setSharedFolder(url, access: access, for: peer) }
            catch { self.error = error.localizedDescription }
        }
    }
}
