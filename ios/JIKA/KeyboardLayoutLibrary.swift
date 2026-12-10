import Combine
import CryptoKit
import Darwin
import Foundation
import UniformTypeIdentifiers

extension UTType {
    static let jikaKeyboardLayout = UTType(exportedAs: "dev.hideden.jika.keyboard-layout", conformingTo: .json)
}

enum KeyboardLayoutTarget: String, CaseIterable {
    case terminal, screen

    var builtInTitle: LocalizedStringResource {
        switch self {
        case .terminal: "keyboard.library.builtin.terminal"
        case .screen: "keyboard.library.builtin.screen"
        }
    }
}

struct KeyboardLayoutChoice: Hashable, Identifiable {
    let fileID: UUID
    var id: UUID { fileID }
}

enum KeyboardLayoutError: LocalizedError {
    case filename(String), invalid(String), encoding, limit

    var errorDescription: String? {
        switch self {
        case .filename(let name): return L("keyboard.library.filename") + "\n" + name
        case .invalid(let field): return L("keyboard.library.invalid") + " (\(field))"
        case .encoding: return L("keyboard.library.encoding")
        case .limit: return L("keyboard.library.limit")
        }
    }
}

// JSONSerialization returns immutable Foundation objects. A validated file can cross from the
// import task to the main actor; each subsequent storage update replaces the whole value.
struct KeyboardLayoutFile: Identifiable, @unchecked Sendable {
    static let maximumBytes = 2 * 1024 * 1024
    fileprivate(set) var id: UUID
    let name: String
    let definition: [String: Any]
    fileprivate let importedAt: Date
    let revision: Data

    init(data: Data, id: UUID = UUID(), importedAt: Date = .now) throws {
        guard data.count <= Self.maximumBytes else { throw KeyboardLayoutError.limit }
        guard var json = String(data: data, encoding: .utf8) else { throw KeyboardLayoutError.encoding }
        if json.first == "\u{FEFF}" { json.removeFirst() }
        try KeyboardDefinitionValidator.shared.validate(json)
        guard let root = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
              let name = root["name"] as? String else { throw KeyboardLayoutError.invalid("name") }
        self.definition = root
        self.id = id
        self.name = name
        self.importedAt = importedAt
        self.revision = Data(SHA256.hash(data: data))
    }
}

@MainActor
final class KeyboardLayoutLibrary: ObservableObject {
    static let shared = KeyboardLayoutLibrary()
    @Published private(set) var files: [KeyboardLayoutFile] = []
    @Published private var defaultsByTarget: [String: KeyboardLayoutChoice] = [:]
    private let directory: URL
    private let inbox: URL
    private var inboxImports: [URL: Task<KeyboardLayoutFile, Error>] = [:]
    private let preferences: UserDefaults
    private let defaultsKey = "keyboard.layout.defaults"
    private nonisolated static let filenameSuffix = ".jikakey.json"

