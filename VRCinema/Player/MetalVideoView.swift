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
    var dragYaw: Float = 0
    var dragPitch: Float = 0

    func resetView() {
        dragYaw = 0
        dragPitch = 0
        scale = 1
        yOffset = 0
    }
}

/// 与 Shaders.metal 中 Uniforms 布局一致。
struct RenderUniforms {
    var headQuat: SIMD4<Float> = SIMD4<Float>(0, 0, 0, 1)
    var drag: SIMD2<Float> = SIMD2<Float>(0, 0)
    var ipd: Float = 0
    var scale: Float = 1
    var yOffset: Float = 0
    var videoAspect: Float = 16.0 / 9.0
    var viewAspect: Float = 2.0
    var mode: Int32 = 0
    var eyeMode: Int32 = 0
    var swapEyes: Int32 = 0
    var distortion: Int32 = 1
    var landscapeFlip: Int32 = 0
    var pad: Int32 = 0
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

        if let texture = currentFrameTexture() {
            lastTexture = texture
        }
        let texture = lastTexture ?? blackTexture

        var uniforms = RenderUniforms()
        let quat = motion.relativeQuaternion()
        uniforms.headQuat = SIMD4<Float>(quat.imag.x, quat.imag.y, quat.imag.z, quat.real)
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
        uniforms.mode = Int32(renderState.mode.rawValue)
        uniforms.eyeMode = renderState.glasses ? 1 : 0
        uniforms.swapEyes = renderState.swapEyes ? 1 : 0
        uniforms.distortion = renderState.distortion ? 1 : 0
        uniforms.landscapeFlip = currentLandscapeFlip()

        encoder.setRenderPipelineState(pipeline)
        if let texture {
            encoder.setFragmentTexture(texture, index: 0)
        }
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

    private func currentFrameTexture() -> MTLTexture? {
        guard let textureCache,
              let pixelBuffer = engine.currentPixelBuffer() else { return nil }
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
}
