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
    @Environment(\.locale) private var locale
    @State private var importing = false
    @StateObject private var feedback = KeyboardImportFeedback()

    var body: some View {
        let files = library.files
        List {
            Section("keyboard.library.defaults") {
                KeyboardLayoutDefaultPicker(target: .terminal, library: library)
                KeyboardLayoutDefaultPicker(target: .screen, library: library)
            }
            Section {
                Button { importing = true } label: {
                    Label("keyboard.library.import", systemImage: "square.and.arrow.down")
                }
                .accessibilityIdentifier("keyboard.library.import")
                Link(destination: downloadURL) {
                    HStack {
                        Label("keyboard.library.download", systemImage: "globe")
                        Spacer(minLength: 8)
                        Image(systemName: "arrow.up.forward")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                    .contentShape(Rectangle())
                }
                .tint(.primary)
                .accessibilityIdentifier("keyboard.library.download")
            }
            if !files.isEmpty {
                Section("keyboard.library.available") {
                    ForEach(files) { file in
                        Text(verbatim: file.name)
                    }
                    .onDelete { indices in
                        for index in indices { remove(files[index].id) }
                    }
                }
            }
        }
        .navigationTitle("keyboard.library.title")
        .toolbar { if !files.isEmpty { EditButton() } }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.jikaKeyboardLayout, .json]) { result in
            switch result {
            case .success(let url):
                Task { await feedback.read(url, into: library) }
            case .failure(let error):
                if (error as? CocoaError)?.code != .userCancelled { feedback.notice = .failure(error) }
            }
        }
        .alert(item: $feedback.notice) { $0.alert }
        .keyboardImportFailureSheet($feedback.failure)
    }

    private var downloadURL: URL {
        let japanese = locale.language.languageCode == .japanese
        return URL(string: japanese ? "https://jika.hideden.dev/keyboard/layouts/" : "https://jika.hideden.dev/en/keyboard/layouts/")!
    }

    private func remove(_ id: UUID) {
        do { try library.remove(id) }
        catch { feedback.notice = .failure(error) }
    }
}

/// A file opened from Files or from another app is copied into the same local library as an in-app import.
struct KeyboardLayoutDocumentOpening: ViewModifier {
    @StateObject private var feedback = KeyboardImportFeedback()

    func body(content: Content) -> some View {
        content
            .onOpenURL { url in
                // Files advertises the final extension (public.json). Only importFile
                // decides whether a document has the full keyboard filename suffix.
                guard url.isFileURL, url.pathExtension.lowercased() == "json" else { return }
                Task { await feedback.read(url, into: .shared) }
            }
            .alert(item: $feedback.notice) { $0.alert }
            .keyboardImportFailureSheet($feedback.failure)
    }
}

@MainActor
private final class KeyboardImportFeedback: ObservableObject {
    @Published var notice: KeyboardImportNotice?
    @Published var failure: KeyboardImportFailure?

    func read(_ url: URL, into library: KeyboardLayoutLibrary) async {
        do {
            let file = try await library.importFile(at: url)
            notice = KeyboardImportNotice(title: "keyboard.library.imported", message: library.title(for: file))
        } catch {
            failure = KeyboardImportFailure(fileName: url.lastPathComponent, error: error)
        }
    }
}

private struct KeyboardImportNotice: Identifiable {
    let id = UUID()
    let title: LocalizedStringKey
    let message: String

    static func failure(_ error: Error) -> Self { Self(title: "error.title", message: error.localizedDescription) }

    var alert: Alert {
        Alert(title: Text(title), message: Text(verbatim: message), dismissButton: .default(Text("action.close")))
    }
}
