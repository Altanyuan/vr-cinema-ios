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

    private let rates: [Double] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]
    private let hideTimer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    init(items: [MediaItem], startIndex: Int, store: LibraryStore) {
        self.store = store
        _engine = StateObject(wrappedValue: PlayerEngine(items: items, startIndex: startIndex, store: store))
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            MetalVideoView(engine: engine, renderState: renderState, motion: motion)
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
            subtitleText = subtitleTrack?.text(at: time)
        }
        .onChange(of: engine.videoSize) { _, size in
            decideInitialModeIfNeeded(size: size)
        }
        .onChange(of: engine.currentIndex) { _, _ in
            modeDecided = false
            loadAutoSubtitle()
            decideInitialModeIfNeeded(size: engine.videoSize)
        }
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
        OrientationLock.set(.landscape)
        renderState.ipd = store.ipd
        renderState.distortion = store.distortionOn
        motion.start()
        engine.start()
        loadAutoSubtitle()
        touch()
    }

    private func onDisappear() {
        engine.teardown()
        motion.stop()
        store.ipd = renderState.ipd
        store.distortionOn = renderState.distortion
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

    private var gestureLayer: some View {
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
                            .onEnded { _ in
                                touch()
                                withAnimation { showControls.toggle() }
                                if !showControls { showPanel = false }
                            }
                    )
            )
            .gesture(
                DragGesture(minimumDistance: 12)
                    .onChanged { value in
                        touch()
                        renderState.dragYaw = dragBaseYaw + Float(value.translation.width) * 0.005
                        renderState.dragPitch = dragBasePitch + Float(value.translation.height) * 0.005
                        renderState.dragPitch = min(max(renderState.dragPitch, -1.4), 1.4)
                    }
                    .onEnded { _ in
                        dragBaseYaw = renderState.dragYaw
                        dragBasePitch = renderState.dragPitch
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

    private func loadAutoSubtitle() {
        subtitleTrack = nil
        subtitleText = nil
        if case .sandbox(let filename) = engine.currentMediaItem.source {
            let videoURL = LibraryStore.videosDirectory.appendingPathComponent(filename)
            let srtURL = videoURL.deletingPathExtension().appendingPathExtension("srt")
            if FileManager.default.fileExists(atPath: srtURL.path) {
                subtitleTrack = SubtitleTrack.load(from: srtURL)
                if subtitleTrack != nil {
                    showToast("已加载同名字幕")
                }
            }
        }
    }

    private func handleSubtitleImport(_ result: Result<URL, Error>) {
        guard case .success(let url) = result else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let track = SubtitleTrack.load(from: url), !track.cues.isEmpty else {
            showToast("字幕解析失败，仅支持 SRT")
            return
        }
        subtitleTrack = track
        subtitleText = track.text(at: engine.currentTime)
        // 沙盒视频：把字幕存到视频同目录，下次自动匹配
        if case .sandbox(let filename) = engine.currentMediaItem.source {
            let destination = LibraryStore.videosDirectory
                .appendingPathComponent(filename)
                .deletingPathExtension()
                .appendingPathExtension("srt")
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
            Button {
                touch()
                renderState.glasses.toggle()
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
            Menu {
                Button("选择字幕文件（SRT）") { showSubtitleImporter = true }
                if subtitleTrack != nil {
                    Button("关闭字幕") {
                        subtitleTrack = nil
                        subtitleText = nil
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
        .onTapGesture { touch() }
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
        .onTapGesture { touch() }
    }

    private func rateLabel(_ rate: Double) -> String {
        rate == 1.0 ? "1.0x" : String(format: "%.2gx", rate)
    }

    private func setMode(_ mode: DisplayMode) {
        touch()
        renderState.mode = mode
        modeDecided = true
        store.saveMode(item: engine.currentMediaItem, mode: mode)
        showToast(mode.title)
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

                    sliderRow(title: "瞳距", value: $renderState.ipd, range: -0.12...0.12)
                    sliderRow(title: "缩放", value: $renderState.scale, range: 0.5...3.0)
                    sliderRow(title: "上下偏移", value: $renderState.yOffset, range: -0.25...0.25)
                    sliderRow(title: "字幕大小", value: $store.subtitleSize, range: 14...34)
                    sliderRow(title: "字幕位置", value: $store.subtitleBottom, range: 24...180)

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
                        renderState.resetView()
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

private extension View {
    /// 图标按钮点击区放大到至少 44×44pt（视觉图标大小不变），
    /// 避免点偏落到全屏手势层触发藏控制条/双击 seek。
    func hitArea44() -> some View {
        frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
    }
}
