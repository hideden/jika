import SwiftUI

/// List opens one folder at a time. Outline expands folders in place, like an accordion.
enum MacFileBrowserLayout: String, CaseIterable {
    case list, outline

    var title: LocalizedStringKey {
        switch self {
        case .list: "files.view.list"
        case .outline: "files.view.outline"
        }
    }

    var icon: String {
        switch self {
        case .list: "list.bullet"
        case .outline: "list.bullet.indent"
        }
    }
}

/// One line of the table. In the outline its depth sets the indent.
struct FileBrowserRow: Identifiable, Hashable {
    let folder: SharedFolderKey
    let entry: FileTransferEntry
    let depth: Int

    var id: [String] { folder.path + [entry.name] }
    var key: SharedFolderKey { folder.child(entry.name) }
    var name: String { entry.name }
    var modified: Date { entry.modified ?? .distantPast }
    var size: Int64 { entry.isDirectory ? -1 : entry.size }
    var kind: String { entry.kindDescription }
}

extension Array where Element == FileBrowserRow {
    /// Folders stay above files whichever column sorts the table.
    func foldersFirst(sortedBy order: [KeyPathComparator<FileBrowserRow>]) -> [FileBrowserRow] {
        sorted { a, b in
            if a.entry.isDirectory != b.entry.isDirectory { return a.entry.isDirectory }
            for comparator in order {
                let result = comparator.compare(a, b)
                if result != .orderedSame { return result == .orderedAscending }
            }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }
}

@MainActor
struct MacFileBrowserHeader: View {
    /// Nil while the shared folders themselves are listed.
    let rootName: String?
    let path: [String]
    let canGoUp: Bool
    let busy: Bool
    let readOnly: Bool
    @Binding var layout: MacFileBrowserLayout
    let goUp: () -> Void
    let navigate: (Int) -> Void
    let refresh: (() -> Void)?
    let upload: (() -> Void)?

