import Foundation

/// 本地数据层：播放历史、链接收藏、设置、沙盒导入文件管理。
/// 全部存本机，零收集、零上报。
@MainActor
final class LibraryStore: ObservableObject {
    @Published var history: [HistoryRecord] = []
    @Published var bookmarks: [LinkBookmark] = []

    // 设置（UserDefaults 持久化）
    @Published var defaultModeRaw: Int {
        didSet { UserDefaults.standard.set(defaultModeRaw, forKey: "defaultModeRaw") }
    }
    @Published var ipd: Double {
        didSet { UserDefaults.standard.set(ipd, forKey: "ipd") }
    }
    @Published var distortionOn: Bool {
        didSet { UserDefaults.standard.set(distortionOn, forKey: "distortionOn") }
    }
    @Published var subtitleSize: Double {
        didSet { UserDefaults.standard.set(subtitleSize, forKey: "subtitleSize") }
    }
    @Published var subtitleBottom: Double {
        didSet { UserDefaults.standard.set(subtitleBottom, forKey: "subtitleBottom") }
    }
    /// 虚拟巨幕场景（VirtualScene rawValue，0 纯黑为默认）。
    @Published var virtualSceneRaw: Int {
        didSet { UserDefaults.standard.set(virtualSceneRaw, forKey: "virtualSceneRaw") }
    }
    /// 虚拟巨幕宽度（米），场景模式下可调。
    @Published var virtualScreenSize: Double {
        didSet { UserDefaults.standard.set(virtualScreenSize, forKey: "virtualScreenSize") }
    }
    /// 虚拟巨幕距离（米），场景模式下可调。
    @Published var virtualScreenDistance: Double {
        didSet { UserDefaults.standard.set(virtualScreenDistance, forKey: "virtualScreenDistance") }
    }
    /// 转3D 立体强度（0–2，默认 1），调节面板滑杆。
    @Published var stereoStrength: Double {
        didSet { UserDefaults.standard.set(stereoStrength, forKey: "stereoStrength") }
    }
    /// 眼镜模式注视选择（盯住菜单按钮约 1 秒触发），默认开。
    @Published var gazeSelectionOn: Bool {
        didSet { UserDefaults.standard.set(gazeSelectionOn, forKey: "gazeSelectionOn") }
    }
    /// 点头确认 / 摇头关闭菜单，默认开，可关防误触。
    @Published var nodConfirmOn: Bool {
        didSet { UserDefaults.standard.set(nodConfirmOn, forKey: "nodConfirmOn") }
    }
    /// 注视菜单缩放（0.7–1.1），默认 0.88：比旧版菜单小一号。
    @Published var gazeMenuScale: Double {
        didSet { UserDefaults.standard.set(gazeMenuScale, forKey: "gazeMenuScale") }
    }
    /// 图片幻灯自动播放间隔（秒），档位 3/5/10/15/30，默认 5。
    @Published var slideshowInterval: Double {
        didSet { UserDefaults.standard.set(slideshowInterval, forKey: "slideshowInterval") }
    }
    /// 幻灯 Ken Burns 缓慢缩放平移，默认开（仅自动播放时动，暂停静止）。
    @Published var kenBurnsOn: Bool {
        didSet { UserDefaults.standard.set(kenBurnsOn, forKey: "kenBurnsOn") }
    }
    /// 盒子服务器地址（host:port），服务器页拉视频列表用。
    @Published var serverAddress: String {
        didSet { UserDefaults.standard.set(serverAddress, forKey: "serverAddress") }
    }
    /// 服务器页默认打开的文件夹（浏览逻辑路径，如 DATA/Downloads，空串为根）。
    @Published var serverDefaultPath: String {
        didSet { UserDefaults.standard.set(serverDefaultPath, forKey: "serverDefaultPath") }
    }

    private struct Persisted: Codable {
        var history: [HistoryRecord]
        var bookmarks: [LinkBookmark]
    }

