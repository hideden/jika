import AppKit
import CoreServices
import Darwin
import UniformTypeIdentifiers

/// Only file contents and a single display name cross the wire. Source URLs stay on the copying Mac.
enum ScreenClipboardItem: Codable, Sendable {
    struct Representation: Codable, Sendable {
        let type: String
        let data: Data
    }
    case object([Representation])
    case file(name: String, data: Data)
}

// Receive-only mirrors of the wire format above. A binary plist can reference one object from many
// slots, so list lengths and total bytes are bounded while decoding instead of afterwards.
private final class ReceivedClipboardBudget: @unchecked Sendable {
    static let key = CodingUserInfoKey(rawValue: "dev.hideden.jika.screen-clipboard.budget")!
    var bytes = ScreenClipboardContents.maxBytes
}

private struct ReceivedClipboardData: Decodable {
    let value: Data

    init(from decoder: Decoder) throws {
        value = try decoder.singleValueContainer().decode(Data.self)
        guard let budget = decoder.userInfo[ReceivedClipboardBudget.key] as? ReceivedClipboardBudget,
              value.count <= budget.bytes else { throw ScreenClipboardFailure.tooLarge }
        budget.bytes -= value.count
    }
}

private struct ReceivedClipboardList<Element: Decodable>: Decodable {
    let values: [Element]

    init(from decoder: Decoder) throws {
        var list = try decoder.unkeyedContainer()
        guard (1...64).contains(list.count ?? 1) else { throw ScreenClipboardFailure.unsupported }
        var values: [Element] = []
        while !list.isAtEnd {
            guard values.count < 64 else { throw ScreenClipboardFailure.unsupported }
            values.append(try list.decode(Element.self))
        }
        self.values = values
    }
}

// Opening a dictionary costs time in proportion to its width, and one dictionary can be referenced from
// every slot of the lists. Any string is a key here, so every distinct name is counted and a wide one ends the decode.
private struct ReceivedClipboardKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }

    init(_ name: String) { stringValue = name }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }

    static func fields(of decoder: Decoder) throws -> KeyedDecodingContainer<Self> {
        try narrow(decoder.container(keyedBy: Self.self))
    }

    static func narrow(_ fields: KeyedDecodingContainer<Self>) throws -> KeyedDecodingContainer<Self> {
        // The sender writes at most two fields; the rest is room for later versions. A name is read again on
        // every reference to its dictionary, so a long one ends the decode as well.
        let names = fields.allKeys
        guard names.count <= 8, names.allSatisfy({ $0.stringValue.utf8.count <= 64 }) else { throw ScreenClipboardFailure.unsupported }
        return fields
    }
}

private struct ReceivedClipboardRepresentation: Decodable {
    let type: String
    let data: ReceivedClipboardData

    init(from decoder: Decoder) throws {
        let fields = try ReceivedClipboardKey.fields(of: decoder)
        type = try fields.decode(String.self, forKey: .init("type"))
        // Each slot keeps its own copy of the text. prepare() refuses a longer type anyway.
        guard type.utf8.count <= 255 else { throw ScreenClipboardFailure.unsupported }
        data = try fields.decode(ReceivedClipboardData.self, forKey: .init("data"))
    }
}

private enum ReceivedClipboardItem: Decodable {
    case object(ReceivedClipboardList<ReceivedClipboardRepresentation>)
    case file(name: String, data: ReceivedClipboardData)

    // The sender's synthesized form: {"object": {"_0": [...]}} or {"file": {"name": ..., "data": ...}}.
    init(from decoder: Decoder) throws {
        let cases = try ReceivedClipboardKey.fields(of: decoder)
        let object = ReceivedClipboardKey("object"), file = ReceivedClipboardKey("file")
        guard cases.contains(object) != cases.contains(file) else { throw ScreenClipboardFailure.unsupported }
        if cases.contains(object) {
            let fields = try ReceivedClipboardKey.narrow(cases.nestedContainer(keyedBy: ReceivedClipboardKey.self, forKey: object))
            self = .object(try fields.decode(ReceivedClipboardList<ReceivedClipboardRepresentation>.self, forKey: .init("_0")))
        } else {
            let fields = try ReceivedClipboardKey.narrow(cases.nestedContainer(keyedBy: ReceivedClipboardKey.self, forKey: file))
            let name = try fields.decode(String.self, forKey: .init("name"))
            guard name.utf8.count <= 255 else { throw ScreenClipboardFailure.unsupported }
            self = .file(name: name, data: try fields.decode(ReceivedClipboardData.self, forKey: .init("data")))
        }
    }

