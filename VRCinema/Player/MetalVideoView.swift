import MetalKit
import SwiftUI
import simd

/// 渲染参数，播放页 UI 直接绑定，渲染器每帧读取。
@MainActor
final class RenderState: ObservableObject {
    @Published var mode: DisplayMode = .normal
    @Published var glasses: Bool = false
    @Published var swapEyes: Bool = false
    @Published var distortion: Bool = true
    @Published var ipd: Double = 0
    @Published var scale: Double = 1
    @Published var yOffset: Double = 0
    /// 虚拟巨幕场景（仅普通模式生效，纯黑保持原平面播放）。
    @Published var scene: VirtualScene = .black
    /// 虚拟巨幕宽度 / 距离（米），由播放页滑杆调节并持久化。
    @Published var screenSize: Double = 4.8
    @Published var screenDistance: Double = 4.2
    /// 转3D 立体强度（0–2，默认 1），调节面板滑杆并持久化。
    @Published var stereoStrength: Double = 1.0
    var dragYaw: Float = 0
    var dragPitch: Float = 0

    /// 重置画面：回到当前场景的对齐默认大小/距离（影院盖住原银幕等）。
    func resetView(scene: VirtualScene = .black) {
        dragYaw = 0
        dragPitch = 0
        scale = 1
        yOffset = 0
        screenSize = scene.defaultScreenSize
        screenDistance = scene.defaultScreenDistance
    }
}

/// 与 Shaders.metal 中 Uniforms 布局一致。
struct RenderUniforms {
    var headQuat: SIMD4<Float> = SIMD4<Float>(0, 0, 0, 1)
    /// 视频平均色（rgb）与环境光强度（w），场景模式下由渲染器低频采样。
    var ambientColor: SIMD4<Float> = SIMD4<Float>(0.25, 0.28, 0.35, 0.35)
    var drag: SIMD2<Float> = SIMD2<Float>(0, 0)
    var ipd: Float = 0
    var scale: Float = 1
    var yOffset: Float = 0
    var videoAspect: Float = 16.0 / 9.0
    var viewAspect: Float = 2.0
    var screenSize: Float = 4.8
    var screenDistance: Float = 4.2
    var mode: Int32 = 0
    var eyeMode: Int32 = 0
    var swapEyes: Int32 = 0
    var distortion: Int32 = 1
    var landscapeFlip: Int32 = 0
    var scene: Int32 = 0
    /// 真实环境照片淡入进度（0=程序化兜底，1=照片 skybox）。
    var environmentFade: Float = 0
    var stereoStrength: Float = 1
    var convert3D: Int32 = 0
    var depthReady: Int32 = 0
    var pad2: Int32 = 0
    /// 图片幻灯过渡：x 淡入进度 y Ken Burns 缩放 zw 平移偏移。
    var transition: SIMD4<Float> = SIMD4<Float>(1, 1, 0, 0)
    /// x 上一张图宽高比；其余保留。
    var extra: SIMD4<Float> = SIMD4<Float>(16.0 / 9.0, 0, 0, 0)
    /// 烧录黑边裁剪矩形（UV，x0/y0 左上、x1/y1 右下，y 向下），
    /// (0,0,1,1) 为不裁剪。竖屏容器里 letterbox 的横屏视频靠它
    /// 把画面区裁出来，巨幕按画面比例生成而不是按容器比例成竖条。
    var cropRect: SIMD4<Float> = SIMD4<Float>(0, 0, 1, 1)
}

/// 一帧的渲染输入：当前帧 + 幻灯淡入的上一帧与过渡参数。
struct FrameSnapshot {
    var current: CVPixelBuffer?
    var previous: CVPixelBuffer?
    var fade: Float = 1
    var kenBurnsZoom: Float = 1
    var kenBurnsOffset: SIMD2<Float> = .zero
    var previousAspect: Float = 16.0 / 9.0
}

