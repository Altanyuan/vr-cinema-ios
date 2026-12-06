import SwiftUI

/// 图片幻灯查看页（需求文档三期 §3.6）：图片贴虚拟巨幕或按
/// 180°/360° 全景看，自动播放 + 淡入淡出 + Ken Burns，
/// 眼镜模式注视菜单切图。复用视频的 Metal 渲染管线与注视控制器。
struct ImageViewerView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var store: LibraryStore
    @StateObject private var engine: PhotoEngine
    @StateObject private var renderState = RenderState()
    @StateObject private var motion = MotionManager()

    @State private var showControls = true
    @State private var showPanel = false
    @State private var toast: String?
    @State private var lastInteraction = Date()
    @State private var pinchBaseScale: Double = 1
    @State private var dragBaseYaw: Float = 0
    @State private var dragBasePitch: Float = 0
    @State private var brightness: Double = 0.5
    @State private var originalBrightness: CGFloat?
    @State private var dragZone: DragZone?
    @State private var dragStartValue: Double = 0
    @State private var dragStartTime: Date?
    /// 用户手动选过模式后不再按宽高比自动切换（幻灯混排全景/普通时）。
    @State private var modeManuallySet = false
    @State private var gazeController = GazeController()

    private enum DragZone { case brightness, view }

    private let intervals: [Double] = [3, 5, 10, 15, 30]
    private let hideTimer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    init(items: [PhotoItem], startIndex: Int, store: LibraryStore) {
        self.store = store
        _engine = StateObject(wrappedValue: PhotoEngine(items: items, startIndex: startIndex))
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            MetalVideoView(source: engine, renderState: renderState, motion: motion)
                .ignoresSafeArea()
            gestureLayer
            if let message = engine.errorMessage {
                errorOverlay(message)
            } else if engine.isLoading, engine.currentSize == .zero {
                VStack(spacing: 12) {
                    ProgressView().tint(.white)
                    Text("加载图片…").foregroundStyle(.white.opacity(0.8))
                }
            }
            if showControls {
                controlsOverlay
            }
            if showPanel {
                adjustmentPanel
            }
            if renderState.glasses, store.gazeSelectionOn {
                GazeMenuOverlay(controller: gazeController)
            }
            if let toast {
                VStack {
                    Text(toast)
                        .font(.subheadline.weight(.medium))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .background(.black.opacity(0.65), in: Capsule())
                        .foregroundStyle(.white)
                        .padding(.top, 54)
                    Spacer()
                }
                .transition(.opacity)
            }
        }
        .statusBarHidden(true)
        .onAppear(perform: onAppear)
        .onDisappear(perform: onDisappear)
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { engine.isPlaying = false }
        }
        .onChange(of: engine.displayedIndex) { _, _ in
            applyAutoModeIfNeeded()
        }
        .onChange(of: engine.currentSize) { _, _ in
            applyAutoModeIfNeeded()
        }
        .onChange(of: renderState.screenSize) { _, value in
            store.setScreenSize(value, for: renderState.scene)
        }
        .onChange(of: renderState.screenDistance) { _, value in
            store.setScreenDistance(value, for: renderState.scene)
        }
        .onChange(of: renderState.stereoStrength) { _, value in
            store.stereoStrength = value
        }
        .onChange(of: renderState.glasses) { _, glasses in
            gazeController.glassesMode = glasses
            if !glasses { gazeController.closeMenu() }
        }
        .onChange(of: engine.isPlaying) { _, playing in
            gazeController.isPlaying = playing
        }
        .onChange(of: store.gazeMenuScale) { _, scale in
            gazeController.menuScale = scale
        }
        .onReceive(hideTimer) { _ in
            if showControls, !showPanel, engine.isPlaying,
               Date().timeIntervalSince(lastInteraction) > 3 {
                withAnimation { showControls = false }
            }
        }
    }

    // MARK: - 生命周期

    private func onAppear() {
        if originalBrightness == nil {
            originalBrightness = UIScreen.main.brightness
            brightness = Double(UIScreen.main.brightness)
        }
        OrientationLock.set(.landscape)
        renderState.ipd = store.ipd
        renderState.distortion = store.distortionOn
        renderState.scene = VirtualScene(rawValue: store.virtualSceneRaw) ?? .black
        renderState.screenSize = store.screenSize(for: renderState.scene)
        renderState.screenDistance = store.screenDistance(for: renderState.scene)
        renderState.stereoStrength = min(max(store.stereoStrength, 0), 2)
        engine.interval = store.slideshowInterval
        engine.kenBurnsOn = store.kenBurnsOn
        gazeController.menuKind = .photo
        gazeController.gazeEnabled = store.gazeSelectionOn
        gazeController.nodEnabled = store.nodConfirmOn
        gazeController.glassesMode = renderState.glasses
        gazeController.currentScene = renderState.scene
        gazeController.isPlaying = engine.isPlaying
        gazeController.brightness = brightness
        gazeController.intervalSeconds = engine.interval
        gazeController.photoModeTitle = renderState.mode.title
        gazeController.menuScale = store.gazeMenuScale
        gazeController.onAction = { action in
            handleGazeAction(action)
        }
        let controller = gazeController
        motion.onPose = { yaw, pitch in
            controller.updatePose(yaw: yaw, pitch: pitch)
        }
        motion.start()
        applyAutoModeIfNeeded()
        engine.start()
        touch()
    }

    private func onDisappear() {
        if let originalBrightness {
            UIScreen.main.brightness = originalBrightness
            self.originalBrightness = nil
        }
        motion.onPose = nil
        gazeController.closeMenu()
        engine.teardown()
        motion.stop()
        store.ipd = renderState.ipd
        store.distortionOn = renderState.distortion
        store.virtualSceneRaw = renderState.scene.rawValue
        store.setScreenSize(renderState.screenSize, for: renderState.scene)
        store.setScreenDistance(renderState.screenDistance,
                                for: renderState.scene)
        store.stereoStrength = renderState.stereoStrength
        OrientationLock.set(.portrait)
    }

    /// 宽高比约 2:1 的全景照片默认 360°，其余普通巨幕；
    /// 用户手动选过模式后保持手动选择，不再自动切。
    private func applyAutoModeIfNeeded() {
        guard !modeManuallySet else { return }
        let aspect: Double
        if engine.currentSize.width > 0, engine.currentSize.height > 0 {
            aspect = Double(engine.currentSize.width / engine.currentSize.height)
        } else if let itemAspect = engine.currentItem?.aspect {
            aspect = itemAspect
        } else {
            return
        }
        renderState.mode = DisplayMode.suggestedForPhoto(aspect: aspect)
        gazeController.photoModeTitle = renderState.mode.title
    }

    private func touch() {
        lastInteraction = Date()
    }

    private func showToast(_ text: String) {
        withAnimation { toast = text }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            withAnimation { toast = nil }
        }
    }

    private func setBrightness(_ value: Double) {
        brightness = min(max(value, 0), 1)
        UIScreen.main.brightness = CGFloat(brightness)
        gazeController.brightness = brightness
    }

    // MARK: - 手势层

    /// 单击处理：眼镜模式+注视开时唤出/关闭注视菜单，
    /// 唤出前先同步控制器开关状态，防同步滞后静默无反应。
    private func handleSingleTap() {
        touch()
        if renderState.glasses, store.gazeSelectionOn {
            showControls = false
            showPanel = false
            gazeController.glassesMode = true
            gazeController.gazeEnabled = true
            gazeController.nodEnabled = store.nodConfirmOn
            gazeController.toggleMenu()
        } else {
            withAnimation { showControls.toggle() }
            if !showControls { showPanel = false }
        }
    }

    private func handleBarTap() {
        if renderState.glasses, store.gazeSelectionOn {
            handleSingleTap()
        } else {
            touch()
        }
    }

    private var gestureLayer: some View {
        Color.clear
            .contentShape(Rectangle())
            .gesture(
                SpatialTapGesture(count: 1)
                    .onEnded { _ in handleSingleTap() }
            )
            .gesture(
                DragGesture(minimumDistance: 12)
                    .onChanged { value in
                        touch()
                        if dragStartTime == nil { dragStartTime = Date() }
                        if dragZone == nil {
                            let width = UIScreen.main.bounds.width
                            if value.startLocation.x < width * 0.15 {
                                dragZone = .brightness
                                dragStartValue = brightness
                            } else {
                                dragZone = .view
                            }
                        }
                        if dragZone == .brightness {
                            let height = max(UIScreen.main.bounds.height, 1)
                            let delta = -Double(value.translation.height) / Double(height) * 1.2
                            setBrightness(dragStartValue + delta)
                        } else {
                            renderState.dragYaw = dragBaseYaw + Float(value.translation.width) * 0.005
                            renderState.dragPitch = dragBasePitch + Float(value.translation.height) * 0.005
                            renderState.dragPitch = min(max(renderState.dragPitch, -1.4), 1.4)
                        }
                    }
                    .onEnded { value in
                        // 单眼快速横滑切图（左滑下一张、右滑上一张），
                        // 慢拖仍是转视角；眼镜模式切图走注视菜单。
                        let duration = dragStartTime.map {
                            Date().timeIntervalSince($0)
                        } ?? 1
                        let horizontal = abs(value.translation.width)
                        let vertical = abs(value.translation.height)
                        if !renderState.glasses, dragZone == .view,
                           horizontal > 80, horizontal > vertical * 2,
                           duration < 0.4 {
                            renderState.dragYaw = dragBaseYaw
                            renderState.dragPitch = dragBasePitch
                            if value.translation.width < 0 {
                                engine.next()
                            } else {
                                engine.previous()
                            }
                        } else if dragZone == .view || dragZone == nil {
                            dragBaseYaw = renderState.dragYaw
                            dragBasePitch = renderState.dragPitch
                        }
                        dragZone = nil
                        dragStartTime = nil
                    }
            )
            .gesture(
                MagnificationGesture()
                    .onChanged { value in
                        touch()
                        renderState.scale = min(max(pinchBaseScale * Double(value), 0.5), 3.0)
                    }
                    .onEnded { _ in
                        pinchBaseScale = renderState.scale
                    }
            )
    }

    // MARK: - 控制条

    private var controlsOverlay: some View {
        VStack(spacing: 0) {
            topBar
            Spacer()
            bottomBar
        }
        .background(
            LinearGradient(colors: [.black.opacity(0.55), .clear, .clear, .black.opacity(0.55)],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
                .allowsHitTesting(false)
        )
    }

    private var topBar: some View {
        HStack(spacing: 4) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "chevron.down")
                    .font(.title3.weight(.semibold))
                    .hitArea44()
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(engine.currentItem?.title ?? "图片")
                    .font(.headline)
                    .lineLimit(1)
                Text("\(engine.index + 1) / \(engine.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.75))
            }
            Spacer()
            Menu {
                ForEach(DisplayMode.photoModes) { mode in
                    Button {
                        setMode(mode)
                    } label: {
                        if renderState.mode == mode {
                            Label(mode.title, systemImage: "checkmark")
                        } else {
                            Text(mode.title)
                        }
                    }
                }
            } label: {
                Label(renderState.mode.title, systemImage: "view.3d")
                    .font(.subheadline.weight(.medium))
                    .hitArea44()
            }
            Menu {
                ForEach(VirtualScene.allCases) { scene in
                    Button {
                        setScene(scene)
                    } label: {
                        if renderState.scene == scene {
                            Label(scene.title, systemImage: "checkmark")
                        } else {
                            Label(scene.title, systemImage: scene.systemImage)
                        }
                    }
                }
            } label: {
                Image(systemName: renderState.scene.systemImage)
                    .font(.title3)
                    .hitArea44()
            }
            .accessibilityLabel("虚拟场景：\(renderState.scene.title)")
            Button {
                touch()
                renderState.glasses.toggle()
                gazeController.glassesMode = renderState.glasses
                showToast(renderState.glasses ? "眼镜模式开" : "眼镜模式关")
                if renderState.glasses {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                        withAnimation { showControls = false }
                    }
                }
            } label: {
                Image(systemName: renderState.glasses ? "eyeglasses" : "eyeglasses.slash")
                    .font(.title3)
                    .hitArea44()
            }
            Button {
                touch()
                recenter()
                showToast("已回正")
            } label: {
                Image(systemName: "scope")
                    .font(.title3)
                    .hitArea44()
            }
            Button {
                touch()
                withAnimation { showPanel.toggle() }
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.title3)
                    .hitArea44()
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 6)
        .contentShape(Rectangle())
        .onTapGesture { handleBarTap() }
    }

    private var bottomBar: some View {
        HStack(spacing: 6) {
            Button { touch(); engine.previous() } label: {
                Image(systemName: "backward.fill").font(.title3).hitArea44()
            }
            Button {
                touch()
                engine.togglePlay()
            } label: {
                Image(systemName: engine.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 34))
                    .hitArea44()
            }
            Button { touch(); engine.next() } label: {
                Image(systemName: "forward.fill").font(.title3).hitArea44()
            }
            Spacer()
            if engine.isLoading {
                ProgressView().tint(.white)
            }
            Menu {
                ForEach(intervals, id: \.self) { seconds in
                    Button {
                        setInterval(seconds)
                    } label: {
                        if engine.interval == seconds {
                            Label("\(Int(seconds)) 秒", systemImage: "checkmark")
                        } else {
                            Text("\(Int(seconds)) 秒")
                        }
                    }
                }
            } label: {
                Label("\(Int(engine.interval))秒", systemImage: "timer")
                    .font(.subheadline.weight(.medium).monospacedDigit())
                    .hitArea44()
            }
            Button {
                touch()
                store.kenBurnsOn.toggle()
                engine.kenBurnsOn = store.kenBurnsOn
                showToast(store.kenBurnsOn ? "Ken Burns 开" : "Ken Burns 关")
            } label: {
                Image(systemName: "move.3d")
                    .font(.title3)
                    .foregroundStyle(store.kenBurnsOn ? .yellow : .white.opacity(0.55))
                    .hitArea44()
            }
            .accessibilityLabel("Ken Burns 缓慢缩放平移")
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 10)
        .contentShape(Rectangle())
        .onTapGesture { handleBarTap() }
    }

    // MARK: - 模式 / 场景 / 间隔

    private func setMode(_ mode: DisplayMode) {
        touch()
        modeManuallySet = true
        renderState.mode = mode
        gazeController.photoModeTitle = mode.title
        if mode == .convert3D {
            renderState.glasses = true
            showToast("照片转3D · 眼镜分屏开，强度在调节面板")
        } else if mode.isPano, renderState.scene != .black {
            showToast("\(mode.title) · 场景在普通/转3D模式生效")
        } else {
            showToast(mode.title)
        }
    }

    private func setScene(_ scene: VirtualScene) {
        touch()
        renderState.scene = scene
        // 每场景独立巨幕尺寸：切场景载入该场景上次微调值，
        // 首次进入用对齐默认值（影院盖住原银幕等）。
        renderState.screenSize = store.screenSize(for: scene)
        renderState.screenDistance = store.screenDistance(for: scene)
        gazeController.currentScene = scene
        store.virtualSceneRaw = scene.rawValue
        if scene != .black, renderState.mode != .normal,
           renderState.mode != .convert3D {
            setMode(.normal)
        }
        showToast(scene == .black ? "纯黑" : "\(scene.title)场景")
    }

    private func setInterval(_ seconds: Double) {
        touch()
        engine.interval = seconds
        store.slideshowInterval = seconds
        gazeController.intervalSeconds = seconds
        showToast("幻灯间隔 \(Int(seconds)) 秒")
    }

    private func recenter() {
        motion.recenter()
        renderState.dragYaw = 0
        renderState.dragPitch = 0
        dragBaseYaw = 0
        dragBasePitch = 0
    }

    // MARK: - 注视菜单动作

    private func handleGazeAction(_ action: GazeAction) {
        touch()
        switch action {
        case .previousPhoto:
            engine.previous()
        case .nextPhoto:
            engine.next()
        case .playPause:
            engine.togglePlay()
        case .exit:
            dismiss()
        case .brightnessDown:
            setBrightness(brightness - 0.1)
        case .brightnessUp:
            setBrightness(brightness + 0.1)
        case .cycleInterval:
            let current = intervals.firstIndex {
                abs($0 - engine.interval) < 0.001
            } ?? 1
            setInterval(intervals[(current + 1) % intervals.count])
        case .cyclePhotoMode:
            let modes = DisplayMode.photoModes
            let current = modes.firstIndex(of: renderState.mode) ?? 0
            setMode(modes[(current + 1) % modes.count])
        case .scene(let scene):
            setScene(scene)
        case .recenter:
            recenter()
            gazeController.reanchor()
            showToast("已回正")
        case .exitGlasses:
            // 照片转3D 同样自动开眼镜：退出时切回普通，
            // 免得单屏还跑深度推理；其他模式保持不变。
            if renderState.mode == .convert3D {
                setMode(.normal)
            }
            renderState.glasses = false
            gazeController.glassesMode = false
            gazeController.closeMenu()
            withAnimation { showControls = true }
            showToast("眼镜模式关")
        case .close:
            break
        default:
            break
        }
    }

    // MARK: - 画面调节面板

    private var adjustmentPanel: some View {
        HStack {
            Spacer()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("画面调节")
                        .font(.headline)
                    Picker("显示模式", selection: Binding(
                        get: { renderState.mode },
                        set: { setMode($0) }
                    )) {
                        ForEach(DisplayMode.photoModes) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)

                    VStack(alignment: .leading, spacing: 6) {
                        Text("虚拟场景")
                            .font(.subheadline)
                        Picker("虚拟场景", selection: Binding(
                            get: { renderState.scene },
                            set: { setScene($0) }
                        )) {
                            ForEach(VirtualScene.allCases) { scene in
                                Text(scene.title).tag(scene)
                            }
                        }
                        .pickerStyle(.segmented)
                        if renderState.scene != .black {
                            if renderState.mode.isPano {
                                Text("场景在普通/转3D模式下生效")
                                    .font(.caption)
                                    .foregroundStyle(.white.opacity(0.65))
                            }
                            sceneSliderRow(title: "巨幕大小",
                                           value: $renderState.screenSize,
                                           range: 2.4...8.0)
                            sceneSliderRow(title: "巨幕距离",
                                           value: $renderState.screenDistance,
                                           range: 2.5...8.0)
                        }
                    }

                    if renderState.mode == .convert3D {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("立体强度").font(.subheadline)
                                Spacer()
                                Text(String(format: "%.2f", renderState.stereoStrength))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.white.opacity(0.7))
                            }
                            Slider(value: $renderState.stereoStrength, in: 0...2)
                                .onChange(of: renderState.stereoStrength) { _, _ in touch() }
                            Text("照片实时估深度生成视差（伪 3D，静图只推理一次）：强度越大立体感越强，边缘拉扯也越明显。眼镜分屏下生效，可叠加虚拟巨幕场景。")
                                .font(.caption)
                                .foregroundStyle(.white.opacity(0.65))
                        }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("幻灯间隔")
                            .font(.subheadline)
                        Picker("幻灯间隔", selection: Binding(
                            get: { engine.interval },
                            set: { setInterval($0) }
                        )) {
                            ForEach(intervals, id: \.self) { seconds in
                                Text("\(Int(seconds))秒").tag(seconds)
                            }
                        }
                        .pickerStyle(.segmented)
                    }
                    Toggle("Ken Burns 缓慢缩放平移", isOn: Binding(
                        get: { store.kenBurnsOn },
                        set: {
                            store.kenBurnsOn = $0
                            engine.kenBurnsOn = $0
                        }
                    ))

                    sliderRow(title: "瞳距", value: $renderState.ipd, range: -0.12...0.12)
                    sliderRow(title: "缩放", value: $renderState.scale, range: 0.5...3.0)
                    sliderRow(title: "上下偏移", value: $renderState.yOffset, range: -0.25...0.25)
                    sliderRow(title: "亮度", value: Binding(
                        get: { brightness },
                        set: { setBrightness($0) }
                    ), range: 0...1)

                    Toggle("眼镜双眼分屏", isOn: $renderState.glasses)
                    Toggle("左右眼交换", isOn: $renderState.swapEyes)
                    Toggle("畸变校正", isOn: $renderState.distortion)

                    Button("回正视角") { recenter() }
                    Button("重置画面") {
                        renderState.resetView(scene: renderState.scene)
                        pinchBaseScale = 1
                    }
                }
                .padding(18)
            }
            .frame(width: 340)
            .background(.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 16))
            .foregroundStyle(.white)
            .padding(.trailing, 12)
            .padding(.vertical, 48)
        }
    }

    private func sliderRow(title: String, value: Binding<Double>,
                           range: ClosedRange<Double>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.subheadline)
            Slider(value: value, in: range)
                .onChange(of: value.wrappedValue) { _, _ in touch() }
        }
    }

    private func sceneSliderRow(title: String, value: Binding<Double>,
                                range: ClosedRange<Double>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).font(.subheadline)
                Spacer()
                Text(String(format: "%.1f 米", value.wrappedValue))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.7))
            }
            Slider(value: value, in: range)
                .onChange(of: value.wrappedValue) { _, _ in touch() }
        }
    }

    // MARK: - 错误

    private func errorOverlay(_ message: String) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "exclamationmark.triangle")
                .font(.largeTitle)
                .foregroundStyle(.yellow)
            Text(message)
                .multilineTextAlignment(.center)
                .foregroundStyle(.white)
            HStack(spacing: 20) {
                Button("返回") { dismiss() }
                    .buttonStyle(.bordered)
                Button("下一张") { engine.next() }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(24)
        .background(.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 16))
        .padding(.horizontal, 40)
    }
}

private extension View {
    /// 图标按钮点击区放大到至少 44×44pt（与播放页一致）。
    func hitArea44() -> some View {
        frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
    }
}
