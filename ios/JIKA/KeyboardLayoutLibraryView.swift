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
            .listRowBackground(JIKAStyle.surface)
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
            .listRowBackground(JIKAStyle.surface)
            if !files.isEmpty {
                Section("keyboard.library.available") {
                    ForEach(files) { file in
                        Text(verbatim: file.name)
                    }
                    .onDelete { indices in
                        for index in indices { remove(files[index].id) }
                    }
                }
                .listRowBackground(JIKAStyle.surface)
            }
        }
        .phoneGroupedSurface()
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

/// Layout files opened from outside while the app-lock shield is up. Nothing is read or stored
/// until the same visit is unlocked, so someone who cannot unlock cannot queue a change for the owner.
struct KeyboardLayoutOpenRequests {
    static let capacity = 4
    private(set) var held: [URL] = []

    /// Returns false when the queue is full and the file should be discarded instead.
    mutating func hold(_ url: URL) -> Bool {
        guard held.count < Self.capacity else { return false }
        held.append(url)
        return true
    }

    /// Empties the queue and returns its files in arrival order.
    mutating func drain() -> [URL] {
        defer { held.removeAll() }
        return held
    }
}

/// A file opened from Files or from another app is copied into the same local library as an in-app import.
struct KeyboardLayoutDocumentOpening: ViewModifier {
    @ObservedObject var appLock: PhoneAppLock
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var feedback = KeyboardImportFeedback()
    @State private var requests = KeyboardLayoutOpenRequests()

    func body(content: Content) -> some View {
        content
            .onOpenURL { url in
                // Files advertises the final extension (public.json). Only importFile
                // decides whether a document has the full keyboard filename suffix.
                guard url.isFileURL, url.pathExtension.lowercased() == "json" else { return }
                // The shield also covers the moment before a return to the app is checked against the grace period.
                guard appLock.isShielded else {
                    Task { await feedback.read(url, into: .shared) }
                    return
                }
                if !requests.hold(url) { KeyboardLayoutLibrary.shared.discardIncoming(url) }
            }
            // Watching the queue as well covers a shield that dropped before this view saw the held file.
            .onChange(of: !appLock.isShielded && !requests.held.isEmpty) { _, ready in
                guard ready else { return }
                // One task per request, as for a file opened while unlocked, so requests for the same copy share its import.
                for url in requests.drain() {
                    Task { await feedback.read(url, into: .shared) }
                }
            }
            .onChange(of: scenePhase) { _, phase in
                // Leaving without unlocking abandons the files opened during this visit.
                guard phase == .background else { return }
                for url in requests.drain() { KeyboardLayoutLibrary.shared.discardIncoming(url) }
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
        let before = library.revisions
        do {
            let file = try await library.importFile(at: url)
            let replaced = KeyboardLayoutLibrary.isReplacement(before: before, imported: file)
            notice = KeyboardImportNotice(title: replaced ? "keyboard.library.replaced" : "keyboard.library.imported",
                                          message: library.title(for: file))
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
