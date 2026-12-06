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

    func resetView() {
        dragYaw = 0
        dragPitch = 0
        scale = 1
        yOffset = 0
        screenSize = 4.8
        screenDistance = 4.2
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
    var pad: Int32 = 0
    var stereoStrength: Float = 1
    var convert3D: Int32 = 0
    var depthReady: Int32 = 0
    var pad2: Int32 = 0
}

struct MetalVideoView: UIViewRepresentable {
    let engine: PlayerEngine
    let renderState: RenderState
    let motion: MotionManager

    func makeCoordinator() -> Renderer {
        Renderer(engine: engine, renderState: renderState, motion: motion)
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
    private let engine: PlayerEngine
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

    init(engine: PlayerEngine, renderState: RenderState, motion: MotionManager) {
        self.engine = engine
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
        let pixelBuffer = engine.currentPixelBuffer()
        if let pixelBuffer, let texture = currentFrameTexture(pixelBuffer: pixelBuffer) {
            lastTexture = texture
        }
        if (renderState.mode == .normal || renderState.mode == .convert3D),
           renderState.scene != .black,
           frameCounter % 18 == 0, let pixelBuffer {
            updateAmbientColor(pixelBuffer: pixelBuffer)
        }
        // 转3D：仅该模式喂帧做深度估计（内部限频/后台队列）；
        // 切走即释放模型，零开销。两条解码路径统一 BGRA 帧都适用。
        let convert3D = renderState.mode == .convert3D
        depthEstimator?.setEnabled(convert3D)
        if convert3D, let pixelBuffer {
            depthEstimator?.submit(pixelBuffer: pixelBuffer)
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
        let videoSize = engine.videoSize
        if videoSize.width > 0, videoSize.height > 0 {
            uniforms.videoAspect = Float(videoSize.width / videoSize.height)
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
        uniforms.stereoStrength = Float(min(max(renderState.stereoStrength, 0), 2))
        uniforms.convert3D = convert3D ? 1 : 0
        uniforms.depthReady = (depthEstimator?.isReady ?? false) ? 1 : 0

        encoder.setRenderPipelineState(pipeline)
        if let texture {
            encoder.setFragmentTexture(texture, index: 0)
        }
        // 深度纹理（index 1）；未就绪时绑黑纹理，shader 按 depthReady 跳过
        encoder.setFragmentTexture(depthEstimator?.currentTexture() ?? blackTexture,
                                   index: 1)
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