    var item: ScreenClipboardItem {
        switch self {
        case .object(let list): .object(list.values.map { .init(type: $0.type, data: $0.data.value) })
        case let .file(name, data): .file(name: name, data: data.value)
        }
    }
}

enum ScreenClipboardFailure: String, Error {
    case unsupported, tooLarge, transfer

    var message: String {
        switch self {
        case .unsupported: L("screen.clipboard.unsupported")
        case .tooLarge: L("screen.clipboard.too.large")
        case .transfer: L("screen.clipboard.failed")
        }
    }
}

enum ScreenClipboardContents {
    static let maxBytes = 32 * 1024 * 1024
    static let maxWireBytes = maxBytes + 1024 * 1024
    /// Received files wait here to be pasted. Not in the item replacement folder: macOS lets only the app that
    /// created a file there open it, so other apps given the pasted file could not read it.
    static var stagingRoot: URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "JIKA", isDirectory: true)
            .appendingPathComponent("Clipboard", isDirectory: true)
    }
    static let marker = NSPasteboard.PasteboardType("dev.hideden.jika.screen-clipboard")
    private static let appKitObjectTypes: Set<NSPasteboard.PasteboardType> = [.color, .font, .ruler, .sound, .multipleTextSelection]
    private static let ignoredTypes: Set<String> = [
        marker.rawValue, "org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType",
        "org.nspasteboard.AutoGeneratedType"
    ]

    enum Source: Sendable {
        case object([ScreenClipboardItem.Representation])
        case file(URL)
    }

    // Preserve portable representations and opaque application object formats. Never publish file references,
    // pasteboard ownership metadata, or file promises supplied by the other Mac.
    static func portable(_ name: String) -> Bool {
        guard name.utf8.count <= 255, !ignoredTypes.contains(name),
              name.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) ||
                  (48...57).contains($0) || $0 == 45 || $0 == 46 }) else { return false }
        if appKitObjectTypes.contains(.init(name)) { return true }
        let lower = name.lowercased()
        guard !["file", "promise", "bookmark", "alias", "pasteboard.source", "sandbox", "node-id"].contains(where: lower.contains),
              !lower.hasPrefix("org.nspasteboard."), !lower.hasPrefix("com.apple.pasteboard.") else { return false }
        if let type = UTType(name), type.conforms(to: .image) || type.conforms(to: .text) ||
            type.conforms(to: .pdf) || type == .flatRTFD || type == .rtfd || type == .url { return true }
        // Private editor formats often have no registered UTType (e.g. drawing and slide objects).
        if lower.hasPrefix("com.apple.") { return lower.hasPrefix("com.apple.iwork.") }
        return ["com.", "org.", "net.", "io."].contains(where: lower.hasPrefix)
    }

    private static func portableValue(_ data: Data, type: String) -> Bool {
        // Type identifiers compare case-insensitively, and the received spelling is written as is.
        guard type.lowercased() == NSPasteboard.PasteboardType.URL.rawValue || UTType(type) == .url else { return true }
        guard let string = String(data: data, encoding: .utf8), let url = URL(string: string),
              let scheme = url.scheme else { return false }
        return ["https", "http", "mailto"].contains(scheme.lowercased())
    }

    @MainActor static func capture(_ board: NSPasteboard) throws -> [Source]? {
        guard let items = board.pasteboardItems, !items.isEmpty,
              !items.contains(where: { $0.types.contains { ignoredTypes.contains($0.rawValue) } }) else { return nil }
        guard items.count <= 64 else { throw ScreenClipboardFailure.tooLarge }
        var total = 0
        return try items.map { item in
            if item.types.contains(.fileURL) {
                guard let path = item.string(forType: .fileURL), let url = URL(string: path), url.isFileURL,
                      url.host == nil || url.host == "" || url.host == "localhost" else { throw ScreenClipboardFailure.unsupported }
                return .file(url)
            }
            var representations: [ScreenClipboardItem.Representation] = []
            for type in item.types where portable(type.rawValue) {
                guard let data = item.data(forType: type), portableValue(data, type: type.rawValue) else { continue }
                guard representations.count < 64, data.count <= maxBytes - total else { throw ScreenClipboardFailure.tooLarge }
                total += data.count
                representations.append(.init(type: type.rawValue, data: data))
            }
            guard !representations.isEmpty else { throw ScreenClipboardFailure.unsupported }
            return .object(representations)
        }
    }

    nonisolated static func encode(_ sources: [Source]) async throws -> Data {
        var total = 0
        let items: [ScreenClipboardItem] = try sources.map { source in
            try Task.checkCancellation()
            switch source {
            case .object(let representations):
                total += representations.reduce(0) { $0 + $1.data.count }
                guard total <= maxBytes else { throw ScreenClipboardFailure.tooLarge }
                return .object(representations)
            case .file(let url):
                let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
                guard fd >= 0 else { throw ScreenClipboardFailure.unsupported }
                let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                defer { try? file.close() }
                var info = stat()
                guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw ScreenClipboardFailure.unsupported }
                guard info.st_size >= 0, info.st_size <= Int64(maxBytes - total) else { throw ScreenClipboardFailure.tooLarge }
                let bytes = try file.read(upToCount: Int(info.st_size) + 1) ?? Data()
                guard bytes.count == Int(info.st_size) else { throw ScreenClipboardFailure.transfer }
                total += bytes.count
                return .file(name: url.lastPathComponent, data: bytes)
            }
        }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(items)
        guard data.count <= maxWireBytes else { throw ScreenClipboardFailure.tooLarge }
        return data
    }

    struct Prepared: Sendable {
        let items: [Source]
        let directory: URL?

        func discard() {
            if let directory { try? FileManager.default.removeItem(at: directory) }
        }
    }

    // Pairs that repeat a key collapse when a dictionary is opened, yet every reference to it pays for all of
    // them. The stored pair counts are therefore read from the object table before anything is decoded.
    private static func storesOnlyNarrowDictionaries(_ payload: Data) -> Bool {
        payload.withUnsafeBytes { bytes in
            func number(at start: Int, width: Int) -> Int? {
                guard start >= 0, (1...8).contains(width), start <= bytes.count - width else { return nil }
                return Int(exactly: bytes[start..<start + width].reduce(UInt64(0)) { $0 << 8 | UInt64($1) })
            }
            // Trailer, 32 bytes: offset width at 6, object count at 8, offset table position at 24.
            let trailer = bytes.count - 32
            guard trailer >= 8, let count = number(at: trailer + 8, width: 8),
                  let table = number(at: trailer + 24, width: 8) else { return false }
            let width = Int(bytes[trailer + 6])
            guard (1...8).contains(width), (8...trailer).contains(table), count <= (trailer - table) / width else { return false }
            for index in 0..<count {
                guard let object = number(at: table + index * width, width: width), object < table else { return false }
                // 0xD_ is a dictionary. The low half is its pair count, where 15 announces a longer count.
                if bytes[object] & 0xF0 == 0xD0, bytes[object] & 0x0F > 8 { return false }
            }
            return true
        }
    }

    /// `gatekeeper` says whether received files get Gatekeeper's mark, as the sending device's setting decides.
    nonisolated static func prepare(_ payload: Data, gatekeeper: Bool = true) async throws -> Prepared {
        guard payload.count <= maxWireBytes else { throw ScreenClipboardFailure.tooLarge }
        guard payload.starts(with: "bplist00".utf8), storesOnlyNarrowDictionaries(payload) else { throw ScreenClipboardFailure.unsupported }
        let decoder = PropertyListDecoder()
        decoder.userInfo[ReceivedClipboardBudget.key] = ReceivedClipboardBudget()
        let items = try decoder.decode(ReceivedClipboardList<ReceivedClipboardItem>.self, from: payload).values.map(\.item)
        guard (1...64).contains(items.count) else { throw ScreenClipboardFailure.unsupported }
        let fm = FileManager.default
        var directory: URL?
        var total = 0
        do {
            let prepared: [Source] = try items.enumerated().map { index, item in
                try Task.checkCancellation()
                switch item {
                case .object(let reps):
                    guard (1...64).contains(reps.count), Set(reps.map(\.type)).count == reps.count,
                          reps.allSatisfy({ portable($0.type) && portableValue($0.data, type: $0.type) }) else { throw ScreenClipboardFailure.unsupported }
                    for rep in reps {
                        guard rep.data.count <= maxBytes - total else { throw ScreenClipboardFailure.tooLarge }
                        total += rep.data.count
                    }
                    return .object(reps)
                case let .file(name, data):
                    guard FileTransferSession.validComponent(name), name.utf8.count <= 255 else { throw ScreenClipboardFailure.unsupported }
                    guard data.count <= maxBytes - total else { throw ScreenClipboardFailure.tooLarge }
                    total += data.count
                    if directory == nil {
                        let staging = stagingRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
                        try fm.createDirectory(at: staging, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
                        directory = staging
                    }
                    // Distinct source folders can contain identically named files.
                    guard let directory else { throw ScreenClipboardFailure.transfer }
                    let folder = directory.appendingPathComponent(String(index), isDirectory: true)
                    try fm.createDirectory(at: folder, withIntermediateDirectories: false)
                    let file = folder.appendingPathComponent(name, isDirectory: false)
                    try data.write(to: file, options: .withoutOverwriting)
                    if gatekeeper {
                        try (file as NSURL).setResourceValue([kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload],
                                                             forKey: .quarantinePropertiesKey)
                    }
                    return .file(file)
                }
            }
            return Prepared(items: prepared, directory: directory)
        } catch {
            if let directory { try? fm.removeItem(at: directory) }
            throw error
        }
    }

    @MainActor static func write(_ prepared: Prepared, to board: NSPasteboard) throws {
        let objects: [NSPasteboardItem] = try prepared.items.map { source in
            let item = NSPasteboardItem()
            switch source {
            case .object(let reps):
                for rep in reps {
                    guard item.setData(rep.data, forType: .init(rep.type)) else { throw ScreenClipboardFailure.transfer }
                }
            case .file(let url):
                guard item.setString(url.absoluteString, forType: .fileURL) else { throw ScreenClipboardFailure.transfer }
            }
            item.setData(Data(), forType: marker)
            return item
        }
        board.prepareForNewContents(with: .currentHostOnly)
        guard board.writeObjects(objects) else { throw ScreenClipboardFailure.transfer }
    }
}

