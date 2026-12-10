import SwiftUI

/// A file or folder line: a type tile, the name, and its size and date underneath.
@MainActor
struct PhoneFileRow: View {
    let entry: FileTransferEntry
    let locale: Locale
    /// Replaces the size and date, such as the path of a shared folder.
    var caption: String? = nil
    @ScaledMetric(relativeTo: .body) private var tile: CGFloat = 38

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: tile * 0.26, style: .continuous)
                    .fill(entry.isDirectory ? JIKAStyle.accentSoft : JIKAStyle.raised)
                FileEntryIcon(entry: entry, size: tile * 0.56)
            }
            .frame(width: tile, height: tile)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: entry.name)
                    .font(.body)
                    .foregroundStyle(JIKAStyle.ink)
                    .lineLimit(2)
                    .truncationMode(.middle)
                if let detail {
                    Text(verbatim: detail)
                        .font(.footnote)
                        .monospacedDigit()
                        .foregroundStyle(JIKAStyle.muted)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
    }

    private var detail: String? {
        if let caption { return caption }
        let parts = [entry.sizeText(locale: locale), entry.modifiedText(locale: locale)].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// The running download or upload, above the home indicator.
@MainActor
struct PhoneTransferBar: View {
    let activity: String
    let fraction: Double?
    let details: String?
    let cancel: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: activity)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(JIKAStyle.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                ProgressView(value: fraction)
                    .progressViewStyle(.linear)
                    .tint(JIKAStyle.accent)
                    .accessibilityHidden(details != nil)
                if let details {
                    Text(verbatim: details)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(JIKAStyle.muted)
                }
            }
            .accessibilityElement(children: .combine)
            Button(action: cancel) {
                Image(systemName: "xmark.circle.fill")
                    .font(.title2)
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(JIKAStyle.muted)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("action.cancel"))
            .accessibilityIdentifier("files.cancel")
        }
        .padding(.leading, 16).padding(.trailing, 6).padding(.vertical, 10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(JIKAStyle.separator)
                .allowsHitTesting(false)
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
    }
}