/// 帧源抽象：视频引擎与图片幻灯引擎共用同一 Metal 渲染管线
/// （五种 VR 模式 / 转3D / 虚拟巨幕 / 眼镜分屏 / 陀螺仪）。
@MainActor
protocol FrameProviding: AnyObject {
    func frameSnapshot() -> FrameSnapshot
    var frameSize: CGSize { get }
    /// 静图源：同一帧不重复做深度推理，换图时重置深度。
    var isStaticImage: Bool { get }
}

extension PlayerEngine: FrameProviding {
    func frameSnapshot() -> FrameSnapshot {
        FrameSnapshot(current: currentPixelBuffer())
    }
    var frameSize: CGSize { videoSize }
    var isStaticImage: Bool { false }
}

/// 真实 360° 环境照片纹理（Poly Haven CC0，CI 下载后随 App 打包）。
/// 只保留当前场景一张 6144×3072 纹理（含 mip 约 100MB），切场景时
/// 异步加载新图、期间 shader 继续用程序化场景兜底，加载完成再淡入；
/// 加载失败则本会话内保持程序化场景，不逐帧重试。
@MainActor
final class EnvironmentTextureStore {
    static let shared = EnvironmentTextureStore()

    private var currentScene: VirtualScene?
    private var currentTexture: MTLTexture?
    private var loadingScene: VirtualScene?
    private var failedScenes: Set<VirtualScene> = []
    private var loadedAt: Date?

    private init() {}

    func texture(for scene: VirtualScene,
                 device: MTLDevice) -> (texture: MTLTexture?, fade: Float) {
        guard scene != .black else { return (nil, 0) }
        if currentScene == scene, let currentTexture {
            let elapsed = loadedAt.map { Date().timeIntervalSince($0) } ?? 1
            let fade = Float(min(max(elapsed / 0.35, 0), 1))
            return (currentTexture, fade)
        }
        if loadingScene != scene, !failedScenes.contains(scene) {
            startLoading(scene, device: device)
        }
        return (nil, 0)
    }

    private func startLoading(_ scene: VirtualScene, device: MTLDevice) {
        loadingScene = scene
        currentScene = nil
        currentTexture = nil
        loadedAt = nil
        let resource: String
        switch scene {
        case .cinema: resource = "env-cinema"
        case .livingRoom: resource = "env-living-room"
        case .outdoor: resource = "env-outdoor"
        case .black: resource = ""
        }
        guard let url = Bundle.main.url(forResource: resource,
                                        withExtension: "jpg") else {
            loadingScene = nil
            failedScenes.insert(scene)
            return
        }
        let loader = MTKTextureLoader(device: device)
        let options: [MTKTextureLoader.Option: Any] = [
            .generateMipmaps: true,
            .SRGB: false
        ]
        loader.newTexture(URL: url, options: options) { [weak self] texture, _ in
            Task { @MainActor in
                guard let self, self.loadingScene == scene else { return }
                self.loadingScene = nil
                if let texture {
                    self.currentScene = scene
                    self.currentTexture = texture
                    self.loadedAt = Date()
                } else {
                    self.failedScenes.insert(scene)
                }
            }
        }
    }
}

struct MetalVideoView: UIViewRepresentable {
    let source: FrameProviding
    let renderState: RenderState
    let motion: MotionManager

    func makeCoordinator() -> Renderer {
        Renderer(source: source, renderState: renderState, motion: motion)
    }

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView()
        view.device = context.coordinator.device
        view.delegate = context.coordinator
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        view.preferredFramesPerSecond = 60
        view.isPaused = false
        view.enableSetNeedsDisplay = false
        view.backgroundColor = .black
        return view
    }

    func updateUIView(_ uiView: MTKView, context: Context) {}
}

