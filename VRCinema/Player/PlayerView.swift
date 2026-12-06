import SwiftUI
import UniformTypeIdentifiers

struct PlayerView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var store: LibraryStore
    @StateObject private var engine: PlayerEngine
    @StateObject private var renderState = RenderState()
    @StateObject private var motion = MotionManager()

    @State private var showControls = true
    @State private var showPanel = false
    @State private var showCalibration = false
    @State private var showSubtitleImporter = false
    @State private var subtitleTrack: SubtitleTrack?
    @State private var subtitleText: String?
    @State private var toast: String?
    @State private var lastInteraction = Date()
    @State private var scrubbing = false
    @State private var scrubValue: Double = 0
    @State private var modeDecided = false
    @State private var pinchBaseScale: Double = 1
    @State private var dragBaseYaw: Float = 0
    @State private var dragBasePitch: Float = 0
    // 音量/亮度：左边缘上下滑调亮度、右边缘调音量，面板滑杆共用同一状态
    @State private var brightness: Double = 0.5
    @State private var originalBrightness: CGFloat?
    @State private var hudKind: HUDKind?
    @State private var hudHideToken = 0
    @State private var dragZone: DragZone?
    @State private var dragStartValue: Double = 0
    @State private var dragStartTime: Date?
    // 注视选择控制器（不由本视图观察，overlay 子视图单独观察，
    // 避免 60Hz 姿态更新重渲染整个播放页）
    @State private var gazeController = GazeController()

    private enum HUDKind { case volume, brightness }
    private enum DragZone { case brightness, volume, view }

    private let rates: [Double] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]
    private let hideTimer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    init(items: [MediaItem], startIndex: Int, store: LibraryStore) {
        self.store = store
        _engine = StateObject(wrappedValue: PlayerEngine(items: items, startIndex: startIndex, store: store))
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            MetalVideoView(source: engine, renderState: renderState, motion: motion)
                .ignoresSafeArea()
            gestureLayer
            subtitleOverlay
            if let message = engine.errorMessage {
                errorOverlay(message)
            } else if !engine.isReady {
                VStack(spacing: 12) {
                    ProgressView().tint(.white)
                    Text("加载中…").foregroundStyle(.white.opacity(0.8))
                }
            }
            if showControls {
                controlsOverlay
            }
            if showPanel {
                adjustmentPanel
            }
            hudOverlay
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
            if phase != .active {
                engine.pause()
            }
        }
        .onChange(of: engine.currentTime) { _, time in
            updateSubtitleText(at: time)
        }
        .onChange(of: engine.embeddedCues) { _, _ in
            updateSubtitleText(at: engine.currentTime)
        }
        .onChange(of: engine.embeddedSubtitleText) { _, _ in
            updateSubtitleText(at: engine.currentTime)
        }
        .onChange(of: engine.toastMessage) { _, message in
            if let message { showToast(message) }
        }
        .onChange(of: engine.videoSize) { _, size in
            decideInitialModeIfNeeded(size: size)
        }
        .onChange(of: engine.currentIndex) { _, _ in
            modeDecided = false
            loadAutoSubtitle()
            decideInitialModeIfNeeded(size: engine.videoSize)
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
        .onChange(of: renderState.mode) { _, mode in
            // 含恢复上次保存的转3D 模式：自动开眼镜分屏才有立体感
            if mode == .convert3D { renderState.glasses = true }
        }
        .modifier(GazeSyncModifier(engine: engine, store: store,
                                   renderState: renderState,
                                   brightness: brightness,
                                   controller: gazeController))
        .onReceive(hideTimer) { _ in
            if showControls, !showPanel, engine.isPlaying,
               Date().timeIntervalSince(lastInteraction) > 3 {
                withAnimation { showControls = false }
            }
        }
        .fileImporter(isPresented: $showSubtitleImporter,
                      allowedContentTypes: [.item]) { result in
            handleSubtitleImport(result)
        }
        .fullScreenCover(isPresented: $showCalibration) {
            CalibrationView(restoreOrientation: .landscape)
                .environmentObject(store)
        }
    }

    // MARK: - 生命周期

    private func onAppear() {
        // 记录原系统亮度，退出播放页时恢复（所有退出路径都走 onDisappear）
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
        gazeController.gazeEnabled = store.gazeSelectionOn
        gazeController.nodEnabled = store.nodConfirmOn
        gazeController.glassesMode = renderState.glasses
        gazeController.currentScene = renderState.scene
        gazeController.isPlaying = engine.isPlaying
        gazeController.volume = engine.volume
        gazeController.brightness = brightness
        gazeController.rate = engine.desiredRate
        gazeController.menuScale = store.gazeMenuScale
        gazeController.onAction = { action in
            handleGazeAction(action)
        }
        let controller = gazeController
        motion.onPose = { yaw, pitch in
            controller.updatePose(yaw: yaw, pitch: pitch)
        }
        motion.start()
        engine.start()
        loadAutoSubtitle()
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

    private func decideInitialModeIfNeeded(size: CGSize) {
        guard !modeDecided else { return }
        let item = engine.currentMediaItem
        if let savedRaw = store.historyRecord(for: item)?.modeRaw,
           let saved = DisplayMode(rawValue: savedRaw) {
            renderState.mode = saved
            modeDecided = true
            return
        }
        if store.defaultModeRaw >= 0,
           let preferred = DisplayMode(rawValue: store.defaultModeRaw) {
            renderState.mode = preferred
            modeDecided = true
            return
        }
        guard size.width > 0, size.height > 0 else { return }
        renderState.mode = DisplayMode.suggested(forAspect: Double(size.width / size.height))
        modeDecided = true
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

    // MARK: - 手势层

    /// 单击处理：眼镜模式+注视开时可靠唤出/关闭注视菜单，
    /// 唤出前先同步控制器开关状态，防同步滞后导致静默无反应。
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

    /// 控制条空白区点击：眼镜模式下同样唤出/关闭注视菜单，
    /// 不让吸收点击的控制条把唤出动作吃掉（按钮本身仍优先）。
    private func handleBarTap() {
        if renderState.glasses, store.gazeSelectionOn {
            handleSingleTap()
        } else {
            touch()
        }
    }

    @ViewBuilder
    private var tapLayer: some View {
        if renderState.glasses, store.gazeSelectionOn {
            // 眼镜模式只挂单击：双击 seek 的排他手势会延迟单击，
            // 用户连点时第二下被判成双击 seek，菜单永远唤不出来。
            // 眼镜模式快进快退走注视菜单按钮与快速横滑，不缺入口。
            Color.clear
                .contentShape(Rectangle())
                .gesture(
                    SpatialTapGesture(count: 1)
                        .onEnded { _ in handleSingleTap() }
                )
        } else {
            Color.clear
                .contentShape(Rectangle())
                .gesture(
                    SpatialTapGesture(count: 2)
                        .onEnded { value in
                            touch()
                            let width = UIScreen.main.bounds.width
                            if value.location.x < width / 2 {
                                engine.seek(by: -10)
                                showToast("-10 秒")
                            } else {
                                engine.seek(by: 10)
                                showToast("+10 秒")
                            }
                        }
                        .exclusively(before:
                            SpatialTapGesture(count: 1)
                                .onEnded { _ in handleSingleTap() }
                        )
                )
        }
    }

    private var gestureLayer: some View {
        tapLayer
            .gesture(
                DragGesture(minimumDistance: 12)
                    .onChanged { value in
                        touch()
                        if dragStartTime == nil { dragStartTime = Date() }
                        // 按拖动起始点分工：左边缘 15% 调亮度、右边缘 15% 调音量、
                        // 中间转视角。与单击/双击/捏合共用原手势层，不新增冲突。
                        if dragZone == nil {
                            let width = UIScreen.main.bounds.width
                            if value.startLocation.x < width * 0.15 {
                                dragZone = .brightness
                                dragStartValue = brightness
                            } else if value.startLocation.x > width * 0.85 {
                                dragZone = .volume
                                dragStartValue = engine.volume
                            } else {
                                dragZone = .view
                            }
                        }
                        let height = max(UIScreen.main.bounds.height, 1)
                        let delta = -Double(value.translation.height) / Double(height) * 1.2
                        switch dragZone {
                        case .brightness:
                            setBrightness(dragStartValue + delta)
                            showHUD(.brightness)
                        case .volume:
                            engine.setVolume(dragStartValue + delta)
                            showHUD(.volume)
                        default:
                            renderState.dragYaw = dragBaseYaw + Float(value.translation.width) * 0.005
                            renderState.dragPitch = dragBasePitch + Float(value.translation.height) * 0.005
                            renderState.dragPitch = min(max(renderState.dragPitch, -1.4), 1.4)
                        }
                    }
                    .onEnded { value in
                        // 眼镜模式手势操控：中间区快速横滑快进/快退 10 秒
                        // （右滑快进、左滑后退），阈值从严防与转视角误触；
                        // 触发后视角恢复拖动前位置。
                        let flickDuration = dragStartTime.map {
                            Date().timeIntervalSince($0)
                        } ?? 1
                        let horizontal = abs(value.translation.width)
                        let vertical = abs(value.translation.height)
                        if renderState.glasses, dragZone == .view,
                           horizontal > 110, horizontal > vertical * 2.5,
                           flickDuration < 0.35 {
                            renderState.dragYaw = dragBaseYaw
                            renderState.dragPitch = dragBasePitch
                            if value.translation.width > 0 {
                                engine.seek(by: 10)
                                showToast("+10 秒")
                            } else {
                                engine.seek(by: -10)
                                showToast("-10 秒")
                            }
                        } else if dragZone == .view || dragZone == nil {
                            dragBaseYaw = renderState.dragYaw
                            dragBasePitch = renderState.dragPitch
                        }
                        dragZone = nil
                        dragStartTime = nil
                        scheduleHideHUD()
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

    // MARK: - 音量 / 亮度 HUD

    private func setBrightness(_ value: Double) {
        brightness = min(max(value, 0), 1)
        UIScreen.main.brightness = CGFloat(brightness)
    }

    private func showHUD(_ kind: HUDKind) {
        hudKind = kind
        hudHideToken += 1
    }

    private func scheduleHideHUD() {
        let token = hudHideToken
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            if hudHideToken == token {
                withAnimation { hudKind = nil }
            }
        }
    }

    /// HUD 眼镜分屏时左右眼各一份（与字幕同做法），单眼居中。
    private var hudOverlay: some View {
        Group {
            if let hudKind {
                if renderState.glasses {
                    HStack(spacing: 0) {
                        hudCard(hudKind).frame(maxWidth: .infinity)
                        hudCard(hudKind).frame(maxWidth: .infinity)
                    }
                } else {
                    hudCard(hudKind)
                }
            }
        }
        .allowsHitTesting(false)
    }

    private func hudCard(_ kind: HUDKind) -> some View {
        let value = kind == .volume ? engine.volume : brightness
        let icon = kind == .volume
            ? (value <= 0.01 ? "speaker.slash.fill" : "speaker.wave.2.fill")
            : "sun.max.fill"
        return VStack(spacing: 8) {
            Image(systemName: icon)
                .font(.title2)
            ProgressView(value: value)
                .frame(width: 110)
                .tint(.white)
            Text("\(Int((value * 100).rounded()))%")
                .font(.caption.monospacedDigit())
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 14))
    }

    // MARK: - 字幕

    private var subtitleOverlay: some View {
        Group {
            if let subtitleText, !subtitleText.isEmpty {
                if renderState.glasses {
                    HStack(spacing: 0) {
                        subtitleLabel(subtitleText)
                            .frame(maxWidth: .infinity)
                        subtitleLabel(subtitleText)
                            .frame(maxWidth: .infinity)
                    }
                } else {
                    subtitleLabel(subtitleText)
                        .frame(maxWidth: .infinity)
                }
            }
        }
        .frame(maxHeight: .infinity, alignment: .bottom)
        .padding(.bottom, store.subtitleBottom)
        .allowsHitTesting(false)
    }

    private func subtitleLabel(_ text: String) -> some View {
        Text(text)
            .font(.system(size: store.subtitleSize, weight: .semibold))
            .multilineTextAlignment(.center)
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 6))
    }

    /// 字幕显示优先级：外部同名/手动文件 > 内嵌字幕轨（FFmpeg cue 或系统 legible）。
    private func updateSubtitleText(at time: Double) {
        if let subtitleTrack {
            subtitleText = subtitleTrack.text(at: time)
        } else if !engine.embeddedCues.isEmpty {
            subtitleText = SubtitleTrack(cues: engine.embeddedCues).text(at: time)
        } else {
            subtitleText = engine.embeddedSubtitleText
        }
    }

    private func loadAutoSubtitle() {
        subtitleTrack = nil
        subtitleText = nil
        if case .sandbox(let filename) = engine.currentMediaItem.source {
            let videoURL = LibraryStore.videosDirectory.appendingPathComponent(filename)
            for ext in ["ass", "srt", "ssa"] {
                let subtitleURL = videoURL.deletingPathExtension()
                    .appendingPathExtension(ext)
                if FileManager.default.fileExists(atPath: subtitleURL.path),
                   let track = SubtitleTrack.load(from: subtitleURL),
                   !track.cues.isEmpty {
                    subtitleTrack = track
                    showToast("已加载同名字幕")
                    break
                }
            }
        }
        updateSubtitleText(at: engine.currentTime)
    }

    private func handleSubtitleImport(_ result: Result<URL, Error>) {
        guard case .success(let url) = result else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let track = SubtitleTrack.load(from: url), !track.cues.isEmpty else {
            showToast("字幕解析失败，支持 SRT / ASS（UTF-8 / GBK）")
            return
        }
        subtitleTrack = track
        subtitleText = track.text(at: engine.currentTime)
        // 沙盒视频：把字幕存到视频同目录（保留原扩展名），下次自动匹配
        if case .sandbox(let filename) = engine.currentMediaItem.source {
            let ext = url.pathExtension.lowercased()
            let base = LibraryStore.videosDirectory
                .appendingPathComponent(filename)
                .deletingPathExtension()
            for oldExt in ["ass", "srt", "ssa"] where oldExt != ext {
                try? FileManager.default.removeItem(
                    at: base.appendingPathExtension(oldExt))
            }
            let destination = base.appendingPathExtension(
                MediaFormats.subtitles.contains(ext) ? ext : "srt")
            try? FileManager.default.removeItem(at: destination)
            try? FileManager.default.copyItem(at: url, to: destination)
        }
        showToast("字幕已加载")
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
            Text(engine.currentMediaItem.title)
                .font(.headline)
                .lineLimit(1)
            Spacer()
            Menu {
                ForEach(DisplayMode.allCases) { mode in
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
                motion.recenter()
                renderState.dragYaw = 0
                renderState.dragPitch = 0
                dragBaseYaw = 0
                dragBasePitch = 0
                showToast("已回正")
            } label: {
                Image(systemName: "scope")
                    .font(.title3)
                    .hitArea44()
            }
            if engine.audioTracks.count > 1 {
                Menu {
                    ForEach(engine.audioTracks) { track in
                        Button {
                            touch()
                            engine.selectAudioTrack(id: track.id)
                            showToast("音轨：\(track.displayTitle)")
                        } label: {
                            if engine.selectedAudioID == track.id {
                                Label(track.displayTitle, systemImage: "checkmark")
                            } else {
                                Text(track.displayTitle)
                            }
                        }
                    }
                } label: {
                    Image(systemName: "waveform")
                        .font(.title3)
                        .hitArea44()
                }
            }
            Menu {
                if !engine.subtitleTracks.isEmpty {
                    Section("内嵌字幕") {
                        ForEach(engine.subtitleTracks) { track in
                            Button {
                                touch()
                                subtitleTrack = nil
                                engine.selectSubtitleTrack(id: track.id)
                                showToast("字幕：\(track.displayTitle)")
                            } label: {
                                if subtitleTrack == nil,
                                   engine.selectedSubtitleID == track.id {
                                    Label(track.displayTitle, systemImage: "checkmark")
                                } else {
                                    Text(track.displayTitle)
                                }
                            }
                        }
                    }
                }
                Button("选择字幕文件（SRT / ASS）") { showSubtitleImporter = true }
                if subtitleTrack != nil || engine.selectedSubtitleID != nil {
                    Button("关闭字幕") {
                        subtitleTrack = nil
                        subtitleText = nil
                        engine.selectSubtitleTrack(id: nil)
                    }
                }
            } label: {
                Image(systemName: "captions.bubble")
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
            if engine.hasPrevious {
                Button { touch(); engine.previous() } label: {
                    Image(systemName: "backward.end.fill").font(.title3).hitArea44()
                }
            }
            Button { touch(); engine.seek(by: -10) } label: {
                Image(systemName: "gobackward.10").font(.title2).hitArea44()
            }
            Button {
                touch()
                engine.togglePlay()
            } label: {
                Image(systemName: engine.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 34))
                    .hitArea44()
            }
            Button { touch(); engine.seek(by: 10) } label: {
                Image(systemName: "goforward.10").font(.title2).hitArea44()
            }
            if engine.hasNext {
                Button { touch(); engine.next() } label: {
                    Image(systemName: "forward.end.fill").font(.title3).hitArea44()
                }
            }
            Text(formatTime(scrubbing ? scrubValue : engine.currentTime))
                .font(.caption.monospacedDigit())
            Slider(
                value: Binding(
                    get: { scrubbing ? scrubValue : engine.currentTime },
                    set: { scrubValue = $0 }
                ),
                in: 0...max(engine.duration, 1),
                onEditingChanged: { editing in
                    touch()
                    scrubbing = editing
                    if !editing {
                        engine.seek(to: scrubValue)
                    }
                }
            )
            .frame(height: 44)
            Text(formatTime(engine.duration))
                .font(.caption.monospacedDigit())
            Menu {
                ForEach(rates, id: \.self) { rate in
                    Button {
                        touch()
                        engine.setRate(rate)
                    } label: {
                        if engine.desiredRate == rate {
                            Label(rateLabel(rate), systemImage: "checkmark")
                        } else {
                            Text(rateLabel(rate))
                        }
                    }
                }
            } label: {
                Text(rateLabel(engine.desiredRate))
                    .font(.subheadline.weight(.medium).monospacedDigit())
                    .hitArea44()
            }
            Button {
                touch()
                engine.loopMode.next()
                showToast(engine.loopMode.title)
            } label: {
                Image(systemName: engine.loopMode.systemImage)
                    .font(.title3)
                    .foregroundStyle(engine.loopMode == .off ? .white.opacity(0.55) : .yellow)
                    .hitArea44()
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 10)
        .contentShape(Rectangle())
        .onTapGesture { handleBarTap() }
    }

    private func rateLabel(_ rate: Double) -> String {
        rate == 1.0 ? "1.0x" : String(format: "%.2gx", rate)
    }

    private func setMode(_ mode: DisplayMode) {
        touch()
        renderState.mode = mode
        modeDecided = true
        store.saveMode(item: engine.currentMediaItem, mode: mode)
        if mode == .convert3D {
            // 转3D 只有眼镜分屏才有立体感，自动打开分屏；
            // 虚拟巨幕场景可叠加（巨幕上播转3D），不切走场景。
            renderState.glasses = true
            showToast("转3D · 眼镜分屏开，强度在调节面板")
        } else if mode != .normal, renderState.scene != .black {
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
        // 场景是普通视频的虚拟巨幕：选中非纯黑场景时自动切普通模式
        // （转3D 可叠加在巨幕上，保持不切），切到全景/左右3D 时保留
        // 场景选择，回到普通/转3D模式自动恢复。
        if scene != .black, renderState.mode != .normal,
           renderState.mode != .convert3D {
            setMode(.normal)
        }
        showToast(scene == .black ? "纯黑" : "\(scene.title)场景")
    }

    // MARK: - 注视菜单动作

    private func handleGazeAction(_ action: GazeAction) {
        touch()
        switch action {
        case .seekBack:
            engine.seek(by: -10)
            showToast("-10 秒")
        case .playPause:
            engine.togglePlay()
        case .seekForward:
            engine.seek(by: 10)
            showToast("+10 秒")
        case .exit:
            dismiss()
        case .volumeDown:
            // 走引擎统一音量状态，AVFoundation 与 FFmpeg 两条路径都生效
            engine.setVolume(engine.volume - 0.1)
        case .volumeUp:
            engine.setVolume(engine.volume + 0.1)
        case .brightnessDown:
            setBrightness(brightness - 0.1)
        case .brightnessUp:
            setBrightness(brightness + 0.1)
        case .cycleRate:
            let current = rates.firstIndex { abs($0 - engine.desiredRate) < 0.001 }
                ?? rates.firstIndex(of: 1.0) ?? 2
            engine.setRate(rates[(current + 1) % rates.count])
        case .scene(let scene):
            setScene(scene)
        case .recenter:
            motion.recenter()
            renderState.dragYaw = 0
            renderState.dragPitch = 0
            dragBaseYaw = 0
            dragBasePitch = 0
            gazeController.reanchor()
            showToast("已回正")
        case .exitGlasses:
            // 转3D 是自动开眼镜的模式：退出眼镜时一并切回普通，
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
            break // 控制器已关闭菜单
        case .previousPhoto, .nextPhoto, .cycleInterval, .cyclePhotoMode:
            break // 图片幻灯专用动作，视频页不会出现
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
                        ForEach(DisplayMode.allCases) { mode in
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
                            if renderState.mode != .normal,
                               renderState.mode != .convert3D {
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
                            Text("普通影片实时估深度生成视差（伪 3D）：强度越大立体感越强，边缘拉扯也越明显。眼镜分屏下生效，可叠加虚拟巨幕场景。")
                                .font(.caption)
                                .foregroundStyle(.white.opacity(0.65))
                        }
                    }
                    sliderRow(title: "瞳距", value: $renderState.ipd, range: -0.12...0.12)
                    sliderRow(title: "缩放", value: $renderState.scale, range: 0.5...3.0)
                    sliderRow(title: "上下偏移", value: $renderState.yOffset, range: -0.25...0.25)
                    sliderRow(title: "字幕大小", value: $store.subtitleSize, range: 14...34)
                    sliderRow(title: "字幕位置", value: $store.subtitleBottom, range: 24...180)
                    sliderRow(title: "音量", value: Binding(
                        get: { engine.volume },
                        set: { engine.setVolume($0) }
                    ), range: 0...1)
                    sliderRow(title: "亮度", value: Binding(
                        get: { brightness },
                        set: { setBrightness($0) }
                    ), range: 0...1)

                    Toggle("眼镜双眼分屏", isOn: $renderState.glasses)
                    Toggle("左右眼交换", isOn: $renderState.swapEyes)
                    Toggle("畸变校正", isOn: $renderState.distortion)

                    HStack {
                        Button("回正视角") {
                            motion.recenter()
                            renderState.dragYaw = 0
                            renderState.dragPitch = 0
                            dragBaseYaw = 0
                            dragBasePitch = 0
                        }
                        Spacer()
                        Button("瞳距校准") {
                            showCalibration = true
                        }
                    }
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
                Button("重试") {
                    engine.load(index: engine.currentIndex, autoplay: true)
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(24)
        .background(.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 16))
        .padding(.horizontal, 40)
    }
}

/// 注视控制器状态同步（单独成 modifier，避免 PlayerView body
/// 修饰符链过长导致编译器类型检查超时）。
/// 注视菜单与手势/面板滑杆共用同一状态：任一处改动都同步到菜单显示。
private struct GazeSyncModifier: ViewModifier {
    let engine: PlayerEngine
    let store: LibraryStore
    let renderState: RenderState
    let brightness: Double
    let controller: GazeController

    func body(content: Content) -> some View {
        content
            .onChange(of: renderState.glasses) { _, glasses in
                controller.glassesMode = glasses
                if !glasses { controller.closeMenu() }
            }
            .onChange(of: store.gazeSelectionOn) { _, on in
                controller.gazeEnabled = on
                if !on { controller.closeMenu() }
            }
            .onChange(of: store.nodConfirmOn) { _, on in
                controller.nodEnabled = on
            }
            .onChange(of: engine.isPlaying) { _, playing in
                controller.isPlaying = playing
            }
            .onChange(of: engine.volume) { _, volume in
                controller.volume = volume
            }
            .onChange(of: brightness) { _, value in
                controller.brightness = value
            }
            .onChange(of: engine.desiredRate) { _, rate in
                controller.rate = rate
            }
            .onChange(of: store.gazeMenuScale) { _, scale in
                controller.menuScale = scale
            }
    }
}

private extension View {
    /// 图标按钮点击区放大到至少 44×44pt（视觉图标大小不变），
    /// 避免点偏落到全屏手势层触发藏控制条/双击 seek。
    func hitArea44() -> some View {
        frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
    }
}
