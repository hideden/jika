import Foundation

struct BrowserTabSession: Codable, Equatable {
    struct Page: Codable, Equatable {
        let url: URL?
        let title: String?
        let pinned: Bool?

        init(url: URL?, title: String?, pinned: Bool = false) {
            self.url = url.flatMap { BrowserAddress.isWebURL($0) ? $0 : nil }
            self.title = self.url == nil ? nil : title
            self.pinned = self.url != nil && pinned ? true : nil
        }
    }

    let pages: [Page]
    let selectedIndex: Int

    var pinnedOnly: BrowserTabSession? {
        let retained = pages.enumerated().filter { _, page in
            page.pinned == true && page.url.map(BrowserAddress.isWebURL) == true
        }
        guard !retained.isEmpty else { return nil }
        return BrowserTabSession(pages: retained.map(\.element),
                                 selectedIndex: retained.firstIndex { $0.offset == selectedIndex } ?? 0)
    }
}

struct BrowserTabStore {
    let registration: UUID
    let defaults: UserDefaults

    private var key: String { "browser.tabs.v1." + registration.uuidString }

    func read() -> BrowserTabSession? {
        guard let data = defaults.data(forKey: key),
              let session = try? PropertyListDecoder().decode(BrowserTabSession.self, from: data),
              session.pages.indices.contains(session.selectedIndex) else { return nil }
        return session
    }

    func save(_ session: BrowserTabSession) {
        if session.pages.count == 1, session.pages.first?.url == nil {
            forget()
        } else if let data = try? PropertyListEncoder().encode(session) {
            defaults.set(data, forKey: key)
        }
    }

    func forget() {
        defaults.removeObject(forKey: key)
    }
}