@MainActor
final class MacScreenClipboard {
    typealias Send = @MainActor (String) async throws -> Void
    static let chunkBytes = 12 * 1024
    private let board: NSPasteboard
    private let host: Bool
    private let send: Send
    private let report: (ScreenClipboardFailure?) -> Void
    private let gatekeeper: @MainActor () -> Bool
    private var count: Int
    private var clock = 0
    private var hostWon = false
    private var active = false
    private var watcher: Task<Void, Never>?
    private var sender: Task<Void, Never>?
    private var receiver: Task<Void, Never>?
    private var incoming: (version: Int, size: Int, data: Data)?
    // A Finder paste can occur after disconnect. The current files must outlive the session.
    private static var stagedDirectories: [NSPasteboard.Name: URL] = [:]

    /// `gatekeeper` is read when files arrive: whether the other device's files get Gatekeeper's check.
    init(board: NSPasteboard = .general, host: Bool, send: @escaping Send,
         report: @escaping (ScreenClipboardFailure?) -> Void, gatekeeper: @escaping @MainActor () -> Bool = { true }) {
        self.board = board
        self.host = host
        self.send = send
        self.report = report
        self.gatekeeper = gatekeeper
        count = board.changeCount
    }

    func start() {
        guard !active else { return }
        active = true
        watcher = Task { [weak self] in
            while !Task.isCancelled {
                self?.poll()
                do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
                if self == nil { return }
            }
        }
    }

