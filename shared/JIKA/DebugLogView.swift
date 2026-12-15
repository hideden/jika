import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct DebugLogView: View {
    @ObservedObject var store = DebugLogStore.shared
    @State private var document: DebugLogDocument?
    @State private var exporting = false
    @State private var saveError: String?

    var body: some View {
        let entries = store.entries
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                #if os(macOS)
                Text("debug.log.title").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                #endif
                Text("debug.log.retention.hint")
                    .font(.subheadline)
                    .foregroundStyle(JIKAStyle.muted)
                    .fixedSize(horizontal: false, vertical: true)
                Button {
                    document = DebugLogDocument(text: store.exportText())
                    exporting = true
                } label: {
                    Label("debug.log.save", systemImage: "square.and.arrow.down")
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("debugLog.save")
                Label("debug.log.save.warning", systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundStyle(JIKAStyle.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(16)
            Divider()
            if entries.isEmpty {
                ContentUnavailableView("debug.log.empty", systemImage: "list.bullet.rectangle")
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(entries.reversed()) { entry in
                            Text(verbatim: entry.line)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .font(.system(.footnote, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(16)
                }
                .accessibilityIdentifier("debugLog.entries")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .foregroundStyle(JIKAStyle.ink)
        .background(JIKAStyle.canvas)
        #if os(iOS)
        .navigationTitle("debug.log.title")
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .fileExporter(isPresented: $exporting, document: document, contentType: .plainText,
                      defaultFilename: document?.filename) { result in
            document = nil
            if case .failure(let error) = result, (error as? CocoaError)?.code != .userCancelled {
                saveError = error.localizedDescription
            }
        }
        .alert("debug.log.save.failed", isPresented: Binding(
            get: { saveError != nil }, set: { if !$0 { saveError = nil } }
        )) {
            Button("action.close", role: .cancel) {}
        } message: {
            Text(verbatim: saveError ?? "")
        }
    }
}

struct DebugLogDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.plainText]
    let data: Data
    let filename: String

    init(text: String, savedAt date: Date = .now, timeZone: TimeZone = .autoupdatingCurrent) {
        data = Data(text.utf8)
        // Local time like the lines inside, whose header also carries the UTC offset.
        // Finder would show a colon in a file name as a slash.
        let local = date.formatted(Date.ISO8601FormatStyle(timeZone: timeZone).year().month().day()
            .time(includingFractionalSeconds: false))
        filename = "JIKA-debug-\(local.replacingOccurrences(of: ":", with: "-")).txt"
    }

    init(configuration: ReadConfiguration) throws {
        guard let contents = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        data = contents
        filename = configuration.file.preferredFilename ?? "JIKA-debug.txt"
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
