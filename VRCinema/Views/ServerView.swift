import AVFoundation
import SwiftUI

/// 服务器页：列出盒子（玩客云）里的视频，点一个就播。
/// 数据源 GET http://<地址>/videos/list.json，地址在设置页改，默认 192.168.1.12:18081。
struct ServerView: View {
    @EnvironmentObject private var store: LibraryStore

    private struct ServerVideo: Identifiable, Decodable, Equatable {
        var name: String
        var size: Int64
        var url: String
        var id: String { name }
    }

    private enum LoadState {
        case loading
        case connected
        case failed
    }

    @State private var videos: [ServerVideo] = []
    @State private var state: LoadState = .loading
    @State private var searchText = ""
    @State private var durations: [String: Double] = [:]
    @State private var playing: PlayingContext?

    private let accent = Color(red: 1.0, green: 0.67, blue: 0.24)
    private let cardColor = Color(white: 0.15)

    private var filtered: [ServerVideo] {
        if searchText.isEmpty { return videos }
        return videos.filter { $0.name.localizedCaseInsensitiveContains(searchText) }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    statusCard
                    searchField
                    content
                }
                .padding()
            }
            .navigationTitle("服务器")
            .onAppear {
                if videos.isEmpty { Task { await load() } }
            }
            .refreshable { await load() }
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
                Task { await load() }
            }
            .foregroundStyle(accent)
        }
        .padding(16)
        .background(cardColor, in: RoundedRectangle(cornerRadius: 20))
    }

    private var statusText: String {
        switch state {
        case .loading: return "连接中…"
        case .connected: return "已连接 · \(videos.count) 个视频"
        case .failed: return "未连接，检查同一 WiFi 后重试"
        }
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("搜索盒子里的视频", text: $searchText)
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
                Button("重试") { Task { await load() } }
                    .buttonStyle(.borderedProminent)
                    .tint(accent)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 40)
        } else if state == .connected && filtered.isEmpty {
            Text(searchText.isEmpty
                 ? "盒子里还没有视频。把视频放进盒子的 /opt/huiliao/videos/ 目录后点刷新。"
                 : "没有匹配「\(searchText)」的视频。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 24)
        } else {
            LazyVStack(spacing: 12) {
                ForEach(filtered) { video in
                    row(video)
                }
            }
        }
    }

    private func row(_ video: ServerVideo) -> some View {
        let item = mediaItem(for: video)
        let resume = store.historyRecord(for: item)?.position ?? 0
        return Button {
            let items = filtered.map { mediaItem(for: $0) }
            let index = filtered.firstIndex(of: video) ?? 0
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

    private func metaText(_ video: ServerVideo) -> String {
        let size = ByteCountFormatter.string(fromByteCount: video.size, countStyle: .file)
        if let duration = durations[video.name], duration > 0 {
            return "\(size) · \(formatTime(duration))"
        }
        return size
    }

    private func extBadge(_ name: String) -> String {
        let ext = (name as NSString).pathExtension
        return ext.isEmpty ? "视频" : ext.uppercased()
    }

    private func mediaItem(for video: ServerVideo) -> MediaItem {
        MediaItem(source: .remote(url: "http://\(store.serverAddress)\(video.url)"),
                  title: video.name)
    }

    // MARK: - 数据

    private func load() async {
        state = .loading
        guard let url = URL(string: "http://\(store.serverAddress)/videos/list.json") else {
            state = .failed
            return
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        request.cachePolicy = .reloadIgnoringLocalCacheData
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                state = .failed
                return
            }
            videos = try JSONDecoder().decode([ServerVideo].self, from: data)
            state = .connected
            loadDurations()
        } catch {
            state = .failed
        }
    }

    /// 异步读每个视频时长填充列表，读不到就只显示大小，不阻塞。
    private func loadDurations() {
        for video in videos where durations[video.name] == nil {
            guard let url = URL(string: "http://\(store.serverAddress)\(video.url)") else { continue }
            Task {
                let asset = AVURLAsset(url: url)
                if let duration = try? await asset.load(.duration) {
                    let seconds = CMTimeGetSeconds(duration)
                    if seconds.isFinite && seconds > 0 {
                        await MainActor.run { durations[video.name] = seconds }
                    }
                }
            }
        }
    }
}
