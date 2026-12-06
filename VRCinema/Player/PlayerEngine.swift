import AVFoundation
import CoreVideo
import Photos
import SwiftUI

/// 播放引擎：双后端。
/// - AVFoundation：MP4/MOV/m4v/HLS/相册系统硬解，AVPlayerItemVideoOutput 出帧。
/// - FFmpeg（M2）：MKV/AVI/WMV/FLV/RMVB/TS/WebM 等全格式，H.264/HEVC 走
///   VideoToolbox 硬解、其余软解，帧统一转 BGRA CVPixelBuffer。
/// 两条后端都通过 currentPixelBuffer() 给 Metal 渲染器供帧，五种 VR 模式 /
/// 眼镜分屏 / 陀螺仪共用同一条管线。AVFoundation 播放失败时自动兜底 FFmpeg。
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
    /// M2：音轨/内嵌字幕轨与当前选择（播放页菜单）。
    @Published var audioTracks: [MediaTrackInfo] = []
    @Published var subtitleTracks: [MediaTrackInfo] = []
    @Published var selectedAudioID: Int?
    @Published var selectedSubtitleID: Int?
    /// FFmpeg 内嵌字幕 cue（随扫描/播放逐步补全）。
    @Published var embeddedCues: [SubtitleTrack.Cue] = []
    /// AVFoundation 内嵌字幕当前文字（legible output）。
    @Published var embeddedSubtitleText: String?
    @Published var usingFFmpeg = false
    @Published var toastMessage: String?
    /// 统一音量 0–1，AVPlayer 与 FFmpeg 后端共用，切换集数/后端不丢。
    @Published var volume: Double = 1.0

    let items: [MediaItem]
    private let store: LibraryStore
    private let player = AVPlayer()
    private let videoOutput: AVPlayerItemVideoOutput
    private var currentItem: AVPlayerItem?
    private var statusObservation: NSKeyValueObservation?
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var legibleOutput: AVPlayerItemLegibleOutput?
    private var legibleDelegate: LegibleDelegate?
    private var ffmpeg: FFmpegBackend?
    private var ffmpegTimer: Timer?
    private var lastSaveTime: Double = -10
    private var pendingResume: Double?
    private var loadGeneration = 0
    private var triedFFmpegFallback = false
    private var currentURLString: String?
    private var currentIsRemote = false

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
                guard let self, !self.usingFFmpeg else { return }
                self.handleTimeUpdate(time.seconds)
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
        teardownBackends()
        currentIndex = index
        loadGeneration += 1
        let generation = loadGeneration
        isReady = false
        errorMessage = nil
        currentTime = 0
        duration = 0
        videoSize = .zero
        lastSaveTime = -10
        triedFFmpegFallback = false
        audioTracks = []
        subtitleTracks = []
        selectedAudioID = nil
        selectedSubtitleID = nil
        embeddedCues = []
        embeddedSubtitleText = nil
        usingFFmpeg = false
        currentURLString = nil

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
            currentURLString = url.path
            currentIsRemote = false
            if media.prefersFFmpeg {
                startFFmpeg(urlString: url.path, isRemote: false,
                            generation: generation, autoplay: autoplay)
            } else {
                attach(item: AVPlayerItem(url: url), generation: generation, autoplay: autoplay)
            }
        case .remote(let urlString):
            guard let url = URL(string: urlString) else {
                errorMessage = "链接格式不正确。"
                return
            }
            currentURLString = urlString
            currentIsRemote = true
            if media.prefersFFmpeg {
                startFFmpeg(urlString: urlString, isRemote: true,
                            generation: generation, autoplay: autoplay)
            } else {
                attach(item: AVPlayerItem(url: url), generation: generation, autoplay: autoplay)
            }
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
        if case .photo = media.source { return nil }
        let ext = media.fileExtension
        if ext.isEmpty { return nil } // 无扩展名直链交给后端探测
        if MediaFormats.isSupportedVideo(extension: ext) { return nil }
        return "暂不支持 .\(ext) 格式。支持 MP4/MOV/MKV/AVI/WMV/FLV/RMVB/TS/WebM 等常见格式。"
    }

    // MARK: - FFmpeg 后端

    private func startFFmpeg(urlString: String, isRemote: Bool,
                             generation: Int, autoplay: Bool) {
        usingFFmpeg = true
        triedFFmpegFallback = true
        let backend = FFmpegBackend(urlString: urlString, isRemote: isRemote,
                                    initialPosition: pendingResume ?? 0,
                                    rate: desiredRate)
        pendingResume = nil
        ffmpeg = backend
        backend.onReady = { [weak self] info in
            Task { @MainActor in
                guard let self, self.loadGeneration == generation else { return }
                self.duration = info.duration
                self.videoSize = info.videoSize
                self.audioTracks = info.audioTracks
                self.subtitleTracks = info.subtitleTracks
                self.selectedAudioID = info.selectedAudioID
                self.selectedSubtitleID = info.selectedSubtitleID
                self.isReady = true
            }
        }
        backend.onError = { [weak self] message in
            Task { @MainActor in
                guard let self, self.loadGeneration == generation else { return }
                self.isReady = false
                self.isPlaying = false
                self.errorMessage = message
            }
        }
        backend.onWarning = { [weak self] message in
            Task { @MainActor in
                guard let self, self.loadGeneration == generation else { return }
                self.toastMessage = message
            }
        }
        backend.onCues = { [weak self] cues in
            Task { @MainActor in
                guard let self, self.loadGeneration == generation else { return }
                self.embeddedCues = cues
            }
        }
        backend.setVolume(volume)
        isPlaying = autoplay
        backend.start(autoplay: autoplay)
        ffmpegTimer?.invalidate()
        ffmpegTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.usingFFmpeg, let backend = self.ffmpeg else { return }
                self.handleTimeUpdate(backend.currentTime())
                if backend.checkEnded() {
                    self.handlePlaybackEnded()
                }
            }
        }
    }

    // MARK: - AVFoundation 后端

    private func attach(item: AVPlayerItem, generation: Int, autoplay: Bool) {
        if let old = currentItem {
            old.remove(videoOutput)
            if let legibleOutput { old.remove(legibleOutput) }
        }
        currentItem = item
        player.volume = Float(volume)
        item.add(videoOutput)
        let legible = AVPlayerItemLegibleOutput()
        let delegate = LegibleDelegate { [weak self] text in
            Task { @MainActor in
                guard let self, self.loadGeneration == generation else { return }
                self.embeddedSubtitleText = text
            }
        }
        legible.setDelegate(delegate, queue: .main)
        legibleOutput = legible
        legibleDelegate = delegate
        item.add(legible)
        player.replaceCurrentItem(with: item)

        statusObservation?.invalidate()
        statusObservation = item.observe(\.status, options: [.new]) { [weak self] observed, _ in
            Task { @MainActor in
                guard let self, self.loadGeneration == generation else { return }
                switch observed.status {
                case .readyToPlay:
                    self.isReady = true
                    self.refreshDurationAndSize(item: observed, generation: generation)
                    self.refreshAVTracks(item: observed, generation: generation)
                    if let resume = self.pendingResume {
                        self.pendingResume = nil
                        self.seek(to: resume)
                    }
                    if autoplay { self.play() }
                case .failed:
                    // 系统播放器打不开（如 MP4 里装 VP9/AC3 之外编码）→ FFmpeg 兜底
                    if !self.triedFFmpegFallback, let urlString = self.currentURLString {
                        self.toastMessage = "系统解码失败，切换全格式引擎…"
                        self.player.pause()
                        self.startFFmpeg(urlString: urlString,
                                         isRemote: self.currentIsRemote,
                                         generation: generation, autoplay: autoplay)
                    } else {
                        self.isReady = false
                        self.isPlaying = false
                        let detail = observed.error?.localizedDescription ?? "未知错误"
                        self.errorMessage = "播放失败：\(detail)"
                    }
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
                guard let self, !self.usingFFmpeg else { return }
                self.handlePlaybackEnded()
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

    /// AVFoundation 音轨/字幕轨（media selection group）→ 统一轨道模型。
    private func refreshAVTracks(item: AVPlayerItem, generation: Int) {
        let asset = item.asset
        Task { @MainActor in
            func infos(for characteristic: AVMediaCharacteristic) async -> [MediaTrackInfo] {
                guard let group = try? await asset.loadMediaSelectionGroup(for: characteristic) else { return [] }
                return group.options.enumerated().map { index, option in
                    MediaTrackInfo(
                        id: index,
                        title: option.displayName,
                        language: option.extendedLanguageTag,
                        codec: "",
                        isDefault: group.defaultOption == option)
                }
            }
            let audios = await infos(for: .audible)
            let subtitles = await infos(for: .legible)
            guard loadGeneration == generation, !usingFFmpeg else { return }
            audioTracks = audios
            subtitleTracks = subtitles
            if let group = try? await asset.loadMediaSelectionGroup(for: .audible),
               let selected = item.currentMediaSelection.selectedMediaOption(in: group) {
                selectedAudioID = group.options.firstIndex(of: selected)
            }
            if let group = try? await asset.loadMediaSelectionGroup(for: .legible),
               let selected = item.currentMediaSelection.selectedMediaOption(in: group) {
                selectedSubtitleID = group.options.firstIndex(of: selected)
            } else {
                selectedSubtitleID = nil
            }
        }
    }

    // MARK: - 轨道切换

    func selectAudioTrack(id: Int) {
        selectedAudioID = id
        if usingFFmpeg {
            ffmpeg?.selectAudio(streamIndex: id)
        } else if let item = currentItem {
            let asset = item.asset
            Task { @MainActor in
                if let group = try? await asset.loadMediaSelectionGroup(for: .audible),
                   group.options.indices.contains(id) {
                    item.select(group.options[id], in: group)
                }
            }
        }
    }

    func selectSubtitleTrack(id: Int?) {
        selectedSubtitleID = id
        if usingFFmpeg {
            embeddedCues = []
            ffmpeg?.selectSubtitle(streamIndex: id)
        } else if let item = currentItem {
            let asset = item.asset
            Task { @MainActor in
                if let group = try? await asset.loadMediaSelectionGroup(for: .legible) {
                    if let id, group.options.indices.contains(id) {
                        item.select(group.options[id], in: group)
                    } else {
                        item.select(nil, in: group)
                        embeddedSubtitleText = nil
                    }
                }
            }
        }
    }

    // MARK: - 控制

    func play() {
        if usingFFmpeg {
            ffmpeg?.play()
        } else {
            player.rate = Float(desiredRate)
        }
        isPlaying = true
    }

    func pause() {
        if usingFFmpeg {
            ffmpeg?.pause()
        } else {
            player.pause()
        }
        isPlaying = false
        saveProgress()
    }

    func togglePlay() {
        if isPlaying { pause() } else { play() }
    }

    func seek(to seconds: Double) {
        let target = max(0, min(seconds, duration > 0 ? duration : seconds))
        currentTime = target
        if usingFFmpeg {
            ffmpeg?.seek(to: target)
        } else {
            player.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                        toleranceBefore: .zero, toleranceAfter: .zero)
        }
    }

    func seek(by delta: Double) {
        seek(to: currentTime + delta)
    }

    func setVolume(_ newVolume: Double) {
        volume = min(max(newVolume, 0), 1)
        player.volume = Float(volume)
        ffmpeg?.setVolume(volume)
    }

    func setRate(_ rate: Double) {
        desiredRate = rate
        if usingFFmpeg {
            ffmpeg?.setRate(rate)
        } else if isPlaying {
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

    private func teardownBackends() {
        ffmpegTimer?.invalidate()
        ffmpegTimer = nil
        ffmpeg?.teardown()
        ffmpeg = nil
        player.pause()
        statusObservation?.invalidate()
        statusObservation = nil
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        if let currentItem {
            currentItem.remove(videoOutput)
            if let legibleOutput { currentItem.remove(legibleOutput) }
        }
        currentItem = nil
        legibleOutput = nil
        legibleDelegate = nil
        player.replaceCurrentItem(with: nil)
    }

    func teardown() {
        saveProgress()
        teardownBackends()
        isPlaying = false
        if let timeObserver {
            player.removeTimeObserver(timeObserver)
            self.timeObserver = nil
        }
    }

    // MARK: - 帧输出

    func currentPixelBuffer() -> CVPixelBuffer? {
        if usingFFmpeg {
            return ffmpeg?.currentPixelBuffer()
        }
        guard currentItem != nil else { return nil }
        let itemTime = videoOutput.itemTime(forHostTime: CACurrentMediaTime())
        guard videoOutput.hasNewPixelBuffer(forItemTime: itemTime) else { return nil }
        return videoOutput.copyPixelBuffer(forItemTime: itemTime, itemTimeForDisplay: nil)
    }

    // MARK: - 内部

    private func handleTimeUpdate(_ seconds: Double) {
        guard seconds.isFinite else { return }
        currentTime = seconds
        if !usingFFmpeg, duration <= 0, let itemDuration = currentItem?.duration.seconds,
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
            if usingFFmpeg { ffmpeg?.pause() }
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

/// AVFoundation 内嵌字幕文字回调。
private final class LegibleDelegate: NSObject, AVPlayerItemLegibleOutputPushDelegate {
    private let handler: (String?) -> Void
    init(handler: @escaping (String?) -> Void) {
        self.handler = handler
    }
    func legibleOutput(_ output: AVPlayerItemLegibleOutput,
                       didOutputAttributedStrings strings: [NSAttributedString],
                       nativeSampleBuffers: [CMSampleBuffer],
                       forItemTime itemTime: CMTime) {
        let text = strings.map { $0.string }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        handler(text.isEmpty ? nil : text)
    }
}
