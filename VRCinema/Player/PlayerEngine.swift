import AVFoundation
import CoreVideo
import Photos
import SwiftUI

/// 播放引擎：AVPlayer 硬解 + 视频帧输出给 Metal 渲染。
@MainActor
final class PlayerEngine: ObservableObject {
    @Published var isPlaying = false
    @Published var isReady = false
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
    @Published var desiredRate: Double = 1.0
    @Published var loopMode: LoopMode = .off
    @Published var errorMessage: String?
    @Published var videoSize: CGSize = .zero
    @Published var currentIndex: Int = 0

    let items: [MediaItem]
    private let store: LibraryStore
    private let player = AVPlayer()
    private let videoOutput: AVPlayerItemVideoOutput
    private var currentItem: AVPlayerItem?
    private var statusObservation: NSKeyValueObservation?
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var lastSaveTime: Double = -10
    private var pendingResume: Double?
    private var loadGeneration = 0

    var currentMediaItem: MediaItem {
        items[min(max(currentIndex, 0), items.count - 1)]
    }

    var hasNext: Bool { items.count > 1 }
    var hasPrevious: Bool { items.count > 1 }

    init(items: [MediaItem], startIndex: Int, store: LibraryStore) {
        self.items = items
        self.currentIndex = min(max(startIndex, 0), max(items.count - 1, 0))
        self.store = store
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        self.videoOutput = AVPlayerItemVideoOutput(pixelBufferAttributes: attributes)

        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)

        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.25, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            Task { @MainActor in
                self?.handleTimeUpdate(time.seconds)
            }
        }
    }

    // MARK: - 加载

    func start() {
        load(index: currentIndex, autoplay: true)
    }

    func load(index: Int, autoplay: Bool) {
        guard items.indices.contains(index) else { return }
        saveProgress()
        currentIndex = index
        loadGeneration += 1
        let generation = loadGeneration
        isReady = false
        errorMessage = nil
        currentTime = 0
        duration = 0
        videoSize = .zero
        lastSaveTime = -10

        let media = items[index]
        if let problem = formatProblem(for: media) {
            errorMessage = problem
            isPlaying = false
            return
        }

        // 断点续播位置
        if let record = store.historyRecord(for: media),
           record.position > 5,
           record.duration <= 0 || record.position < record.duration - 10 {
            pendingResume = record.position
        } else {
            pendingResume = nil
        }

        switch media.source {
        case .sandbox(let filename):
            let url = LibraryStore.videosDirectory.appendingPathComponent(filename)
            guard FileManager.default.fileExists(atPath: url.path) else {
                errorMessage = "文件不存在，可能已被删除。"
                return
            }
            attach(item: AVPlayerItem(url: url), generation: generation, autoplay: autoplay)
        case .remote(let urlString):
            guard let url = URL(string: urlString) else {
                errorMessage = "链接格式不正确。"
                return
            }
            attach(item: AVPlayerItem(url: url), generation: generation, autoplay: autoplay)
        case .photo(let identifier):
            let assets = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil)
            guard let asset = assets.firstObject else {
                errorMessage = "相册中找不到这个视频，可能已被删除。"
                return
            }
            let options = PHVideoRequestOptions()
            options.isNetworkAccessAllowed = true
            options.deliveryMode = .automatic
            PHImageManager.default().requestAVAsset(forVideo: asset, options: options) { [weak self] avAsset, _, _ in
                Task { @MainActor in
                    guard let self, self.loadGeneration == generation else { return }
                    guard let avAsset else {
                        self.errorMessage = "读取相册视频失败（可能在 iCloud 中且网络不可用）。"
                        return
                    }
                    self.attach(item: AVPlayerItem(asset: avAsset),
                                generation: generation, autoplay: autoplay)
                }
            }
        }
    }

    private func formatProblem(for media: MediaItem) -> String? {
        let ext: String
        switch media.source {
        case .sandbox(let filename):
            ext = (filename as NSString).pathExtension.lowercased()
        case .remote(let urlString):
            ext = (URL(string: urlString)?.pathExtension ?? "").lowercased()
            if ext.isEmpty || ext == "m3u8" { return nil }
        case .photo:
            return nil
        }
        if ["mp4", "mov", "m4v"].contains(ext) { return nil }
        return "暂不支持 .\(ext) 格式，M1 仅支持 MP4 / MOV（MKV 等全格式在 M2）。"
    }

    private func attach(item: AVPlayerItem, generation: Int, autoplay: Bool) {
        if let old = currentItem {
            old.remove(videoOutput)
        }
        currentItem = item
        item.add(videoOutput)
        player.replaceCurrentItem(with: item)

        statusObservation?.invalidate()
        statusObservation = item.observe(\.status, options: [.new]) { [weak self] observed, _ in
            Task { @MainActor in
                guard let self, self.loadGeneration == generation else { return }
                switch observed.status {
                case .readyToPlay:
                    self.isReady = true
                    self.refreshDurationAndSize(item: observed, generation: generation)
                    if let resume = self.pendingResume {
                        self.pendingResume = nil
                        self.seek(to: resume)
                    }
                    if autoplay { self.play() }
                case .failed:
                    self.isReady = false
                    self.isPlaying = false
                    let detail = observed.error?.localizedDescription ?? "未知错误"
                    self.errorMessage = "播放失败：\(detail)"
                default:
                    break
                }
            }
        }

        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handlePlaybackEnded()
            }
        }
    }

    private func refreshDurationAndSize(item: AVPlayerItem, generation: Int) {
        let asset = item.asset
        Task { @MainActor in
            if let loadedDuration = try? await asset.load(.duration) {
                let seconds = loadedDuration.seconds
                if loadGeneration == generation, seconds.isFinite, seconds > 0 {
                    duration = seconds
                }
            }
            if let tracks = try? await asset.loadTracks(withMediaType: .video),
               let track = tracks.first,
               let naturalSize = try? await track.load(.naturalSize),
               let transform = try? await track.load(.preferredTransform) {
                let transformed = naturalSize.applying(transform)
                let size = CGSize(width: abs(transformed.width), height: abs(transformed.height))
                if loadGeneration == generation, size.width > 0, size.height > 0 {
                    videoSize = size
                }
            }
        }
    }

    // MARK: - 控制

    func play() {
        player.rate = Float(desiredRate)
        isPlaying = true
    }

    func pause() {
        player.pause()
        isPlaying = false
        saveProgress()
    }

    func togglePlay() {
        if isPlaying { pause() } else { play() }
    }

    func seek(to seconds: Double) {
        let target = max(0, min(seconds, duration > 0 ? duration : seconds))
        currentTime = target
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func seek(by delta: Double) {
        seek(to: currentTime + delta)
    }

    func setRate(_ rate: Double) {
        desiredRate = rate
        if isPlaying {
            player.rate = Float(rate)
        }
    }

    func next() {
        guard items.count > 1 else { return }
        load(index: (currentIndex + 1) % items.count, autoplay: true)
    }

    func previous() {
        guard items.count > 1 else { return }
        load(index: (currentIndex - 1 + items.count) % items.count, autoplay: true)
    }

    func teardown() {
        saveProgress()
        player.pause()
        isPlaying = false
        statusObservation?.invalidate()
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        if let timeObserver {
            player.removeTimeObserver(timeObserver)
            self.timeObserver = nil
        }
        if let currentItem {
            currentItem.remove(videoOutput)
        }
        player.replaceCurrentItem(with: nil)
    }

    // MARK: - 帧输出

    func currentPixelBuffer() -> CVPixelBuffer? {
        guard currentItem != nil else { return nil }
        let itemTime = videoOutput.itemTime(forHostTime: CACurrentMediaTime())
        guard videoOutput.hasNewPixelBuffer(forItemTime: itemTime) else { return nil }
        return videoOutput.copyPixelBuffer(forItemTime: itemTime, itemTimeForDisplay: nil)
    }

    // MARK: - 内部

    private func handleTimeUpdate(_ seconds: Double) {
        guard seconds.isFinite else { return }
        currentTime = seconds
        if duration <= 0, let itemDuration = currentItem?.duration.seconds,
           itemDuration.isFinite, itemDuration > 0 {
            duration = itemDuration
        }
        if isPlaying, seconds - lastSaveTime >= 5 {
            lastSaveTime = seconds
            saveProgress()
        }
    }

    private func handlePlaybackEnded() {
        switch loopMode {
        case .single:
            seek(to: 0)
            play()
        case .list:
            if items.count > 1 {
                next()
            } else {
                seek(to: 0)
                play()
            }
        case .off:
            isPlaying = false
            // 播完清断点：记录位置为时长，续播逻辑会忽略接近结尾的位置
            if duration > 0 {
                store.recordProgress(item: currentMediaItem,
                                     position: duration, duration: duration, mode: nil)
            }
        }
    }

    func saveProgress() {
        guard duration > 0, currentTime > 0 else { return }
        store.recordProgress(item: currentMediaItem,
                             position: currentTime, duration: duration, mode: nil)
    }
}
