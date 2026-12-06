import SwiftUI

struct KeyboardLayoutDefaultPicker: View {
    let target: KeyboardLayoutTarget
    @ObservedObject var library = KeyboardLayoutLibrary.shared

    var body: some View {
        let selected = Binding<KeyboardLayoutChoice?>(
            get: { library.defaultChoice(for: target) },
            set: { library.setDefault($0, for: target) }
        )
        Picker(selection: selected) {
            Text(target.builtInTitle).tag(Optional<KeyboardLayoutChoice>.none)
            ForEach(library.choices) { choice in
                Text(verbatim: library.title(for: choice)).tag(Optional(choice))
            }
        } label: {
            Text(target.title)
        }
        .accessibilityIdentifier("keyboard.library.default." + target.rawValue)
    }
}

private extension KeyboardLayoutTarget {
    var title: LocalizedStringKey {
        switch self {
        case .terminal: "keyboard.library.terminal"
        case .screen: "keyboard.library.screen"
        }
    }
}

struct KeyboardLayoutLibraryView: View {
    @ObservedObject var library = KeyboardLayoutLibrary.shared
    @State private var importing = false
    @State private var notice: KeyboardImportNotice?

    var body: some View {
        List {
            Section {
                Button { importing = true } label: {
                    Label("keyboard.library.import", systemImage: "square.and.arrow.down")
                }
                .accessibilityIdentifier("keyboard.library.import")
            }
            Section("keyboard.library.files") {
                if library.files.isEmpty {
                    Text("keyboard.library.empty").foregroundStyle(.secondary)
                }
                ForEach(library.files) { file in
                    Text(verbatim: library.title(for: file))
                }
                .onDelete { indices in
                    let ids = indices.map { library.files[$0].id }
                    do { for id in ids { try library.remove(id) } }
                    catch { notice = .failure(error) }
                }
            }
            Section("keyboard.library.defaults") {
                KeyboardLayoutDefaultPicker(target: .terminal, library: library)
                KeyboardLayoutDefaultPicker(target: .screen, library: library)
            }
        }
        .navigationTitle("keyboard.library.title")
        .toolbar { if !library.files.isEmpty { EditButton() } }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.jikaKeyboardLayout, .json]) { result in
            switch result {
            case .success(let url):
                Task { notice = await KeyboardImportNotice.read(url, into: library) }
            case .failure(let error):
                if (error as? CocoaError)?.code != .userCancelled { notice = .failure(error) }
            }
        }
        .alert(item: $notice) { $0.alert }
    }
}

/// A file opened from Files or from another app is copied into the same local library as an in-app import.
struct KeyboardLayoutDocumentOpening: ViewModifier {
    @State private var notice: KeyboardImportNotice?

    func body(content: Content) -> some View {
        content
            .onOpenURL { url in
                // Files advertises the final extension (public.json). Only importFile
                // decides whether a document has the full keyboard filename suffix.
                guard url.isFileURL, url.pathExtension.lowercased() == "json" else { return }
                Task { notice = await KeyboardImportNotice.read(url, into: .shared) }
            }
            .alert(item: $notice) { $0.alert }
    }
}

private struct KeyboardImportNotice: Identifiable {
    let id = UUID()
    let title: LocalizedStringKey
    let message: String

    @MainActor static func read(_ url: URL, into library: KeyboardLayoutLibrary) async -> Self {
        do {
            let file = try await library.importFile(at: url)
            return Self(title: "keyboard.library.imported", message: library.title(for: file))
        } catch { return .failure(error) }
    }

    static func failure(_ error: Error) -> Self { Self(title: "error.title", message: error.localizedDescription) }

    var alert: Alert {
        Alert(title: Text(title), message: Text(verbatim: message), dismissButton: .default(Text("action.close")))
    }
}
