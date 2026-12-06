import Photos
import SwiftUI
import UniformTypeIdentifiers

struct PlayingContext: Identifiable {
    let id = UUID()
    var items: [MediaItem]
    var index: Int
}

struct LibraryView: View {
    @EnvironmentObject private var store: LibraryStore
    @State private var photoAssets: [PHAsset] = []
    @State private var authStatus: PHAuthorizationStatus = .notDetermined
    @State private var sandboxItems: [MediaItem] = []
    @State private var searchText = ""
    @State private var showImporter = false
    @State private var showLinkSheet = false
    @State private var playing: PlayingContext?
    @State private var alertMessage: String?

    private let columns = [GridItem(.adaptive(minimum: 108), spacing: 10)]

    /// M2 全格式导入：系统 movie 类型之外，按扩展名声明 MKV/AVI/WMV/FLV/
    /// RMVB/TS/WebM 等与 SRT/ASS 字幕（可与视频一起多选导入自动匹配）。
    static var importContentTypes: [UTType] {
        var types: [UTType] = [.movie, .video, .audiovisualContent]
        for ext in MediaFormats.allVideo.union(MediaFormats.subtitles) {
            if let type = UTType(filenameExtension: ext) {
                types.append(type)
            }
        }
        return types
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    photoSection
                    sandboxSection
                    bookmarkSection
                }
                .padding()
            }
            .navigationTitle("VR影院")
            .searchable(text: $searchText, prompt: "搜索视频")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showLinkSheet = true
                    } label: {
                        Label("打开链接", systemImage: "link")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showImporter = true
                    } label: {
                        Label("导入", systemImage: "square.and.arrow.down")
                    }
                }
            }
            .onAppear {
                refreshAuthAndPhotos()
                sandboxItems = store.sandboxVideos()
            }
            .fileImporter(isPresented: $showImporter,
                          allowedContentTypes: Self.importContentTypes,
                          allowsMultipleSelection: true) { result in
                handleImport(result)
            }
            .sheet(isPresented: $showLinkSheet) {
                LinkSheet { item, bookmark in
                    if bookmark, case .remote(let url) = item.source {
                        store.addBookmark(title: item.title, url: url)
                    }
                    playing = PlayingContext(items: [item], index: 0)
                }
            }
            .fullScreenCover(item: $playing) { context in
                PlayerView(items: context.items, startIndex: context.index, store: store)
            }
            .alert("提示", isPresented: Binding(
                get: { alertMessage != nil },
                set: { if !$0 { alertMessage = nil } }
            )) {
                Button("好", role: .cancel) {}
            } message: {
                Text(alertMessage ?? "")
            }
        }
    }

    // MARK: - 相册

    private var photoSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionHeader("相册视频", systemImage: "photo.on.rectangle")
            switch authStatus {
            case .authorized, .limited:
                if filteredPhotoAssets.isEmpty {
                    Text(searchText.isEmpty ? "相册里没有视频。" : "没有匹配的视频。")
                        .foregroundStyle(.secondary)
                } else {
                    LazyVGrid(columns: columns, spacing: 10) {
                        ForEach(filteredPhotoAssets, id: \.localIdentifier) { asset in
                            PhotoThumbnailCell(asset: asset)
                                .onTapGesture {
                                    playPhoto(asset)
                                }
                        }
                    }
                }
                if authStatus == .limited {
                    Text("当前只授权了选中的照片，可在系统设置中改为全部照片。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            case .notDetermined:
                Button("授权访问相册") {
                    requestPhotoAccess()
                }
                .buttonStyle(.borderedProminent)
            default:
                VStack(alignment: .leading, spacing: 8) {
                    Text("相册权限未开启，无法列出相册视频。")
                        .foregroundStyle(.secondary)
                    Button("去系统设置开启") {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
    }

    private var filteredPhotoAssets: [PHAsset] {
        guard !searchText.isEmpty else { return photoAssets }
        return photoAssets.filter {
            photoTitle($0).localizedCaseInsensitiveContains(searchText)
        }
    }

    private func photoTitle(_ asset: PHAsset) -> String {
        if let filename = PHAssetResource.assetResources(for: asset).first?.originalFilename {
            return (filename as NSString).deletingPathExtension
        }
        return "相册视频"
    }

    private func playPhoto(_ asset: PHAsset) {
        let items = filteredPhotoAssets.map {
            MediaItem(source: .photo(localIdentifier: $0.localIdentifier), title: photoTitle($0))
        }
        let index = filteredPhotoAssets.firstIndex { $0.localIdentifier == asset.localIdentifier } ?? 0
        playing = PlayingContext(items: items, index: index)
    }

    private func refreshAuthAndPhotos() {
        authStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if authStatus == .authorized || authStatus == .limited {
            fetchPhotos()
        }
    }

    private func requestPhotoAccess() {
        PHPhotoLibrary.requestAuthorization(for: .readWrite) { status in
            DispatchQueue.main.async {
                authStatus = status
                if status == .authorized || status == .limited {
                    fetchPhotos()
                }
            }
        }
    }

    private func fetchPhotos() {
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        options.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.video.rawValue)
        let result = PHAsset.fetchAssets(with: .video, options: options)
        var assets: [PHAsset] = []
        result.enumerateObjects { asset, _, _ in
            assets.append(asset)
        }
        photoAssets = assets
    }

    // MARK: - 已导入

    private var sandboxSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionHeader("已导入", systemImage: "folder")
            if filteredSandboxItems.isEmpty {
                Text("还没有导入的视频。点右上角导入，或打开在线链接播放。")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(filteredSandboxItems) { item in
                    Button {
                        let index = filteredSandboxItems.firstIndex { $0.id == item.id } ?? 0
                        playing = PlayingContext(items: filteredSandboxItems, index: index)
                    } label: {
                        HStack {
                            Image(systemName: "film")
                            Text(item.title).lineLimit(1)
                            Spacer()
                            Image(systemName: "play.circle")
                        }
                        .padding(.vertical, 6)
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button(role: .destructive) {
                            if case .sandbox(let filename) = item.source {
                                store.deleteSandboxFile(filename: filename)
                                sandboxItems = store.sandboxVideos()
                            }
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                    Divider()
                }
            }
        }
    }

    private var filteredSandboxItems: [MediaItem] {
        guard !searchText.isEmpty else { return sandboxItems }
        return sandboxItems.filter { $0.title.localizedCaseInsensitiveContains(searchText) }
    }

    private func handleImport(_ result: Result<[URL], Error>) {
        guard case .success(let urls) = result else { return }
        var errors: [String] = []
        var subtitleCount = 0
        for url in urls {
            do {
                _ = try store.importFile(from: url)
                if MediaFormats.subtitles.contains(url.pathExtension.lowercased()) {
                    subtitleCount += 1
                }
            } catch {
                errors.append(error.localizedDescription)
            }
        }
        sandboxItems = store.sandboxVideos()
        if !errors.isEmpty {
            alertMessage = errors.joined(separator: "\n")
        } else if subtitleCount > 0 {
            alertMessage = "字幕已导入，播放同名视频时会自动加载。"
        }
    }

    // MARK: - 链接收藏

    private var bookmarkSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionHeader("链接收藏", systemImage: "bookmark")
            if store.bookmarks.isEmpty {
                Text("还没有收藏的链接。点右上角「打开链接」可播放或收藏局域网/在线视频地址。")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(store.bookmarks) { bookmark in
                    Button {
                        let items = store.bookmarks.map(\.mediaItem)
                        let index = store.bookmarks.firstIndex { $0.id == bookmark.id } ?? 0
                        playing = PlayingContext(items: items, index: index)
                    } label: {
                        HStack {
                            Image(systemName: "link")
                            VStack(alignment: .leading, spacing: 2) {
                                Text(bookmark.title).lineLimit(1)
                                Text(bookmark.url)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Image(systemName: "play.circle")
                        }
                        .padding(.vertical, 6)
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button(role: .destructive) {
                            store.removeBookmark(bookmark)
                        } label: {
                            Label("删除收藏", systemImage: "trash")
                        }
                    }
                    Divider()
                }
            }
        }
    }

    private func sectionHeader(_ title: String, systemImage: String) -> some View {
        Label(title, systemImage: systemImage)
            .font(.headline)
    }
}

// MARK: - 相册缩略图

struct PhotoThumbnailCell: View {
    let asset: PHAsset
    @State private var image: UIImage?
    @State private var requestID: PHImageRequestID = PHInvalidImageRequestID

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            Group {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                } else {
                    Color.gray.opacity(0.25)
                        .overlay { Image(systemName: "film").foregroundStyle(.secondary) }
                }
            }
            .frame(height: 76)
            .clipped()
            .clipShape(RoundedRectangle(cornerRadius: 8))

            Text(formatTime(asset.duration))
                .font(.caption2.monospacedDigit())
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(.black.opacity(0.6), in: Capsule())
                .foregroundStyle(.white)
                .padding(5)
        }
        .onAppear(perform: loadThumbnail)
        .onDisappear {
            if requestID != PHInvalidImageRequestID {
                PHImageManager.default().cancelImageRequest(requestID)
            }
        }
    }

    private func loadThumbnail() {
        let options = PHImageRequestOptions()
        options.deliveryMode = .opportunistic
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = true
        requestID = PHImageManager.default().requestImage(
            for: asset,
            targetSize: CGSize(width: 320, height: 240),
            contentMode: .aspectFill,
            options: options
        ) { result, _ in
            if let result {
                DispatchQueue.main.async { image = result }
            }
        }
    }
}

// MARK: - 打开链接

struct LinkSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var urlText = ""
    @State private var titleText = ""
    @State private var errorText: String?
    var onPlay: (MediaItem, Bool) -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section("视频链接") {
                    TextField("http://192.168.1.x:端口/视频.mkv", text: $urlText)
                        .keyboardType(.URL)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    TextField("名称（可选）", text: $titleText)
                }
                if let errorText {
                    Section {
                        Text(errorText).foregroundStyle(.red)
                    }
                }
                Section {
                    Button("播放") { submit(bookmark: false) }
                    Button("收藏并播放") { submit(bookmark: true) }
                }
            }
            .navigationTitle("打开链接")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
        }
    }

    private func submit(bookmark: Bool) {
        let trimmed = urlText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            errorText = "链接不正确，请填 http:// 或 https:// 开头的视频地址。"
            return
        }
        let title = titleText.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = url.deletingPathExtension().lastPathComponent
        let item = MediaItem(source: .remote(url: trimmed),
                             title: title.isEmpty ? (fallback.isEmpty ? "在线视频" : fallback) : title)
        dismiss()
        onPlay(item, bookmark)
    }
}
