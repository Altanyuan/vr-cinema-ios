import CoreGraphics
import Foundation
import ImageIO
import Photos

/// 图片幻灯引擎（需求文档三期 §3.6）：相册/导入图片上巨幕，
/// 自动播放、淡入淡出过渡、Ken Burns 缓慢缩放平移、预加载下一张。
/// 与视频引擎共用 Metal 渲染管线（FrameProviding），普通巨幕 /
/// 180° / 360° 全景 / 转3D（静图只推理一次深度）都走同一条路。
@MainActor
final class PhotoEngine: ObservableObject, FrameProviding {
    struct LoadedImage {
        var buffer: CVPixelBuffer
        var size: CGSize
    }

    let items: [PhotoItem]
    @Published private(set) var index: Int
    /// 已真正显示出来的下标（加载完成才变，模式自动判断看它）。
    @Published private(set) var displayedIndex: Int
    @Published var isPlaying = true
    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var currentSize: CGSize = .zero

    /// 自动播放间隔（秒），视图从设置同步进来。
    @Published var interval: Double = 5
    var kenBurnsOn = true

    private var current: LoadedImage?
    private var previousImage: LoadedImage?
    private var transitionStart: Date?
    private var cache: [String: LoadedImage] = [:]
    private var cacheOrder: [String] = []
    private var loadToken = 0
    private var timer: Timer?
    private var lastAdvance = Date()
    private var kenBurnsProgress: Double = 0
    private var lastFrameTime = Date()

    private static let fadeDuration: TimeInterval = 0.6
    /// 纹理降采样上限：长边 4096，巨幕上足够锐利，内存可控
    /// （单张 BGRA 约 50MB，缓存最多 3 张：上一张/当前/预加载）。
    private static let maxPixelSize = 4096
    private static let cacheLimit = 3

    init(items: [PhotoItem], startIndex: Int) {
        self.items = items
        let clamped = min(max(startIndex, 0), max(items.count - 1, 0))
        index = clamped
        displayedIndex = clamped
    }

    var currentItem: PhotoItem? {
        items.indices.contains(index) ? items[index] : nil
    }

    var count: Int { items.count }

    // MARK: - 生命周期