    init() {
        let defaults = UserDefaults.standard
        defaultModeRaw = defaults.object(forKey: "defaultModeRaw") as? Int ?? -1
        ipd = defaults.object(forKey: "ipd") as? Double ?? 0
        distortionOn = defaults.object(forKey: "distortionOn") as? Bool ?? true
        subtitleSize = defaults.object(forKey: "subtitleSize") as? Double ?? 20
        subtitleBottom = defaults.object(forKey: "subtitleBottom") as? Double ?? 56
        virtualSceneRaw = defaults.object(forKey: "virtualSceneRaw") as? Int ?? VirtualScene.black.rawValue
        virtualScreenSize = defaults.object(forKey: "virtualScreenSize") as? Double ?? 4.8
        virtualScreenDistance = defaults.object(forKey: "virtualScreenDistance") as? Double ?? 4.2
        stereoStrength = defaults.object(forKey: "stereoStrength") as? Double ?? 1.0
        gazeSelectionOn = defaults.object(forKey: "gazeSelectionOn") as? Bool ?? true
        nodConfirmOn = defaults.object(forKey: "nodConfirmOn") as? Bool ?? true
        gazeMenuScale = defaults.object(forKey: "gazeMenuScale") as? Double ?? 0.88
        slideshowInterval = defaults.object(forKey: "slideshowInterval") as? Double ?? 5
        kenBurnsOn = defaults.object(forKey: "kenBurnsOn") as? Bool ?? true
        serverAddress = defaults.string(forKey: "serverAddress") ?? "192.168.1.12:18081"
        serverDefaultPath = defaults.string(forKey: "serverDefaultPath") ?? "DATA/Downloads"
        migrateVirtualSceneLayoutIfNeeded(defaults)
        load()
    }

    /// 巨幕默认值迁移：v0.9.0 把默认构图放大并迁移过存储值，
    /// 真机出现主屏竖条回归，v0.9.1 回退 v0.8.1 对齐默认值。
    /// 只恢复「仍等于 v0.9.0 默认」的场景；用户真正微调过的
    /// 大小/距离（与该组默认不同）原样保留，不覆盖个人偏好。
    /// 没跑过 v0.9.0 的用户存储值本就是 v0.8.1 默认，不受影响。
    private func migrateVirtualSceneLayoutIfNeeded(_ defaults: UserDefaults) {
        let versionKey = "virtualSceneLayoutVersion"
        guard defaults.integer(forKey: versionKey) < 3 else { return }
        let oldDefaults: [(VirtualScene, Double, Double)] = [
            (.cinema, 4.4, 4.3),
            (.livingRoom, 3.4, 3.5),
            (.outdoor, 5.3, 4.9),
        ]
        for (scene, oldSize, oldDistance) in oldDefaults {
            let sizeKey = "virtualScreenSize.\(scene.rawValue)"
            let distanceKey = "virtualScreenDistance.\(scene.rawValue)"
            let storedSize = defaults.object(forKey: sizeKey) as? Double
                ?? oldSize
            let storedDistance = defaults.object(forKey: distanceKey) as? Double
                ?? oldDistance
            if abs(storedSize - oldSize) < 0.001,
               abs(storedDistance - oldDistance) < 0.001 {
                defaults.set(scene.defaultScreenSize, forKey: sizeKey)
                defaults.set(scene.defaultScreenDistance,
                             forKey: distanceKey)
            }
        }
        defaults.set(3, forKey: versionKey)
    }

    // MARK: - 每场景巨幕尺寸（按场景持久化，缺省用对齐默认值）

    func screenSize(for scene: VirtualScene) -> Double {
        let key = "virtualScreenSize.\(scene.rawValue)"
        let value = UserDefaults.standard.object(forKey: key) as? Double
            ?? scene.defaultScreenSize
        return min(max(value, 2.4), 8.0)
    }

    func setScreenSize(_ value: Double, for scene: VirtualScene) {
        UserDefaults.standard.set(value,
                                  forKey: "virtualScreenSize.\(scene.rawValue)")
        virtualScreenSize = value
    }

    func screenDistance(for scene: VirtualScene) -> Double {
        let key = "virtualScreenDistance.\(scene.rawValue)"
        let value = UserDefaults.standard.object(forKey: key) as? Double
            ?? scene.defaultScreenDistance
        return min(max(value, 2.5), 8.0)
    }

    func setScreenDistance(_ value: Double, for scene: VirtualScene) {
        UserDefaults.standard.set(value,
                                  forKey: "virtualScreenDistance.\(scene.rawValue)")
        virtualScreenDistance = value
    }

