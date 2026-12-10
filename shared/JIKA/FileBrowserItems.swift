import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// A folder inside one shared root. The root itself has an empty path.
struct SharedFolderKey: Hashable {
    let grant: UUID
    let path: [String]

    func child(_ name: String) -> SharedFolderKey { SharedFolderKey(grant: grant, path: path + [name]) }
    var parent: SharedFolderKey? { path.isEmpty ? nil : SharedFolderKey(grant: grant, path: Array(path.dropLast())) }

    func contains(_ other: SharedFolderKey) -> Bool {
        other.grant == grant && other.path.count > path.count && Array(other.path.prefix(path.count)) == path
    }
}

/// Folders always come first, as in the original list. Dates and sizes put the newest and largest first.
enum FileBrowserSort: String, CaseIterable, Identifiable {
    case name, modified, size

    var id: Self { self }

    var title: LocalizedStringKey {
        switch self {
        case .name: "files.column.name"
        case .modified: "files.column.modified"
        case .size: "files.column.size"
        }
    }

    func sorted(_ entries: [FileTransferEntry]) -> [FileTransferEntry] {
        entries.sorted { a, b in
            if a.isDirectory != b.isDirectory { return a.isDirectory }
            switch self {
            case .name: break
            case .modified:
                let left = a.modified ?? .distantPast, right = b.modified ?? .distantPast
                if left != right { return left > right }
            case .size:
                if a.size != b.size { return a.size > b.size }
            }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }
}

extension FileTransferEntry {
    static let maximumPreviewBytes: Int64 = 32 * 1024 * 1024

    var contentType: UTType? {
        isDirectory ? .folder : UTType(filenameExtension: (name as NSString).pathExtension)
    }

    /// Quick Look opens images and PDFs that are small enough to download first.
    var canPreview: Bool {
        guard !isDirectory, size <= Self.maximumPreviewBytes, let type = contentType else { return false }
        return type.conforms(to: .image) || type.conforms(to: .pdf)
    }

    var symbolName: String {
        if isDirectory { return "folder.fill" }
        let lowered = name.lowercased()
        if lowered.hasSuffix(".jikakey.json") { return "keyboard" }
        guard let type = contentType else { return "doc" }
        if type.conforms(to: .image) { return "photo" }
        if type.conforms(to: .pdf) { return "doc.richtext" }
        if type.conforms(to: .movie) || type.conforms(to: .video) { return "film" }
        if type.conforms(to: .audio) { return "waveform" }
        if type.conforms(to: .archive) || type.conforms(to: .zip) || type.conforms(to: .diskImage) { return "doc.zipper" }
        if type.conforms(to: .sourceCode) || type.conforms(to: .json) || type.conforms(to: .html) ||
            type.conforms(to: .xml) || type.conforms(to: .script) || type.conforms(to: .propertyList) {
            return "chevron.left.forwardslash.chevron.right"
        }
        if type.conforms(to: .text) { return "doc.plaintext" }
        return "doc"
    }

    var kindDescription: String {
        if isDirectory { return L("files.kind.folder") }
        return contentType?.localizedDescription ?? L("files.kind.document")
    }

    func sizeText(locale: Locale) -> String? {
        isDirectory ? nil : size.formatted(ByteCountFormatStyle(style: .file, spellsOutZero: false, locale: locale))
    }

    /// "Today 14:22", "Yesterday 9:05" or a date and time, as Finder and Files write them.
    func modifiedText(locale: Locale) -> String? {
        guard let modified else { return nil }
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        formatter.doesRelativeDateFormatting = true
        return formatter.string(from: modified)
    }
}

/// The type icon shown beside each name.
struct FileEntryIcon: View {
    let entry: FileTransferEntry
    var size: CGFloat = 16

    var body: some View {
        Image(systemName: entry.symbolName)
            .symbolRenderingMode(.hierarchical)
            .font(.system(size: size * 0.82, weight: .regular))
            .foregroundStyle(entry.isDirectory ? JIKAStyle.accentText : JIKAStyle.muted)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}