    func stop() {
        active = false
        watcher?.cancel()
        sender?.cancel()
        receiver?.cancel()
        incoming = nil
        Self.discardUnreferencedStagedFiles()
    }

    /// Removes received files once their pasteboard no longer offers them. A copy that can still be pasted stays.
    static func discardUnreferencedStagedFiles() {
        for (name, directory) in stagedDirectories {
            // An unreadable pasteboard may still reference the files.
            guard let items = NSPasteboard(name: name).pasteboardItems else { continue }
            let prefix = directory.resolvingSymlinksInPath().path + "/"
            let referenced = items.contains { item in
                item.string(forType: .fileURL).flatMap { URL(string: $0) }?
                    .resolvingSymlinksInPath().path.hasPrefix(prefix) == true
            }
            guard !referenced else { continue }
            try? FileManager.default.removeItem(at: directory)
            stagedDirectories[name] = nil
        }
    }

    func poll() {
        guard active, board.changeCount != count else { return }
        count = board.changeCount
        clock += 1
        hostWon = host
        sender?.cancel()
        receiver?.cancel()
        incoming = nil
        let version = clock
        let capture = Result { try ScreenClipboardContents.capture(board) }
        sender = Task { [weak self, send] in
            do {
                guard let sources = try capture.get() else { return }
                let data = try await ScreenClipboardContents.encode(sources)
                try Task.checkCancellation()
                try await send("!begin/\(version)/\(data.count)")
                for offset in stride(from: 0, to: data.count, by: Self.chunkBytes) {
                    try Task.checkCancellation()
                    let end = min(offset + Self.chunkBytes, data.count)
                    try await send(data[offset..<end].base64EncodedString())
                }
                if !Task.isCancelled { self?.report(nil) }
            } catch {
                guard !Task.isCancelled else { return }
                let failure = error as? ScreenClipboardFailure ?? .transfer
                self?.report(failure)
                try? await send("!error/" + failure.rawValue)
            }
        }
    }