@MainActor
final class Renderer: NSObject, MTKViewDelegate {
    let device: MTLDevice?
    private let source: FrameProviding
    private let renderState: RenderState
    private let motion: MotionManager
    private var commandQueue: MTLCommandQueue?
    private var pipeline: MTLRenderPipelineState?
    private var textureCache: CVMetalTextureCache?
    private var lastTexture: MTLTexture?
    private var blackTexture: MTLTexture?
    private var frameCounter = 0
    private var depthEstimator: DepthEstimator?
    private var ambientRGB = SIMD3<Float>(0.25, 0.28, 0.35)
    private var ambientIntensity: Float = 0.35
    /// 烧录黑边裁剪状态：平滑后的裁剪矩形（UV）与上次分析的帧尺寸。
    /// 帧尺寸变化（换视频）时重置，避免上一条视频的黑边串到下一条。
    private var cropRect = SIMD4<Float>(0, 0, 1, 1)
    private var cropBufferSize = CGSize.zero
    /// 首次成功检测到烧录黑边后直接吸附裁剪矩形，避免 EMA 慢收敛
    /// 期间巨幕先按竖屏容器比例生成竖条、再慢慢变横（v0.9.0 真机
    /// 反馈的主屏竖条即此 transient 与装饰层叠加观感）。
    private var cropSnapped = false
    private var cropDetectCount = 0
    /// 静图转3D：已提交深度推理的帧指针，同一张图只推理一次。
    private var lastDepthBuffer: UnsafeMutableRawPointer?
    private var lastResetBuffer: UnsafeMutableRawPointer?