    init(directory: URL = URL.applicationSupportDirectory.appendingPathComponent("KeyboardLayouts", isDirectory: true),
         preferences: UserDefaults = .standard,
         inbox: URL = URL.documentsDirectory.appendingPathComponent("Inbox", isDirectory: true)) {
        self.directory = directory
        self.inbox = inbox
        self.preferences = preferences
        // One atomic file per import, so a missing or damaged import cannot invalidate other layouts.
        let urls = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.creationDateKey])) ?? []
        for url in urls where Self.accepts(url) {
            let importedAt = (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            guard let id = UUID(uuidString: String(url.lastPathComponent.dropLast(Self.filenameSuffix.count))),
                  let data = try? Self.readBounded(url),
                  let file = try? KeyboardLayoutFile(data: data, id: id, importedAt: importedAt) else { continue }
            files.append(file)
        }
        files.sort(by: Self.ordered)
        let stored = preferences.dictionary(forKey: defaultsKey) as? [String: String] ?? [:]
        for target in KeyboardLayoutTarget.allCases {
            if let id = stored[target.rawValue].flatMap(UUID.init(uuidString:)) {
                defaultsByTarget[target.rawValue] = choice(fileID: id)
            }
        }
    }

    var choices: [KeyboardLayoutChoice] { files.map { KeyboardLayoutChoice(fileID: $0.id) } }

    func contains(_ choice: KeyboardLayoutChoice) -> Bool { files.contains { $0.id == choice.fileID } }

    func choice(fileID: UUID) -> KeyboardLayoutChoice? {
        let choice = KeyboardLayoutChoice(fileID: fileID)
        return contains(choice) ? choice : nil
    }

    func payload(for choice: KeyboardLayoutChoice) -> [String: Any]? {
        file(for: choice)?.definition
    }

    func title(for choice: KeyboardLayoutChoice) -> String {
        file(for: choice)?.name ?? ""
    }

    func title(for file: KeyboardLayoutFile) -> String { file.name }

    func file(for choice: KeyboardLayoutChoice) -> KeyboardLayoutFile? {
        files.first { $0.id == choice.fileID }
    }

    func defaultChoice(for target: KeyboardLayoutTarget) -> KeyboardLayoutChoice? { defaultsByTarget[target.rawValue] }

    func setDefault(_ choice: KeyboardLayoutChoice?, for target: KeyboardLayoutTarget) {
        guard choice.map(contains) ?? true, choice != defaultsByTarget[target.rawValue] else { return }
        defaultsByTarget[target.rawValue] = choice
        saveDefaults()
    }

    private func saveDefaults() {
        preferences.set(defaultsByTarget.mapValues { $0.fileID.uuidString }, forKey: defaultsKey)
    }

    @discardableResult
    func add(_ data: Data) throws -> KeyboardLayoutFile {
        try store(KeyboardLayoutFile(data: data), data: data)
    }

    private func store(_ imported: KeyboardLayoutFile, data: Data) throws -> KeyboardLayoutFile {
        var file = imported
        let existing = files.firstIndex { $0.name == file.name }
        if let existing {
            if files[existing].revision == file.revision { return files[existing] }
            file.id = files[existing].id
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: fileURL(file.id), options: .atomic)
        if let existing { files[existing] = file }
        else { files = (files + [file]).sorted(by: Self.ordered) }
        return file
    }

    func remove(_ id: UUID) throws {
        guard let index = files.firstIndex(where: { $0.id == id }) else { return }
        do { try FileManager.default.removeItem(at: fileURL(id)) }
        catch CocoaError.fileNoSuchFile { }
        files.remove(at: index)
        defaultsByTarget = defaultsByTarget.filter { $0.value.fileID != id }
        saveDefaults()
    }

    private func fileURL(_ id: UUID) -> URL { directory.appendingPathComponent(id.uuidString + Self.filenameSuffix) }

    private static func ordered(_ lhs: KeyboardLayoutFile, _ rhs: KeyboardLayoutFile) -> Bool {
        let comparison = lhs.name.localizedStandardCompare(rhs.name)
        if comparison != .orderedSame { return comparison == .orderedAscending }
        if lhs.importedAt != rhs.importedAt { return lhs.importedAt < rhs.importedAt }
        return lhs.id.uuidString < rhs.id.uuidString
    }

    nonisolated static func accepts(_ url: URL) -> Bool {
        let name = url.lastPathComponent
        return url.isFileURL && name.count > filenameSuffix.count && name.lowercased().hasSuffix(filenameSuffix)
    }

    /// Revisions by file ID. Take them before an import to tell a replacement from an addition.
    var revisions: [UUID: Data] {
        Dictionary(files.map { ($0.id, $0.revision) }) { first, _ in first }
    }

    /// True when the import changed a layout that was already stored under the same name.
    nonisolated static func isReplacement(before: [UUID: Data], imported: KeyboardLayoutFile) -> Bool {
        before[imported.id].map { $0 != imported.revision } ?? false
    }

    private func isInboxCopy(_ url: URL) -> Bool {
        let parent = url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        return url.isFileURL && parent.path == inbox.resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// Releases the copy iOS placed in the app's Inbox for a file that will not be imported.
    /// A document opened in place belongs to its provider and is left untouched.
    func discardIncoming(_ url: URL) {
        // An import already reading this copy removes it when it finishes.
        guard isInboxCopy(url), inboxImports[url.standardizedFileURL] == nil else { return }
        if unlink(url.path) != 0, errno != ENOENT {
            GuestDiagnostics.record("keyboard.import.inbox-cleanup errno=\(errno)")
        }
    }

    func importFile(at url: URL) async throws -> KeyboardLayoutFile {
        let name = url.lastPathComponent
        if !isInboxCopy(url) {
            guard Self.accepts(url) else { throw KeyboardLayoutError.filename(name) }
            return try await readAndStore(url)
        }
        // Several open requests can refer to one incoming copy. Share its read and cleanup.
        let copy = url.standardizedFileURL
        if let pending = inboxImports[copy] { return try await pending.value }
        let pending = Task {
            defer {
                inboxImports[copy] = nil
                // unlink removes a single directory entry and cannot recursively delete a directory.
                if unlink(url.path) != 0, errno != ENOENT {
                    GuestDiagnostics.record("keyboard.import.inbox-cleanup errno=\(errno)")
                }
            }
            if !Self.accepts(url) {
                // iOS inserts its copy number before the final .json extension.
                guard let suffix = name.range(of: #"\.jikakey-[1-9][0-9]*\.json\z"#, options: [.regularExpression, .caseInsensitive]),
                      suffix.lowerBound != name.startIndex else { throw KeyboardLayoutError.filename(name) }
            }
            return try await readAndStore(url)
        }
        inboxImports[copy] = pending
        return try await pending.value
    }

    private func readAndStore(_ url: URL) async throws -> KeyboardLayoutFile {
        try Task.checkCancellation()
        let (data, file) = try await Task.detached(priority: .userInitiated) {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            // Coordination also materializes documents supplied by iCloud Drive and other File Providers.
            var error: NSError?
            var read: Result<Data, Error>?
            NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &error) { readable in
                read = Result { try Self.readBounded(readable) }
            }
            if let error { throw error }
            guard let read else { throw CocoaError(.fileReadUnknown) }
            let data = try read.get()
            try Task.checkCancellation()
            return (data, try KeyboardLayoutFile(data: data))
        }.value
        try Task.checkCancellation()
        return try store(file, data: data)
    }

    private nonisolated static func readBounded(_ url: URL) throws -> Data {
        let properties = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard properties.isRegularFile == true else { throw CocoaError(.fileReadUnsupportedScheme) }
        let limit = KeyboardLayoutFile.maximumBytes
        guard (properties.fileSize ?? 0) <= limit else { throw KeyboardLayoutError.limit }
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        var data = Data()
        while let bytes = try input.read(upToCount: min(65536, limit + 1 - data.count)), !bytes.isEmpty {
            data.append(bytes)
            guard data.count <= limit else { throw KeyboardLayoutError.limit }
        }
        return data
    }
}
