import Accelerate
import CoreML
import Foundation
import Metal

/// 普通影片转 3D 的单目深度估计（需求文档三期）。
///
/// 模型：Depth Anything V2 Small 的 Apple 官方 Core ML 版
/// （DepthAnythingV2SmallF16，输入 image 518×392、输出 depth 灰度图，
/// 越亮越近）。权重许可证 Apache-2.0（仅 Small；Base/Large 为
/// CC-BY-NC-4.0，不使用）。模型文件不入仓，CI 按固定 revision 下载并
/// 校验 SHA-256 后打进 App（scripts/fetch-depth-model.sh），
/// 声明见 THIRD_PARTY_NOTICES.md。
///
/// 性能护栏：
/// - 仅在「转3D」模式开启时才加载模型；关闭即释放，零推理开销。
/// - 推理在后台串行队列限频运行（目标约 12fps），不阻塞渲染；
///   按实测推理耗时自适应拉长间隔（间隔 ≥ 2.2× 推理耗时）。
/// - thermalState serious 时降到约 6fps，critical 时约 3fps。
/// - 深度图做时间 EMA 平滑抑制闪烁；场景切换（帧间差过大）时重置。
/// - 模型缺失/加载失败时静默降级为普通双眼同图，不崩溃。
final class DepthEstimator: @unchecked Sendable {
    static let modelWidth = 518
    static let modelHeight = 392

    private let device: MTLDevice
    private let queue = DispatchQueue(label: "vrcinema.depth", qos: .userInitiated)
    private let lock = NSLock()

    // 以下状态由 lock 保护（渲染线程与推理队列共用）
    private var enabled = false
    private var generation = 0
    private var busy = false
    private var lastSubmitTime: TimeInterval = 0
    private var adaptiveInterval: TimeInterval = 1.0 / 12.0
    private var textures: [MTLTexture] = []
    private var currentTextureIndex = 0
    private var hasDepth = false

    // 以下仅在推理队列访问
    private var model: MLModel?
    private var modelLoadFailed = false
    private var inputBuffer: CVPixelBuffer?
    private var smoothed: [Float] = []
    private var writeIndex = 0