    init(source: FrameProviding, renderState: RenderState, motion: MotionManager) {
        self.source = source
        self.renderState = renderState
        self.motion = motion
        self.device = MTLCreateSystemDefaultDevice()
        super.init()
        guard let device else { return }
        commandQueue = device.makeCommandQueue()
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &textureCache)
        if let library = device.makeDefaultLibrary(),
           let vertex = library.makeFunction(name: "vertexMain"),
           let fragment = library.makeFunction(name: "fragmentMain") {
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = vertex
            descriptor.fragmentFunction = fragment
            descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
            pipeline = try? device.makeRenderPipelineState(descriptor: descriptor)
        }
        let blackDescriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: 1, height: 1, mipmapped: false)
        blackDescriptor.usage = .shaderRead
        blackTexture = device.makeTexture(descriptor: blackDescriptor)
        depthEstimator = DepthEstimator(device: device)
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard let device,
              let commandQueue,
              let pipeline,
              let drawable = view.currentDrawable,
              let passDescriptor = view.currentRenderPassDescriptor,
              let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDescriptor)
        else { return }

        frameCounter += 1
        let snapshot = source.frameSnapshot()
        let pixelBuffer = snapshot.current
        if let pixelBuffer, let texture = currentFrameTexture(pixelBuffer: pixelBuffer) {
            lastTexture = texture
        }
        var previousTexture: MTLTexture?
        if snapshot.fade < 0.999, let previous = snapshot.previous {
            previousTexture = currentFrameTexture(pixelBuffer: previous)
        }
        if (renderState.mode == .normal || renderState.mode == .convert3D),
           renderState.scene != .black,
           frameCounter % 18 == 0, let pixelBuffer {
            updateAmbientColor(pixelBuffer: pixelBuffer)
        }
        // 转3D：仅该模式喂帧做深度估计（内部限频/后台队列）；
        // 切走即释放模型，零开销。两条解码路径统一 BGRA 帧都适用。
        // 静图（图片幻灯）同一张只推理一次，换图先重置深度再推理。
        let convert3D = renderState.mode == .convert3D
        depthEstimator?.setEnabled(convert3D)
        if convert3D, let pixelBuffer {
            if source.isStaticImage {
                let pointer = Unmanaged.passUnretained(pixelBuffer).toOpaque()
                if pointer != lastDepthBuffer {
                    if pointer != lastResetBuffer {
                        lastResetBuffer = pointer
                        depthEstimator?.resetDepth()
                    }
                    // 推理忙时未受理就下一帧重试，受理后同一张不再推理
                    if depthEstimator?.submit(pixelBuffer: pixelBuffer) == true {
                        lastDepthBuffer = pointer
                    }
                }
            } else {
                depthEstimator?.submit(pixelBuffer: pixelBuffer)
            }
        } else if !convert3D {
            lastDepthBuffer = nil
            lastResetBuffer = nil
        }
        let texture = lastTexture ?? blackTexture

        var uniforms = RenderUniforms()
        let quat = motion.relativeQuaternion()
        uniforms.headQuat = SIMD4<Float>(quat.imag.x, quat.imag.y, quat.imag.z, quat.real)
        uniforms.ambientColor = SIMD4<Float>(ambientRGB.x, ambientRGB.y, ambientRGB.z,
                                             ambientIntensity)
        uniforms.drag = SIMD2<Float>(renderState.dragYaw, renderState.dragPitch)
        uniforms.ipd = Float(renderState.ipd)
        uniforms.scale = Float(renderState.scale)
        uniforms.yOffset = Float(renderState.yOffset)
        // 宽高比以实际帧缓冲为准（采样真值），引擎元数据只作无帧时兜底。
        // 普通/转3D 视频额外检测烧录黑边：竖屏容器里 letterbox 的横屏
        // 视频若按容器比例建巨幕会变成竖条黑矩形（v0.8.0 真机 bug），
        // 裁出画面区后巨幕按画面比例生成、只留细边框。照片/全景/左右
        // 上下3D 不裁剪，避免误伤。
        let cropActive = (renderState.mode == .normal
                          || renderState.mode == .convert3D)
            && !source.isStaticImage
        if let pixelBuffer {
            let bufferWidth = CVPixelBufferGetWidth(pixelBuffer)
            let bufferHeight = CVPixelBufferGetHeight(pixelBuffer)
            if bufferWidth > 0, bufferHeight > 0 {
                let bufferSize = CGSize(width: bufferWidth, height: bufferHeight)
                if bufferSize != cropBufferSize {
                    cropBufferSize = bufferSize
                    cropRect = SIMD4<Float>(0, 0, 1, 1)
                    cropSnapped = false
                    cropDetectCount = 0
                }
                // 未吸附前每 10 帧检测一次尽快定型，吸附后每 30 帧
                // 跟随（同视频内黑边变化靠 EMA 平滑）。
                if cropActive,
                   frameCounter % (cropSnapped ? 30 : 10) == 0 {
                    updateCropRect(pixelBuffer: pixelBuffer)
                }
                let bufferAspect = Float(bufferWidth) / Float(bufferHeight)
                if cropActive {
                    let cropW = max(cropRect.z - cropRect.x, 0.05)
                    let cropH = max(cropRect.w - cropRect.y, 0.05)
                    uniforms.videoAspect = bufferAspect * cropW / cropH
                    uniforms.cropRect = cropRect
                } else {
                    uniforms.videoAspect = bufferAspect
                }
            }
        } else {
            let videoSize = source.frameSize
            if videoSize.width > 0, videoSize.height > 0 {
                uniforms.videoAspect = Float(videoSize.width / videoSize.height)
            }
        }
        let drawableSize = view.drawableSize
        if drawableSize.height > 0 {
            uniforms.viewAspect = Float(drawableSize.width / drawableSize.height)
        }
        uniforms.screenSize = Float(renderState.screenSize)
        uniforms.screenDistance = Float(renderState.screenDistance)
        uniforms.mode = Int32(renderState.mode.rawValue)
        uniforms.eyeMode = renderState.glasses ? 1 : 0
        uniforms.swapEyes = renderState.swapEyes ? 1 : 0
        uniforms.distortion = renderState.distortion ? 1 : 0
        uniforms.landscapeFlip = currentLandscapeFlip()
        uniforms.scene = Int32(renderState.scene.rawValue)
        var environmentTexture: MTLTexture?
        if (renderState.mode == .normal || renderState.mode == .convert3D),
           renderState.scene != .black {
            let environment = EnvironmentTextureStore.shared.texture(
                for: renderState.scene, device: device)
            environmentTexture = environment.texture
            uniforms.environmentFade = environment.fade
        }
        uniforms.stereoStrength = Float(min(max(renderState.stereoStrength, 0), 2))
        uniforms.convert3D = convert3D ? 1 : 0
        uniforms.depthReady = (depthEstimator?.isReady ?? false) ? 1 : 0
        uniforms.transition = SIMD4<Float>(snapshot.fade, snapshot.kenBurnsZoom,
                                           snapshot.kenBurnsOffset.x,
                                           snapshot.kenBurnsOffset.y)
        uniforms.extra = SIMD4<Float>(snapshot.previousAspect, 0, 0, 0)

        encoder.setRenderPipelineState(pipeline)
        if let texture {
            encoder.setFragmentTexture(texture, index: 0)
        }
        // 深度纹理（index 1）；未就绪时绑黑纹理，shader 按 depthReady 跳过
        encoder.setFragmentTexture(depthEstimator?.currentTexture() ?? blackTexture,
                                   index: 1)
        // 幻灯淡入的上一张图（index 2）；无过渡时绑黑纹理，fade=1 不采样
        encoder.setFragmentTexture(previousTexture ?? blackTexture, index: 2)
        // 真实环境照片 skybox（index 3）；未加载时绑黑纹理且 fade=0，
        // shader 走程序化场景兜底，不采样黑纹理。
        encoder.setFragmentTexture(environmentTexture ?? blackTexture, index: 3)
        withUnsafeBytes(of: &uniforms) { bytes in
            if let base = bytes.baseAddress {
                encoder.setFragmentBytes(base, length: bytes.count, index: 0)
            }
        }
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        commandBuffer.present(drawable)
        commandBuffer.commit()
        _ = device
    }

    private func currentLandscapeFlip() -> Int32 {
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene }).first else { return 0 }
        // landscapeLeft：手机顶部朝右；landscapeRight：顶部朝左
        return scene.interfaceOrientation == .landscapeLeft ? 1 : 0
    }

    private func currentFrameTexture(pixelBuffer: CVPixelBuffer) -> MTLTexture? {
        guard let textureCache else { return nil }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard width > 0, height > 0 else { return nil }
        var cvTexture: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, textureCache, pixelBuffer, nil,
            .bgra8Unorm, width, height, 0, &cvTexture)
        guard status == kCVReturnSuccess, let cvTexture else { return nil }
        return CVMetalTextureGetTexture(cvTexture)
    }

    /// 烧录黑边检测：网格采样行/列亮度，找近纯黑的上下/左右边带。
    /// 只接受近似对称的边带（letterbox/pillarbox 特征）且画面区不小于
    /// 35%，防夜景/暗场误裁；结果 EMA 平滑（裁入慢、回退快）。
    /// 黑边里有字幕/台标时该行最大值抬高、判为非黑边，宁可不裁
    /// 也不把字幕裁掉。
    private func updateCropRect(pixelBuffer: CVPixelBuffer) {
        guard CVPixelBufferGetPixelFormatType(pixelBuffer)
                == kCVPixelFormatType_32BGRA else { return }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard width > 64, height > 64 else { return }
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer)
        else { return }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let bytes = baseAddress.assumingMemoryBound(to: UInt8.self)
        func luminance(x: Int, y: Int) -> Float {
            let offset = y * bytesPerRow + x * 4
            return (Float(bytes[offset + 2]) * 0.2126
                    + Float(bytes[offset + 1]) * 0.7152
                    + Float(bytes[offset]) * 0.0722) / 255.0
        }
        let bands = 90
        let samples = 48
        var rowBlack = [Bool](repeating: false, count: bands)
        for band in 0..<bands {
            let y = min(height - 1, (band * 2 + 1) * height / (bands * 2))
            var sum: Float = 0
            var peak: Float = 0
            for i in 0..<samples {
                let x = min(width - 1, (i * 2 + 1) * width / (samples * 2))
                let lum = luminance(x: x, y: y)
                sum += lum
                peak = max(peak, lum)
            }
            rowBlack[band] = sum / Float(samples) < 0.015 && peak < 0.06
        }
        var colBlack = [Bool](repeating: false, count: bands)
        for band in 0..<bands {
            let x = min(width - 1, (band * 2 + 1) * width / (bands * 2))
            var sum: Float = 0
            var peak: Float = 0
            for i in 0..<samples {
                let y = min(height - 1, (i * 2 + 1) * height / (samples * 2))
                let lum = luminance(x: x, y: y)
                sum += lum
                peak = max(peak, lum)
            }
            colBlack[band] = sum / Float(samples) < 0.015 && peak < 0.06
        }
        func contentRange(_ black: [Bool]) -> (Float, Float) {
            var first = 0
            while first < black.count, black[first] { first += 1 }
            // 全黑帧（转场/片头）不裁
            if first >= black.count - 1 { return (0, 1) }
            var last = black.count - 1
            while last > first, black[last] { last -= 1 }
            if first == 0, last == black.count - 1 { return (0, 1) }
            let lo = Float(first) / Float(black.count)
            let hi = Float(last + 1) / Float(black.count)
            guard abs(lo - (1 - hi)) < 0.06, hi - lo >= 0.35 else {
                return (0, 1)
            }
            guard lo > 0.03 || hi < 0.97 else { return (0, 1) }
            return (lo, hi)
        }
        let (top, bottom) = contentRange(rowBlack)
        let (left, right) = contentRange(colBlack)
        let target = SIMD4<Float>(left, top, right, bottom)
        cropDetectCount += 1
        if !cropSnapped {
            if target != SIMD4<Float>(0, 0, 1, 1) {
                // 首次检出黑边直接吸附，巨幕第一时间按画面比例生成
                cropRect = target
                cropSnapped = true
                return
            }
            // 连续多次无黑边判定为真无黑边，转入低频跟随检测
            if cropDetectCount >= 12 { cropSnapped = true }
            return
        }
        let alpha: Float = target == SIMD4<Float>(0, 0, 1, 1) ? 0.5 : 0.25
        cropRect += (target - cropRect) * alpha
        if cropRect.x < 0.004, cropRect.y < 0.004,
           cropRect.z > 0.996, cropRect.w > 0.996 {
            cropRect = SIMD4<Float>(0, 0, 1, 1)
        }
    }

    /// 场景环境光：低频网格采样当前 BGRA 帧平均色并平滑，
    /// 两条解码路径（AVFoundation / FFmpeg）都走这里。
    private func updateAmbientColor(pixelBuffer: CVPixelBuffer) {
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA else {
            return
        }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard width > 8, height > 8 else { return }
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let bytes = baseAddress.assumingMemoryBound(to: UInt8.self)
        var sum = SIMD3<Float>(0, 0, 0)
        var count: Float = 0
        let columns = 12
        let rows = 8
        for row in 0..<rows {
            let y = min(height - 1, max(0, (row * 2 + 1) * height / (rows * 2)))
            for column in 0..<columns {
                let x = min(width - 1, max(0, (column * 2 + 1) * width / (columns * 2)))
                let offset = y * bytesPerRow + x * 4
                // BGRA 内存序
                sum += SIMD3<Float>(Float(bytes[offset + 2]),
                                    Float(bytes[offset + 1]),
                                    Float(bytes[offset])) / 255.0
                count += 1
            }
        }
        guard count > 0 else { return }
        let average = sum / count
        ambientRGB = ambientRGB * 0.72 + average * 0.28
        let luminance = ambientRGB.x * 0.2126 + ambientRGB.y * 0.7152 + ambientRGB.z * 0.0722
        let targetIntensity = min(max(0.18 + luminance * 0.95, 0.18), 1.0)
        ambientIntensity = ambientIntensity * 0.72 + targetIntensity * 0.28
    }
}
