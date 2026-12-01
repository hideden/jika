import Combine
import Foundation

struct BrowserBookmark: Codable, Equatable, Identifiable {
    let url: URL
    let title: String
    var id: URL { url }
}

@MainActor
final class BrowserBookmarks: ObservableObject {
    @Published private(set) var items: [BrowserBookmark] = []

    private static let changes = PassthroughSubject<String, Never>()
    private let peer: String?
    private let defaults: UserDefaults
    private let isRegistered: () -> Bool
    private var observer: AnyCancellable?

    init(peer: String? = nil, defaults: UserDefaults = .standard, isRegistered: @escaping () -> Bool = { false }) {
        self.peer = peer
        self.defaults = defaults
        self.isRegistered = isRegistered
        guard let peer else { return }
        reload()
        observer = Self.changes.filter { $0 == peer }.sink { [weak self] _ in self?.reload() }
    }

    func add(url: URL, title: String?) {
        guard let peer, isRegistered(),
              ["http", "https"].contains(url.scheme?.lowercased()), let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil,
              !items.contains(where: { $0.url == url }) else { return }
        let title = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let bookmark = BrowserBookmark(url: url, title: title.isEmpty ? host : title)
        save([bookmark] + items, for: peer)
    }

    func remove(_ bookmark: BrowserBookmark) {
        guard let peer, isRegistered(), items.contains(where: { $0.url == bookmark.url }) else { return }
        save(items.filter { $0.url != bookmark.url }, for: peer)
    }

    static func forget(_ peer: String, defaults: UserDefaults) {
        defaults.removeObject(forKey: key(for: peer))
        changes.send(peer)
    }

    private func save(_ bookmarks: [BrowserBookmark], for peer: String) {
        guard !bookmarks.isEmpty else { Self.forget(peer, defaults: defaults); return }
        guard let data = try? PropertyListEncoder().encode(bookmarks) else { return }
        defaults.set(data, forKey: Self.key(for: peer))
        Self.changes.send(peer)
    }

    private func reload() {
        guard let peer, isRegistered(), let data = defaults.data(forKey: Self.key(for: peer)),
              let bookmarks = try? PropertyListDecoder().decode([BrowserBookmark].self, from: data) else {
            items = []
            return
        }
        items = bookmarks
    }

    private static func key(for peer: String) -> String { "browser.bookmarks.v1." + peer }
}
