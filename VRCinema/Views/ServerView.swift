import AVFoundation
import SwiftUI

/// 服务器页：逐级浏览盒子（玩客云）文件夹找视频，点一个就播。
/// 数据源 GET http://<地址>/api/browse[?path=DATA/Downloads]，地址在设置页改，
/// 默认 192.168.1.12:18081。根列表每次刷新现拉，后插的硬盘刷新后自动出现。
/// 面包屑旁图钉把当前文件夹设为默认，打开服务器页直达（默认 DATA/Downloads）。
struct ServerView: View {
    @EnvironmentObject private var store: LibraryStore

    private struct BrowseFolder: Identifiable, Decodable, Equatable {
        var name: String
        var path: String
        var videoCount: Int
        var folderCount: Int
        var capped: Bool
        var id: String { path }
    }

    private struct BrowseVideo: Identifiable, Decodable, Equatable {
        var name: String
        var size: Int64
        var url: String
        var id: String { url }
    }

    private struct BrowseResponse: Decodable {
        var path: String
        var folders: [BrowseFolder]
        var videos: [BrowseVideo]
        var totalVideos: Int?
        var totalCapped: Bool?
    }

    private enum LoadState {
        case loading
        case connected
        case failed
    }

    @State private var currentPath = ""
    @State private var folders: [BrowseFolder] = []
    @State private var videos: [BrowseVideo] = []
    @State private var totalVideos: Int?
    @State private var totalCapped = false
    @State private var state: LoadState = .loading
    @State private var hasLoaded = false
    @State private var searchText = ""
    @State private var durations: [String: Double] = [:]
    @State private var playing: PlayingContext?

    private let accent = Color(red: 1.0, green: 0.67, blue: 0.24)
    private let cardColor = Color(white: 0.15)

    private var filteredFolders: [BrowseFolder] {
        if searchText.isEmpty { return folders }
        return folders.filter { $0.name.localizedCaseInsensitiveContains(searchText) }
    }