    func start() {
        load(index: index)
        timer?.invalidate()
        let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func teardown() {
        timer?.invalidate()
        timer = nil
        loadToken += 1
    }

    private func tick() {
        guard isPlaying, current != nil, !isLoading, items.count > 1 else { return }
        if Date().timeIntervalSince(lastAdvance) >= interval {
            next()
        }
    }

    // MARK: - 导航

    func next() {
        guard !items.isEmpty else { return }
        go(to: (index + 1) % items.count)
    }

    func previous() {
        guard !items.isEmpty else { return }
        go(to: (index - 1 + items.count) % items.count)
    }

    func togglePlay() {
        isPlaying.toggle()
        if isPlaying {
            // 恢复播放重新计时，不立刻跳图
            lastAdvance = Date()
        }
    }

    private func go(to newIndex: Int) {
        index = newIndex
        load(index: newIndex)
    }

    // MARK: - 加载

    private func load(index target: Int) {
        guard items.indices.contains(target) else { return }
        let item = items[target]
        if let cached = cache[item.id] {
            display(cached, at: target)
            return
        }
        isLoading = true
        errorMessage = nil
        loadToken += 1
        let token = loadToken
        Task { [weak self] in
            let loaded = await Self.decode(item: item)
            guard let self, token == self.loadToken else { return }
            self.isLoading = false
            if let loaded {
                self.storeInCache(loaded, for: item.id)
                self.display(loaded, at: target)
            } else {
                self.errorMessage = "这张图片打不开（格式不支持或文件已损坏）。"
            }
        }
    }

    private func display(_ image: LoadedImage, at target: Int) {
        if let current, current.buffer !== image.buffer {
            previousImage = current
            transitionStart = Date()
        } else {
            previousImage = nil
            transitionStart = nil
        }
        current = image
        currentSize = image.size
        displayedIndex = target
        kenBurnsProgress = 0
        lastAdvance = Date()
        preloadNext(after: target)
    }

    private func preloadNext(after target: Int) {
        guard items.count > 1 else { return }
        let nextIndex = (target + 1) % items.count
        let item = items[nextIndex]
        guard cache[item.id] == nil else { return }
        Task { [weak self] in
            let loaded = await Self.decode(item: item)
            guard let self, let loaded else { return }
            self.storeInCache(loaded, for: item.id)
        }
    }

    private func storeInCache(_ image: LoadedImage, for id: String) {
        cache[id] = image
        cacheOrder.removeAll { $0 == id }
        cacheOrder.append(id)
        while cacheOrder.count > Self.cacheLimit {
            let evicted = cacheOrder.removeFirst()
            // 当前显示与淡入中的上一张不淘汰
            if cache[evicted]?.buffer === current?.buffer
                || cache[evicted]?.buffer === previousImage?.buffer {
                cacheOrder.append(evicted)
                break
            }
            cache.removeValue(forKey: evicted)
        }
    }

    // MARK: - FrameProviding

    var frameSize: CGSize {
        if currentSize.width > 0 { return currentSize }
        if let size = currentItem?.pixelSize, size.width > 0 { return size }
        return CGSize(width: 16, height: 9)
    }

    var isStaticImage: Bool { true }

    func frameSnapshot() -> FrameSnapshot {
        let now = Date()
        let dt = min(now.timeIntervalSince(lastFrameTime), 0.1)
        lastFrameTime = now

        var fade: Float = 1
        if let transitionStart, previousImage != nil {
            let elapsed = now.timeIntervalSince(transitionStart)
            fade = Float(min(max(elapsed / Self.fadeDuration, 0), 1))
            if fade >= 1 {
                previousImage = nil
                self.transitionStart = nil
            }
        }

        // Ken Burns：仅自动播放时推进，暂停冻结在当前构图；
        // 奇偶张交替推近/拉远与平移方向，避免单调。
        if isPlaying, kenBurnsOn, current != nil {
            kenBurnsProgress = min(kenBurnsProgress + dt / max(interval, 1), 1)
        }
        var zoom: Float = 1
        var offset = SIMD2<Float>.zero
        if kenBurnsOn {
            let p = kenBurnsProgress
            let eased = p * p * (3 - 2 * p)
            if displayedIndex % 2 == 0 {
                zoom = Float(1 - 0.08 * eased)
                offset = SIMD2<Float>(Float(0.024 * (eased - 0.5)),
                                      Float(-0.014 * (eased - 0.5)))
            } else {
                zoom = Float(0.92 + 0.08 * eased)
                offset = SIMD2<Float>(Float(-0.024 * (eased - 0.5)),
                                      Float(0.014 * (eased - 0.5)))
            }
        }

        let previousAspect: Float
        if let previousImage, previousImage.size.height > 0 {
            previousAspect = Float(previousImage.size.width / previousImage.size.height)
        } else {
            previousAspect = Float(frameSize.width / max(frameSize.height, 1))
        }
        return FrameSnapshot(current: current?.buffer,
                             previous: previousImage?.buffer,
                             fade: fade,
                             kenBurnsZoom: zoom,
                             kenBurnsOffset: offset,
                             previousAspect: previousAspect)
    }

    // MARK: - 解码（后台）

    /// 相册走 PHImageManager 拿原始数据（iCloud 原图允许联网拉取），
    /// 沙盒读文件；统一 ImageIO 降采样解码（JPG/PNG/HEIC/WebP），
    /// 应用 EXIF 方向，转 BGRA CVPixelBuffer 喂 Metal。
    private nonisolated static func decode(item: PhotoItem) async -> LoadedImage? {
        let data: Data?
        switch item.source {
        case .photo(let identifier):
            data = await photoData(localIdentifier: identifier)
        case .sandbox(let filename):
            let documents = FileManager.default.urls(
                for: .documentDirectory, in: .userDomainMask)[0]
            let url = documents.appendingPathComponent("Pictures", isDirectory: true)
                .appendingPathComponent(filename)
            data = try? Data(contentsOf: url)
        }
        guard let data,
              let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(
            source, 0, options as CFDictionary) else { return nil }
        return pixelBuffer(from: cgImage)
    }

    private nonisolated static func photoData(localIdentifier: String) async -> Data? {
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier],
                                         options: nil)
        guard let asset = assets.firstObject else { return nil }
        let options = PHImageRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.isNetworkAccessAllowed = true
        options.version = .current
        return await withCheckedContinuation { continuation in
            PHImageManager.default().requestImageDataAndOrientation(
                for: asset, options: options) { data, _, _, _ in
                continuation.resume(returning: data)
            }
        }
    }

    private nonisolated static func pixelBuffer(from image: CGImage) -> LoadedImage? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }
        let attrs: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height,
                                         kCVPixelFormatType_32BGRA,
                                         attrs as CFDictionary, &buffer)
        guard status == kCVReturnSuccess, let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer),
              let context = CGContext(
                data: base, width: width, height: height,
                bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                    | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return LoadedImage(buffer: buffer,
                           size: CGSize(width: width, height: height))
    }
}