    func receive(_ frame: String) {
        guard active else { return }
        if frame.hasPrefix("!error/") {
            incoming = nil
            if let failure = ScreenClipboardFailure(rawValue: String(frame.dropFirst(7))) { report(failure) }
            return
        }
        if frame.hasPrefix("!begin/") {
            poll()
            incoming = nil
            let fields = frame.split(separator: "/")
            // Both endpoints use the same logical ordering, with host priority for simultaneous copies.
            guard fields.count == 3, let version = Int(fields[1]), version > 0, version < (1 << 52),
                  let size = Int(fields[2]), (1...ScreenClipboardContents.maxWireBytes).contains(size),
                  version > clock || (version == clock && !host && !hostWon) else { return }
            sender?.cancel()
            receiver?.cancel()
            clock = version
            hostWon = !host
            incoming = (version, size, Data())
            return
        }
        guard let remaining = incoming.map({ $0.size - $0.data.count }) else { return }
        guard frame.utf8.count <= Self.chunkBytes * 4 / 3, let bytes = Data(base64Encoded: frame),
              bytes.count == min(Self.chunkBytes, remaining) else {
            incoming = nil
            report(.transfer)
            return
        }
        incoming?.data.append(bytes)
        guard bytes.count == remaining, let complete = incoming else { return }
        incoming = nil
        let checks = gatekeeper()
        receiver = Task { [weak self] in
            do {
                let prepared = try await ScreenClipboardContents.prepare(complete.data, gatekeeper: checks)
                guard let self, !Task.isCancelled, active, clock == complete.version, count == board.changeCount else {
                    prepared.discard()
                    return
                }
                do { try ScreenClipboardContents.write(prepared, to: board) }
                catch { prepared.discard(); throw error }
                count = board.changeCount
                if let previous = Self.stagedDirectories[board.name] { try? FileManager.default.removeItem(at: previous) }
                Self.stagedDirectories[board.name] = prepared.directory
                report(nil)
            } catch {
                if !Task.isCancelled { self?.report(.transfer) }
            }
        }
    }
}