    var body: some View {
        HStack(spacing: 6) {
            macBrowserIconButton("files.folder.parent", "chevron.backward", id: "files.parent", action: goUp)
                .disabled(!canGoUp || busy)
            location
            Spacer(minLength: 8)
            if readOnly {
                Label("files.permission.read.only.title", systemImage: "lock.fill")
                    .font(.caption)
                    .foregroundStyle(JIKAStyle.muted)
                    .fixedSize()
                    .accessibilityIdentifier("files.readOnly")
            }
            if rootName != nil {
                layoutPicker
                Divider().frame(height: 16)
            }
            if let refresh {
                macBrowserIconButton("files.folder.refresh", "arrow.clockwise", id: "files.refresh", action: refresh)
                    .disabled(busy)
            }
            if let upload {
                Button(action: upload) {
                    Label("files.upload", systemImage: "arrow.up.doc")
                        .padding(.horizontal, 2)
                }
                .controlSize(.small)
                .fixedSize()
                .disabled(busy)
                .help(Text("files.upload.help"))
                .accessibilityIdentifier("files.upload")
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 36)
        .background(JIKAStyle.canvas)
        .overlay(alignment: .bottom) { Divider().allowsHitTesting(false) }
    }

    private var layoutPicker: some View {
        HStack(spacing: 1) {
            ForEach(MacFileBrowserLayout.allCases, id: \.self) { option in
                Button { layout = option } label: {
                    Image(systemName: option.icon)
                        .frame(width: 28, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .foregroundStyle(layout == option ? JIKAStyle.accentText : JIKAStyle.muted)
                .background(layout == option ? JIKAStyle.accentSoft : Color.clear,
                            in: RoundedRectangle(cornerRadius: JIKAStyle.smallRadius))
                .help(Text(option.title))
                .accessibilityLabel(Text(option.title))
                .accessibilityAddTraits(layout == option ? .isSelected : [])
                .accessibilityIdentifier("files.layout." + option.rawValue)
            }
        }
        .padding(2)
        .background(JIKAStyle.raised, in: RoundedRectangle(cornerRadius: JIKAStyle.insetRadius))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("files.view"))
    }

    @ViewBuilder
    private var location: some View {
        if let rootName {
            let components = [rootName] + path
            let ancestors = components.indices.dropLast()
            let current = Text(verbatim: components.last ?? rootName)
                .fontWeight(.semibold)
                .foregroundStyle(JIKAStyle.ink)
                .lineLimit(1)
                .truncationMode(.middle)
            let separator = Image(systemName: "chevron.forward")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(JIKAStyle.tertiary)
                .accessibilityHidden(true)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 5) {
                    ForEach(ancestors, id: \.self) { depth in
                        crumb(components[depth], depth: depth)
                        separator
                    }
                    current
                }
                .fixedSize(horizontal: true, vertical: false)

                HStack(spacing: 5) {
                    if !ancestors.isEmpty {
                        Menu {
                            ForEach(ancestors.reversed(), id: \.self) { depth in
                                Button { navigate(depth) } label: { Text(verbatim: components[depth]) }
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
            .disabled(busy)
        } else {
            Text("files.folder.shared")
                .fontWeight(.semibold)
                .foregroundStyle(JIKAStyle.ink)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func crumb(_ name: String, depth: Int) -> some View {
        Button { navigate(depth) } label: {
            HStack(spacing: 4) {
                if depth == 0 {
                    Image(systemName: "folder.fill").font(.caption).foregroundStyle(JIKAStyle.accentText)
                }
                Text(verbatim: name).lineLimit(1)
            }
        }
        .buttonStyle(.borderless)
        .foregroundStyle(JIKAStyle.muted)
    }
}

@MainActor
struct MacFileTable: View {
    let rows: [FileBrowserRow]
    let layout: MacFileBrowserLayout
    let expanded: Set<SharedFolderKey>
    let loadingFolder: SharedFolderKey?
    @Binding var selection: FileBrowserRow.ID?
    @Binding var sortOrder: [KeyPathComparator<FileBrowserRow>]
    let locale: Locale
    let activate: (FileBrowserRow) -> Void
    let toggle: (FileBrowserRow) -> Void
    let openFolder: (FileBrowserRow) -> Void
    let preview: (FileBrowserRow) -> Void
    let download: (FileBrowserRow) -> Void

    var body: some View {
        ScrollViewReader { proxy in
            Table(rows, selection: $selection, sortOrder: $sortOrder) {
                TableColumn("files.column.name", value: \.name, comparator: .localizedStandard) { row in
                    nameCell(row)
                }
                .width(min: 160, ideal: 300)
                TableColumn("files.column.modified", value: \.modified) { row in
                    Text(verbatim: row.entry.modifiedText(locale: locale) ?? "—")
                        .foregroundStyle(JIKAStyle.muted)
                        .lineLimit(1)
                }
                .width(min: 100, ideal: 150)
                TableColumn("files.column.size", value: \.size) { row in
                    Text(verbatim: row.entry.sizeText(locale: locale) ?? "—")
                        .monospacedDigit()
                        .foregroundStyle(JIKAStyle.muted)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
                .width(min: 56, ideal: 76)
                TableColumn("files.column.kind", value: \.kind, comparator: .localizedStandard) { row in
                    Text(verbatim: row.kind)
                        .foregroundStyle(JIKAStyle.muted)
                        .lineLimit(1)
                }
                .width(min: 70, ideal: 120)
                TableColumn(Text(verbatim: "")) { row in
                    if !row.entry.isDirectory {
                        Button { download(row) } label: {
                            Image(systemName: "arrow.down.circle")
                                .foregroundStyle(JIKAStyle.accentText)
                                .frame(width: 20, height: 18)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .help(Text("files.download.save"))
                        .accessibilityLabel(Text("files.download.save"))
                    }
                }
                .width(24)
            }
            .contextMenu(forSelectionType: FileBrowserRow.ID.self) { ids in
                if let row = row(ids) { menu(for: row) }
            } primaryAction: { ids in
                if let row = row(ids) { activate(row) }
            }
            .onKeyPress(.space) {
                guard let row = row([selection].compactMap { $0 }), row.entry.canPreview else { return .ignored }
                preview(row)
                return .handled
            }
            .onKeyPress(.rightArrow) {
                guard layout == .outline, let row = row([selection].compactMap { $0 }), row.entry.isDirectory,
                      !expanded.contains(row.key) else { return .ignored }
                toggle(row)
                return .handled
            }
            .onKeyPress(.leftArrow) {
                guard layout == .outline, let row = row([selection].compactMap { $0 }), row.entry.isDirectory,
                      expanded.contains(row.key) else { return .ignored }
                toggle(row)
                return .handled
            }
            .onChange(of: selection, initial: true) { _, id in
                if let id { proxy.scrollTo(id) }
            }
        }
    }

    private func row(_ ids: some Collection<FileBrowserRow.ID>) -> FileBrowserRow? {
        guard ids.count == 1, let id = ids.first else { return nil }
        return rows.first { $0.id == id }
    }

    @ViewBuilder
    private func menu(for row: FileBrowserRow) -> some View {
        if row.entry.isDirectory {
            Button("files.folder.open") { openFolder(row) }
            if layout == .outline {
                Button(expanded.contains(row.key) ? "files.folder.collapse" : "files.folder.expand") { toggle(row) }
            }
        } else {
            if row.entry.canPreview {
                Button("files.preview.open") { preview(row) }
            }
            Button("files.download.save") { download(row) }
        }
    }

    private func nameCell(_ row: FileBrowserRow) -> some View {
        let loading = loadingFolder == row.key
        return HStack(spacing: 5) {
            if layout == .outline {
                Group {
                    if row.entry.isDirectory {
                        if loading {
                            ProgressView().controlSize(.mini).frame(width: 14, height: 14)
                        } else {
                            Button { toggle(row) } label: {
                                Image(systemName: "chevron.forward")
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(JIKAStyle.muted)
                                    .rotationEffect(.degrees(expanded.contains(row.key) ? 90 : 0))
                                    .frame(width: 14, height: 14)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(Text(expanded.contains(row.key) ? "files.folder.collapse" : "files.folder.expand"))
                        }
                    } else {
                        Color.clear.frame(width: 14, height: 1)
                    }
                }
                .padding(.leading, CGFloat(row.depth) * 16)
            }
            if loading && layout == .list {
                ProgressView().controlSize(.mini).frame(width: 16, height: 16)
            } else {
                FileEntryIcon(entry: row.entry, size: 16)
            }
            Text(verbatim: row.name)
                .foregroundStyle(JIKAStyle.ink)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }
}

/// Transfer progress, or what a drop does here.
@MainActor
struct MacFileStatusBar: View {
    let activity: String?
    let fraction: Double?
    let details: String?
    let dropHint: Bool
    let cancel: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            if let activity {
                ProgressView(value: fraction)
                    .progressViewStyle(.linear)
                    .tint(JIKAStyle.accent)
                    .frame(width: 140)
                    .accessibilityHidden(true)
                Text(verbatim: activity)
                    .foregroundStyle(JIKAStyle.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let details {
                    Text(verbatim: details).monospacedDigit().lineLimit(1)
                }
                Spacer(minLength: 8)
                Button("action.cancel", action: cancel)
                    .controlSize(.small)
                    .accessibilityIdentifier("files.cancel")
            } else if dropHint {
                Image(systemName: "arrow.down.doc").accessibilityHidden(true)
                Text("files.drop.hint").lineLimit(1)
                Spacer(minLength: 0)
            }
        }
        .font(.caption)
        .foregroundStyle(JIKAStyle.muted)
        .padding(.horizontal, 12)
        .frame(height: activity == nil ? 26 : 34)
        .frame(maxWidth: .infinity)
        .background(JIKAStyle.canvas)
        .overlay(alignment: .top) { Divider().allowsHitTesting(false) }
        .accessibilityElement(children: .combine)
    }
}