    init(device: MTLDevice) {
        self.device = device
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r8Unorm,
            width: Self.modelWidth,
            height: Self.modelHeight,
            mipmapped: false)
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared
        textures = (0..<2).compactMap { _ in device.makeTexture(descriptor: descriptor) }
    }

    /// 渲染线程每帧调用：开关切换时加载/释放模型。
    func setEnabled(_ on: Bool) {
        lock.lock()
        guard enabled != on else {
            lock.unlock()
            return
        }
        enabled = on
        generation += 1
        let gen = generation
        if !on {
            hasDepth = false
        }
        lock.unlock()
        if !on {
            queue.async { [weak self] in
                guard let self else { return }
                self.lock.lock()
                let stale = self.generation != gen
                self.lock.unlock()
                guard !stale else { return }
                // 关闭转3D：释放模型与平滑状态，回到零开销
                self.model = nil
                self.modelLoadFailed = false
                self.smoothed = []
                self.inputBuffer = nil
            }
        }
    }

    var isReady: Bool {
        lock.lock()
        defer { lock.unlock() }
        return enabled && hasDepth
    }

    /// 静图换图时重置：清掉上一张的深度与平滑状态，避免串图；
    /// generation 自增使在途推理结果作废。模型保持加载不释放。
    func resetDepth() {
        lock.lock()
        generation += 1
        hasDepth = false
        lastSubmitTime = 0
        lock.unlock()
        queue.async { [weak self] in
            self?.smoothed = []
        }
    }

    /// 当前深度纹理（r8Unorm，越亮越近）；无深度时返回 nil。
    func currentTexture() -> MTLTexture? {
        lock.lock()
        defer { lock.unlock() }
        guard enabled, hasDepth, !textures.isEmpty else { return nil }
        return textures[currentTextureIndex]
    }

    /// 渲染线程每帧调用（两条解码路径统一的 BGRA 帧）：
    /// 内部限频 + 防重入，绝大多数帧直接返回。
    /// 返回是否真正受理（静图只推理一次时靠它判断要不要重试）。
    @discardableResult
    func submit(pixelBuffer: CVPixelBuffer) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        guard enabled, !busy else {
            lock.unlock()
            return false
        }
        let interval = max(adaptiveInterval, thermalInterval())
        guard now - lastSubmitTime >= interval else {
            lock.unlock()
            return false
        }
        busy = true
        lastSubmitTime = now
        let gen = generation
        lock.unlock()

        queue.async { [weak self] in
            guard let self else { return }
            let start = ProcessInfo.processInfo.systemUptime
            self.runInference(pixelBuffer: pixelBuffer, generation: gen)
            let elapsed = ProcessInfo.processInfo.systemUptime - start
            self.lock.lock()
            self.busy = false
            // 自适应限频：推理越慢间隔越长，目标 15fps 上限、2fps 下限。
            // iPhone 11（A13）预期单帧约 60–100ms → 深度约 5–8fps；
            // 新机型约 25–35ms → 顶到 12–15fps。视频本身仍 60fps 渲染，
            // 深度图在两次推理之间复用 + EMA 平滑。
            self.adaptiveInterval = min(max(elapsed * 2.2, 1.0 / 15.0), 0.5)
            self.lock.unlock()
        }
        return true
    }

    private func thermalInterval() -> TimeInterval {
        switch ProcessInfo.processInfo.thermalState {
        case .serious:
            return 1.0 / 6.0
        case .critical:
            return 1.0 / 3.0
        default:
            return 1.0 / 12.0
        }
    }

    // MARK: - 推理（后台队列）

    private func runInference(pixelBuffer: CVPixelBuffer, generation gen: Int) {
        guard let model = loadModelIfNeeded(),
              let input = resizedInput(from: pixelBuffer) else { return }
        let provider: MLDictionaryFeatureProvider
        do {
            provider = try MLDictionaryFeatureProvider(dictionary: [
                "image": MLFeatureValue(pixelBuffer: input)
            ])
        } catch {
            return
        }
        guard let output = try? model.prediction(from: provider),
              let depthBuffer = output.featureValue(for: "depth")?.imageBufferValue,
              var depth = normalizedDepth(from: depthBuffer) else { return }

        lock.lock()
        let stale = generation != gen || !enabled
        lock.unlock()
        guard !stale else { return }

        // 时间 EMA 平滑；场景切换时整帧重置，避免旧场景深度拖影
        if smoothed.count == depth.count {
            var diffSum: Float = 0
            for i in stride(from: 0, to: depth.count, by: 16) {
                diffSum += abs(depth[i] - smoothed[i])
            }
            let meanDiff = diffSum / Float(max(depth.count / 16, 1))
            if meanDiff < 0.18 {
                let alpha: Float = 0.45
                for i in depth.indices {
                    smoothed[i] += (depth[i] - smoothed[i]) * alpha
                }
                depth = smoothed
            } else {
                smoothed = depth
            }
        } else {
            smoothed = depth
        }

        writeTexture(depth: depth)
    }

    private func loadModelIfNeeded() -> MLModel? {
        if let model { return model }
        guard !modelLoadFailed else { return nil }
        guard let url = Bundle.main.url(
            forResource: "DepthAnythingV2SmallF16", withExtension: "mlmodelc") else {
            modelLoadFailed = true
            return nil
        }
        let config = MLModelConfiguration()
        config.computeUnits = .all // 神经引擎优先，GPU/CPU 兜底
        config.allowLowPrecisionAccumulationOnGPU = true
        do {
            let loaded = try MLModel(contentsOf: url, configuration: config)
            model = loaded
            return loaded
        } catch {
            modelLoadFailed = true
            return nil
        }
    }

    /// 把任意尺寸 BGRA 帧拉伸到模型固定输入 518×392（vImage 行序直达，
    /// 无翻转歧义）。宽高比被拉伸没关系：深度图与原图同 UV 空间，
    /// shader 按同一 UV 采样 warp，几何对应关系不变。
    private func resizedInput(from pixelBuffer: CVPixelBuffer) -> CVPixelBuffer? {
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA
        else { return nil }
        if inputBuffer == nil {
            var created: CVPixelBuffer?
            let attrs: [String: Any] = [
                kCVPixelBufferIOSurfacePropertiesKey as String: [:],
                kCVPixelBufferMetalCompatibilityKey as String: true
            ]
            CVPixelBufferCreate(kCFAllocatorDefault,
                                Self.modelWidth, Self.modelHeight,
                                kCVPixelFormatType_32BGRA,
                                attrs as CFDictionary, &created)
            inputBuffer = created
        }
        guard let destination = inputBuffer else { return nil }

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        CVPixelBufferLockBaseAddress(destination, [])
        defer {
            CVPixelBufferUnlockBaseAddress(destination, [])
            CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly)
        }
        guard let srcBase = CVPixelBufferGetBaseAddress(pixelBuffer),
              let dstBase = CVPixelBufferGetBaseAddress(destination) else { return nil }
        var src = vImage_Buffer(
            data: srcBase,
            height: vImagePixelCount(CVPixelBufferGetHeight(pixelBuffer)),
            width: vImagePixelCount(CVPixelBufferGetWidth(pixelBuffer)),
            rowBytes: CVPixelBufferGetBytesPerRow(pixelBuffer))
        var dst = vImage_Buffer(
            data: dstBase,
            height: vImagePixelCount(Self.modelHeight),
            width: vImagePixelCount(Self.modelWidth),
            rowBytes: CVPixelBufferGetBytesPerRow(destination))
        let error = vImageScale_ARGB8888(&src, &dst, nil,
                                         vImage_Flags(kvImageHighQualityResampling))
        return error == kvImageNoError ? destination : nil
    }

    /// 深度输出归一化到 0...1（1 最近）。兼容灰度 8/16/32 位与 BGRA。
    private func normalizedDepth(from buffer: CVPixelBuffer) -> [Float]? {
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        guard width > 0, height > 0 else { return nil }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        let format = CVPixelBufferGetPixelFormatType(buffer)
        var values = [Float](repeating: 0, count: Self.modelWidth * Self.modelHeight)

        // 模型输出与输入同为 518×392；若尺寸不同按最近邻映射，防规格漂移
        func sample(_ read: (Int, Int) -> Float) {
            for y in 0..<Self.modelHeight {
                let sy = min(height - 1, y * height / Self.modelHeight)
                for x in 0..<Self.modelWidth {
                    let sx = min(width - 1, x * width / Self.modelWidth)
                    values[y * Self.modelWidth + x] = read(sx, sy)
                }
            }
        }

        switch format {
        case kCVPixelFormatType_OneComponent8:
            let bytes = base.assumingMemoryBound(to: UInt8.self)
            sample { x, y in Float(bytes[y * rowBytes + x]) / 255.0 }
        case kCVPixelFormatType_OneComponent16Half:
            let halves = base.assumingMemoryBound(to: UInt16.self)
            let stride = rowBytes / 2
            sample { x, y in Float(Float16(bitPattern: halves[y * stride + x])) }
            normalizeInPlace(&values)
        case kCVPixelFormatType_OneComponent32Float:
            let floats = base.assumingMemoryBound(to: Float.self)
            let stride = rowBytes / 4
            sample { x, y in floats[y * stride + x] }
            normalizeInPlace(&values)
        case kCVPixelFormatType_32BGRA:
            let bytes = base.assumingMemoryBound(to: UInt8.self)
            sample { x, y in Float(bytes[y * rowBytes + x * 4 + 1]) / 255.0 }
        default:
            return nil
        }
        return values
    }

    /// 浮点深度按采样分位近似归一化，避免极端值压扁整体对比。
    private func normalizeInPlace(_ values: inout [Float]) {
        var lo = Float.greatestFiniteMagnitude
        var hi = -Float.greatestFiniteMagnitude
        for i in stride(from: 0, to: values.count, by: 8) {
            lo = min(lo, values[i])
            hi = max(hi, values[i])
        }
        guard hi > lo else { return }
        let scale = 1.0 / (hi - lo)
        for i in values.indices {
            values[i] = min(max((values[i] - lo) * scale, 0), 1)
        }
    }

    private func writeTexture(depth: [Float]) {
        lock.lock()
        let textureCount = textures.count
        lock.unlock()
        guard textureCount > 0 else { return }
        // 双缓冲交替写，渲染线程读的纹理不被 CPU 同时改写
        writeIndex = (writeIndex + 1) % textureCount
        lock.lock()
        let texture = textures[writeIndex]
        lock.unlock()
        var bytes = [UInt8](repeating: 0, count: depth.count)
        for i in depth.indices {
            bytes[i] = UInt8(min(max(depth[i], 0), 1) * 255.0)
        }
        bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            texture.replace(
                region: MTLRegionMake2D(0, 0, Self.modelWidth, Self.modelHeight),
                mipmapLevel: 0,
                withBytes: base,
                bytesPerRow: Self.modelWidth)
        }
        lock.lock()
        currentTextureIndex = writeIndex
        hasDepth = true
        lock.unlock()
    }
}