    // MARK: - 路径

    static var documentsURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    static var videosDirectory: URL {
        let url = documentsURL.appendingPathComponent("Videos", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static var picturesDirectory: URL {
        let url = documentsURL.appendingPathComponent("Pictures", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private var storeFileURL: URL {
        Self.documentsURL.appendingPathComponent("store.json")
    }

    // MARK: - 持久化

    private func load() {
        guard let data = try? Data(contentsOf: storeFileURL),
              let decoded = try? JSONDecoder().decode(Persisted.self, from: data) else { return }
        history = decoded.history.sorted { $0.updatedAt > $1.updatedAt }
        bookmarks = decoded.bookmarks.sorted { $0.addedAt > $1.addedAt }
    }

    private func save() {
        let persisted = Persisted(history: history, bookmarks: bookmarks)
        if let data = try? JSONEncoder().encode(persisted) {
            try? data.write(to: storeFileURL, options: .atomic)
        }
    }

    // MARK: - 历史 / 断点

    func historyRecord(for item: MediaItem) -> HistoryRecord? {
        history.first { $0.item.id == item.id }
    }

    func recordProgress(item: MediaItem, position: Double, duration: Double, mode: DisplayMode?) {
        guard duration > 0, position >= 0 else { return }
        let record = HistoryRecord(
            item: item,
            position: position,
            duration: duration,
            updatedAt: Date(),
            modeRaw: mode?.rawValue ?? historyRecord(for: item)?.modeRaw
        )
        history.removeAll { $0.item.id == item.id }
        history.insert(record, at: 0)
        if history.count > 200 {
            history = Array(history.prefix(200))
        }
        save()
    }

    func saveMode(item: MediaItem, mode: DisplayMode) {
        guard var record = historyRecord(for: item) else { return }
        record.modeRaw = mode.rawValue
        history.removeAll { $0.item.id == item.id }
        history.insert(record, at: 0)
        save()
    }

    func removeHistory(_ record: HistoryRecord) {
        history.removeAll { $0.id == record.id }
        save()
    }

    func clearHistory() {
        history = []
        save()
    }

    // MARK: - 链接收藏

    func addBookmark(title: String, url: String) {
        bookmarks.removeAll { $0.url == url }
        bookmarks.insert(LinkBookmark(id: UUID(), title: title, url: url, addedAt: Date()), at: 0)
        save()
    }

    func removeBookmark(_ bookmark: LinkBookmark) {
        bookmarks.removeAll { $0.id == bookmark.id }
        save()
    }

    // MARK: - 沙盒导入文件

    func sandboxVideos() -> [MediaItem] {
        let dir = Self.videosDirectory
        let files = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let videos = files.filter {
            MediaFormats.isSupportedVideo(extension: $0.pathExtension)
        }
        let sorted = videos.sorted {
            let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return a > b
        }
        return sorted.map {
            MediaItem(source: .sandbox(filename: $0.lastPathComponent),
                      title: $0.deletingPathExtension().lastPathComponent)
        }
    }

    /// 从文件选择器导入视频到沙盒，返回条目；不支持的格式抛错给界面提示。
    func importFile(from url: URL) throws -> MediaItem {
        let ext = url.pathExtension.lowercased()
        guard MediaFormats.isSupportedVideo(extension: ext)
                || MediaFormats.subtitles.contains(ext) else {
            throw NSError(domain: "VRCinema", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "暂不支持 .\(ext) 格式。支持 MP4/MOV/MKV/AVI/WMV/FLV/RMVB/TS/WebM 等视频与 SRT/ASS 字幕。"
            ])
        }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        var destination = Self.videosDirectory.appendingPathComponent(url.lastPathComponent)
        if FileManager.default.fileExists(atPath: destination.path) {
            let base = url.deletingPathExtension().lastPathComponent
            var counter = 1
            repeat {
                destination = Self.videosDirectory
                    .appendingPathComponent("\(base)-\(counter).\(ext)")
                counter += 1
            } while FileManager.default.fileExists(atPath: destination.path)
        }
        try FileManager.default.copyItem(at: url, to: destination)
        // 同名 SRT/ASS 字幕若在同目录，一并导入，下次播放自动匹配
        if MediaFormats.isSupportedVideo(extension: ext) {
            for subtitleExt in ["ass", "srt", "ssa"] {
                let sibling = url.deletingPathExtension()
                    .appendingPathExtension(subtitleExt)
                let scopedSibling = sibling.startAccessingSecurityScopedResource()
                defer { if scopedSibling { sibling.stopAccessingSecurityScopedResource() } }
                if FileManager.default.fileExists(atPath: sibling.path) {
                    let target = destination.deletingPathExtension()
                        .appendingPathExtension(subtitleExt)
                    try? FileManager.default.removeItem(at: target)
                    try? FileManager.default.copyItem(at: sibling, to: target)
                    break
                }
            }
        }
        return MediaItem(source: .sandbox(filename: destination.lastPathComponent),
                         title: destination.deletingPathExtension().lastPathComponent)
    }

    func deleteSandboxFile(filename: String) {
        let url = Self.videosDirectory.appendingPathComponent(filename)
        try? FileManager.default.removeItem(at: url)
        for subtitleExt in ["srt", "ass", "ssa", "vtt"] {
            let subtitle = url.deletingPathExtension()
                .appendingPathExtension(subtitleExt)
            try? FileManager.default.removeItem(at: subtitle)
        }
        history.removeAll { $0.item.id == "sandbox:\(filename)" }
        save()
    }

    // MARK: - 沙盒导入图片（幻灯）

    func sandboxImages() -> [PhotoItem] {
        let dir = Self.picturesDirectory
        let files = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let images = files.filter {
            MediaFormats.isSupportedImage(extension: $0.pathExtension)
        }
        let sorted = images.sorted {
            let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return a > b
        }
        return sorted.map {
            PhotoItem(source: .sandbox(filename: $0.lastPathComponent),
                      title: $0.deletingPathExtension().lastPathComponent,
                      pixelSize: nil)
        }
    }

    /// 从文件选择器导入图片到沙盒 Pictures 目录。
    func importImageFile(from url: URL) throws -> PhotoItem {
        let ext = url.pathExtension.lowercased()
        guard MediaFormats.isSupportedImage(extension: ext) else {
            throw NSError(domain: "VRCinema", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "暂不支持 .\(ext) 图片格式。支持 JPG / PNG / HEIC / WebP。"
            ])
        }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        var destination = Self.picturesDirectory.appendingPathComponent(url.lastPathComponent)
        if FileManager.default.fileExists(atPath: destination.path) {
            let base = url.deletingPathExtension().lastPathComponent
            var counter = 1
            repeat {
                destination = Self.picturesDirectory
                    .appendingPathComponent("\(base)-\(counter).\(ext)")
                counter += 1
            } while FileManager.default.fileExists(atPath: destination.path)
        }
        try FileManager.default.copyItem(at: url, to: destination)
        return PhotoItem(source: .sandbox(filename: destination.lastPathComponent),
                         title: destination.deletingPathExtension().lastPathComponent,
                         pixelSize: nil)
    }

    func deleteSandboxImage(filename: String) {
        let url = Self.picturesDirectory.appendingPathComponent(filename)
        try? FileManager.default.removeItem(at: url)
    }

    // MARK: - 缓存

    func cacheSizeBytes() -> Int64 {
        var total: Int64 = 0
        let fm = FileManager.default
        let dirs = [fm.temporaryDirectory,
                    fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]]
        for dir in dirs {
            if let enumerator = fm.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey]) {
                for case let file as URL in enumerator {
                    total += Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                }
            }
        }
        return total
    }

    func clearCache() {
        let fm = FileManager.default
        let dirs = [fm.temporaryDirectory,
                    fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]]
        for dir in dirs {
            let contents = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
            for item in contents {
                try? fm.removeItem(at: item)
            }
        }
    }

    func importedSizeBytes() -> Int64 {
        var total: Int64 = 0
        let fm = FileManager.default
        for dir in [Self.videosDirectory, Self.picturesDirectory] {
            if let enumerator = fm.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey]) {
                for case let file as URL in enumerator {
                    total += Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                }
            }
        }
        return total
    }
}