    private var filteredVideos: [BrowseVideo] {
        if searchText.isEmpty { return videos }
        return videos.filter { $0.name.localizedCaseInsensitiveContains(searchText) }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    statusCard
                    breadcrumb
                    searchField
                    content
                }
                .padding()
            }
            .navigationTitle("服务器")
            .onAppear {
                if !hasLoaded {
                    currentPath = store.serverDefaultPath
                    Task { await refresh() }
                }
            }
            .refreshable { await refresh() }
            .fullScreenCover(item: $playing) { context in
                PlayerView(items: context.items, startIndex: context.index, store: store)
            }
        }
    }

    // MARK: - 状态卡

    private var statusCard: some View {
        HStack(spacing: 14) {
            ZStack {
                Circle().fill(Color.green.opacity(0.18))
                Text("盒")
                    .font(.headline)
                    .foregroundStyle(.green)
            }
            .frame(width: 48, height: 48)

            VStack(alignment: .leading, spacing: 4) {
                Text("玩客云 · \(store.serverAddress)")
                    .font(.headline)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    Circle()
                        .fill(state == .connected ? Color.green : (state == .loading ? Color.yellow : Color.red))
                        .frame(width: 9, height: 9)
                    Text(statusText)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            Button("刷新") {
                Task { await refresh() }
            }
            .foregroundStyle(accent)
        }
        .padding(16)
        .background(cardColor, in: RoundedRectangle(cornerRadius: 20))
    }

    private var statusText: String {
        switch state {
        case .loading: return "连接中…"
        case .connected:
            if let totalVideos {
                return "已连接 · 共 \(totalVideos)\(totalCapped ? "+" : "") 个视频"
            }
            return "已连接"
        case .failed: return "未连接，检查同一 WiFi 后重试"
        }
    }

    // MARK: - 面包屑 + 默认文件夹图钉

    private var breadcrumb: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 2) {
                    ForEach(Array(crumbs.enumerated()), id: \.offset) { index, crumb in
                        if index > 0 {
                            Text("›")
                                .foregroundStyle(.tertiary)
                                .font(.subheadline)
                        }
                        Button(crumb.label) {
                            enterFolder(crumb.path)
                        }
                        .font(.subheadline.weight(index == crumbs.count - 1 ? .bold : .regular))
                        .foregroundStyle(index == crumbs.count - 1 ? accent : .secondary)
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 4)
            }

            Button {
                store.serverDefaultPath = currentPath
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: isDefaultFolder ? "pin.fill" : "pin")
                    Text(isDefaultFolder ? "默认文件夹" : "设为默认")
                        .font(.caption)
                }
                .foregroundStyle(isDefaultFolder ? accent : .secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(cardColor.opacity(0.7), in: RoundedRectangle(cornerRadius: 14))
    }

    private var isDefaultFolder: Bool {
        store.serverDefaultPath == currentPath
    }

    private var crumbs: [(label: String, path: String)] {
        var result: [(label: String, path: String)] = [("玩客云", "")]
        guard !currentPath.isEmpty else { return result }
        var acc = ""
        for part in currentPath.split(separator: "/") {
            acc = acc.isEmpty ? String(part) : acc + "/" + part
            result.append((String(part), acc))
        }
        return result
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("在当前文件夹里搜索", text: $searchText)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(cardColor, in: RoundedRectangle(cornerRadius: 16))
    }

    // MARK: - 列表

    @ViewBuilder
    private var content: some View {
        if state == .failed {
            VStack(spacing: 12) {
                Text("连不上盒子")
                    .font(.headline)
                Text("确认手机和盒子在同一个 WiFi，地址 \(store.serverAddress) 没错（设置页可改）。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button("重试") { Task { await refresh() } }
                    .buttonStyle(.borderedProminent)
                    .tint(accent)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 40)
        } else if state == .connected && filteredFolders.isEmpty && filteredVideos.isEmpty {
            Text(searchText.isEmpty
                 ? "这个文件夹里没有视频。点上面面包屑回上一层找找，或把视频拷进盒子后点刷新。"
                 : "当前文件夹里没有匹配「\(searchText)」的内容。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 24)
        } else {
            LazyVStack(alignment: .leading, spacing: 12) {
                if !filteredFolders.isEmpty {
                    sectionTitle("文件夹", count: filteredFolders.count)
                    ForEach(filteredFolders) { folder in
                        folderRow(folder)
                    }
                }
                if !filteredVideos.isEmpty {
                    sectionTitle("视频", count: filteredVideos.count)
                        .padding(.top, filteredFolders.isEmpty ? 0 : 8)
                    ForEach(filteredVideos) { video in
                        videoRow(video)
                    }
                }
            }
        }
    }

    private func sectionTitle(_ title: String, count: Int) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text("\(count) 个")
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
    }

    private func folderRow(_ folder: BrowseFolder) -> some View {
        Button {
            enterFolder(folder.path)
        } label: {
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12)
                        .fill(accent.opacity(0.16))
                    Image(systemName: "folder.fill")
                        .font(.title2)
                        .foregroundStyle(accent)
                }
                .frame(width: 96, height: 64)

                VStack(alignment: .leading, spacing: 5) {
                    Text(folder.name)
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(folderMeta(folder))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Image(systemName: "chevron.right")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(14)
            .background(cardColor, in: RoundedRectangle(cornerRadius: 18))
        }
        .buttonStyle(.plain)
    }

    private func folderMeta(_ folder: BrowseFolder) -> String {
        var parts: [String] = []
        if folder.videoCount > 0 {
            parts.append("\(folder.videoCount)\(folder.capped ? "+" : "") 个视频")
        }
        if folder.folderCount > 0 {
            parts.append("\(folder.folderCount) 个文件夹")
        }
        return parts.isEmpty ? "没有视频" : parts.joined(separator: " · ")
    }

    private func videoRow(_ video: BrowseVideo) -> some View {
        let item = mediaItem(for: video)
        let resume = store.historyRecord(for: item)?.position ?? 0
        return Button {
            let items = filteredVideos.map { mediaItem(for: $0) }
            let index = filteredVideos.firstIndex(of: video) ?? 0
            playing = PlayingContext(items: items, index: index)
        } label: {
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12)
                        .fill(Color(red: 0.27, green: 0.35, blue: 0.43))
                    Image(systemName: "play.fill")
                        .foregroundStyle(.white)
                }
                .frame(width: 96, height: 64)

                VStack(alignment: .leading, spacing: 5) {
                    Text(video.name)
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(metaText(video))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                VStack(alignment: .trailing, spacing: 8) {
                    Text(extBadge(video.name))
                        .font(.caption.bold())
                        .foregroundStyle(accent)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .stroke(accent, lineWidth: 1.5)
                        )
                    if resume > 5 {
                        Text("上次看到 \(formatTime(resume))")
                            .font(.caption)
                            .foregroundStyle(accent)
                    }
                }
            }
            .padding(14)
            .background(resume > 5 ? accent.opacity(0.14) : cardColor,
                        in: RoundedRectangle(cornerRadius: 18))
        }
        .buttonStyle(.plain)
    }

    private func metaText(_ video: BrowseVideo) -> String {
        let size = ByteCountFormatter.string(fromByteCount: video.size, countStyle: .file)
        if let duration = durations[video.url], duration > 0 {
            return "\(size) · \(formatTime(duration))"
        }
        return size
    }

    private func extBadge(_ name: String) -> String {
        let ext = (name as NSString).pathExtension
        return ext.isEmpty ? "视频" : ext.uppercased()
    }

    private func mediaItem(for video: BrowseVideo) -> MediaItem {
        MediaItem(source: .remote(url: "http://\(store.serverAddress)\(video.url)"),
                  title: video.name)
    }

    // MARK: - 数据

    private func enterFolder(_ path: String) {
        guard path != currentPath else { return }
        currentPath = path
        searchText = ""
        Task { await load(path: path) }
    }

    /// 刷新：先拉根列表（更新总数、后插硬盘出现），再拉当前文件夹；
    /// 当前文件夹已不存在（盘拔了/目录删了）就退回根列表。
    private func refresh() async {
        state = .loading
        if let root = await fetchBrowse(path: "") {
            totalVideos = root.totalVideos
            totalCapped = root.totalCapped ?? false
            if currentPath.isEmpty {
                folders = root.folders
                videos = root.videos
                state = .connected
                hasLoaded = true
                return
            }
        } else {
            state = .failed
            hasLoaded = true
            return
        }
        await load(path: currentPath, fallbackToRoot: true)
    }

    private func load(path: String, fallbackToRoot: Bool = false) async {
        state = .loading
        if let resp = await fetchBrowse(path: path) {
            folders = resp.folders
            videos = resp.videos
            state = .connected
            hasLoaded = true
            loadDurations()
        } else if fallbackToRoot && !path.isEmpty {
            currentPath = ""
            await load(path: "")
        } else {
            state = .failed
            hasLoaded = true
        }
    }

    private func fetchBrowse(path: String) async -> BrowseResponse? {
        var components = URLComponents()
        components.scheme = "http"
        components.host = store.serverAddress.split(separator: ":").first.map(String.init)
        components.port = store.serverAddress.split(separator: ":").last.flatMap { Int($0) }
        components.path = "/api/browse"
        if !path.isEmpty {
            components.queryItems = [URLQueryItem(name: "path", value: path)]
        }
        guard let url = components.url else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        request.cachePolicy = .reloadIgnoringLocalCacheData
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                return nil
            }
            return try JSONDecoder().decode(BrowseResponse.self, from: data)
        } catch {
            return nil
        }
    }

    /// 异步读每个视频时长填充列表，读不到就只显示大小，不阻塞。
    private func loadDurations() {
        for video in videos where durations[video.url] == nil {
            // 只有系统格式能用 AVAsset 读时长；MKV 等全格式跳过，只显示大小
            let ext = (video.name as NSString).pathExtension.lowercased()
            guard MediaFormats.avFoundation.contains(ext) else { continue }
            guard let url = URL(string: "http://\(store.serverAddress)\(video.url)") else { continue }
            Task {
                let asset = AVURLAsset(url: url)
                if let duration = try? await asset.load(.duration) {
                    let seconds = CMTimeGetSeconds(duration)
                    if seconds.isFinite && seconds > 0 {
                        await MainActor.run { durations[video.url] = seconds }
                    }
                }
            }
        }
    }
}
