import Foundation

/// 网址收藏（M4 浏览器专用，与媒体库的链接收藏 LinkBookmark 分开存，
/// 避免和 LibraryStore 的改动互相冲突）。只存本机 Documents 下的 JSON，不上云。
struct BrowserBookmark: Identifiable, Codable, Equatable {
    var id: UUID
    var title: String
    var url: String
    var addedAt: Date
}

final class BrowserBookmarkStore: ObservableObject {
    @Published private(set) var bookmarks: [BrowserBookmark] = []

    private var fileURL: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return docs.appendingPathComponent("browser-bookmarks.json")
    }

    init() {
        load()
    }

    func contains(url: String) -> Bool {
        bookmarks.contains { $0.url == url }
    }

    /// 收藏当前页；同一 URL 重复收藏时更新标题并置顶，不产生重复条目。
    func add(title: String, url: String) {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if let index = bookmarks.firstIndex(where: { $0.url == url }) {
            var existing = bookmarks.remove(at: index)
            if !cleanTitle.isEmpty { existing.title = cleanTitle }
            existing.addedAt = Date()
            bookmarks.insert(existing, at: 0)
        } else {
            bookmarks.insert(
                BrowserBookmark(id: UUID(),
                                title: cleanTitle.isEmpty ? url : cleanTitle,
                                url: url,
                                addedAt: Date()),
                at: 0
            )
        }
        save()
    }

    func remove(_ bookmark: BrowserBookmark) {
        bookmarks.removeAll { $0.id == bookmark.id }
        save()
    }

    func remove(url: String) {
        bookmarks.removeAll { $0.url == url }
        save()
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([BrowserBookmark].self, from: data) else {
            bookmarks = []
            return
        }
        bookmarks = decoded.sorted { $0.addedAt > $1.addedAt }
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(bookmarks) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }
}
