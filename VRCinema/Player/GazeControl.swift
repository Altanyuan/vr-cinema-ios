import SwiftUI

/// 注视菜单动作（眼镜模式免手操控，需求文档二期 §3.5）。
enum GazeAction: Equatable {
    case seekBack
    case playPause
    case seekForward
    case exit
    case volumeDown
    case volumeUp
    case brightnessDown
    case brightnessUp
    case scene(VirtualScene)
    case cycleRate
    case recenter
    /// 退出眼镜分屏回单屏：眼镜模式下控制条被注视菜单接管，
    /// 顶部眼镜开关够不着，菜单里必须有这个出口。
    case exitGlasses
    case close
    // 图片幻灯
    case previousPhoto
    case nextPhoto
    case cycleInterval
    case cyclePhotoMode

    /// 调节类按钮：盯住可连发步进（触发/冷却都比普通按钮短），
    /// 点头则步进一次。倍速循环切换同属此类。
    var isAdjust: Bool {
        switch self {
        case .volumeDown, .volumeUp, .brightnessDown, .brightnessUp, .cycleRate:
            return true
        default:
            return false
        }
    }
}

/// 注视菜单种类：视频播放 / 图片幻灯，按钮集不同。
enum GazeMenuKind {
    case video
    case photo
}

struct GazeMenuItem: Identifiable {
    let action: GazeAction
    let title: String
    var systemImage: String = ""
    /// 调节按钮的第二行大字（如 "−" / "+"）；有值时按钮改上下两行排版。
    var detail: String?
    var id: String { "\(action)" }
}

/// 注视菜单几何（视图与命中计算共用，保证所见即所注视）。
/// 100% 为基准尺寸（与旧版三行菜单总面积相当）；默认缩放 88%，
/// 含新增调节行后总面积仍比旧版小约两成。设置页可调 70%–110%。
struct GazeMenuLayout {
    let scale: CGFloat
    var rows: Int = 4

    var padding: CGFloat { 10 * scale }
    var spacing: CGFloat { 6 * scale }
    var titleHeight: CGFloat { 18 * scale }
    var rowHeights: [CGFloat] {
        Array([46, 44, 40, 40].prefix(max(rows, 1))).map { $0 * scale }
    }

    func panelWidth(eyeWidth: CGFloat) -> CGFloat {
        // 面板收在注视舒适区：默认缩放下边缘按钮约 ±20° 转头可达，
        // 太宽会把退出/场景按钮推到畸变边缘难以瞄准
        min(max(eyeWidth * 0.72, 280), 320) * scale
    }

    var panelHeight: CGFloat {
        // 与 panel 视图的 VStack 间距一致：标题 + 四行按钮共 4 个间隔
        padding * 2 + titleHeight
            + rowHeights.reduce(0, +)
            + spacing * CGFloat(rowHeights.count)
    }
}

/// 注视选择 + 点头确认 + 摇头关闭的状态机。
///
/// 菜单世界锚定：打开时记录头部 yaw/pitch 为锚点，之后菜单在眼内
/// 画面上按头部转动反向偏移，屏幕中央准星即注视点；盯住按钮约
/// 1 秒（进度环反馈）触发，移开取消。点头/摇头仅在菜单打开时
/// 武装，且带速度+幅度+冷却三重防误触，正常转头看全景不触发。
@MainActor
final class GazeController: ObservableObject {
    @Published private(set) var menuVisible = false
    @Published private(set) var hoveredAction: GazeAction?
    @Published private(set) var dwellProgress: Double = 0
    /// 菜单中心相对单眼画面中心的偏移（pt），双眼共用。
    @Published private(set) var menuOffset: CGSize = .zero
    @Published var currentScene: VirtualScene = .black
    @Published var isPlaying = false
    /// 音量/亮度/倍速显示值，与播放页手势、面板滑杆共用同一状态，
    /// 由 PlayerView 双向同步进来；菜单里调节走 onAction 回到同一状态。
    @Published var volume: Double = 1
    @Published var brightness: Double = 0.5
    @Published var rate: Double = 1
    /// 菜单缩放（0.7–1.1，默认 0.88），设置页滑杆持久化。
    @Published var menuScale: Double = 0.88
    /// 菜单种类：视频 / 图片幻灯。
    @Published var menuKind: GazeMenuKind = .video
    /// 幻灯间隔（秒）与图片模式名，图片菜单按钮显示用。
    @Published var intervalSeconds: Double = 5
    @Published var photoModeTitle: String = "普通"

    var layout: GazeMenuLayout {
        GazeMenuLayout(scale: CGFloat(min(max(menuScale, 0.7), 1.1)),
                       rows: items.count)
    }

    var onAction: ((GazeAction) -> Void)?
    var gazeEnabled = true
    var nodEnabled = true
    var glassesMode = false
    /// 单眼画面尺寸，由 overlay 视图回填，用于注视命中计算。
    var eyeSize: CGSize = .zero

    // 姿态
    private var hasPose = false
    private var lastYaw = 0.0
    private var lastPitch = 0.0
    private var lastPoseTime = Date.distantPast
    private var anchorYaw = 0.0
    private var anchorPitch = 0.0

    // 注视停留
    private var dwellStart: Date?
    private var cooldownUntil = Date.distantPast
    private var lastActivity = Date.distantPast
    private var reopenCooldownUntil = Date.distantPast

    // 低头唤出
    private var lookDownSince: Date?
    private var lookDownArmed = true

    // 点头检测：基线 -> 快速下压 -> 回升
    private var nodBaseline = 0.0
    private var nodDipStart: Date?
    private var nodDipMin = 0.0
    private var nodDipFast = false
    private var nodPrimedUntil = Date.distantPast

    // 摇头检测：快速横摆 -> 反向回摆
    private enum ShakePhase { case idle, swing, reverse }
    private var shakePhase: ShakePhase = .idle
    private var shakeStartYaw = 0.0
    private var shakeExtremeYaw = 0.0
    private var shakeDirection = 1.0
    private var shakeStartTime = Date.distantPast

    private var gestureCooldownUntil = Date.distantPast
    /// 菜单关闭后点头唤出的冷却，防摇头关闭的余震/连点误重开。
    private var nodSummonCooldownUntil = Date.distantPast

    /// 菜单默认落在准星下方，低头少许即可瞄准。
    private static let baseOffsetY: CGFloat = 30

    /// 普通按钮盯住 1 秒触发；调节按钮 0.5 秒触发、停留连发
    /// （冷却 0.15 秒后进度环重新走满，即每约 0.65 秒步进一次），
    /// 移开视线即停。点头对两类按钮都是立即触发一次。
    private func dwellSeconds(for action: GazeAction) -> Double {
        action.isAdjust ? 0.5 : 1.0
    }

    // MARK: - 菜单布局（视频四行 / 图片四行）

    var items: [[GazeMenuItem]] {
        menuKind == .photo ? photoItems : videoItems
    }

    private var photoItems: [[GazeMenuItem]] {
        let brightnessPercent = Int((brightness * 100).rounded())
        let intervalLabel = "\(Int(intervalSeconds.rounded()))秒"
        return [
            [
                GazeMenuItem(action: .previousPhoto, title: "上一张",
                             systemImage: "backward.fill"),
                GazeMenuItem(action: .playPause,
                             title: isPlaying ? "暂停" : "幻灯播放",
                             systemImage: isPlaying ? "pause.fill" : "play.fill"),
                GazeMenuItem(action: .nextPhoto, title: "下一张",
                             systemImage: "forward.fill"),
                GazeMenuItem(action: .exit, title: "退出", systemImage: "xmark.circle.fill"),
            ],
            [
                GazeMenuItem(action: .brightnessDown,
                             title: "亮度 \(brightnessPercent)%", detail: "−"),
                GazeMenuItem(action: .brightnessUp,
                             title: "亮度 \(brightnessPercent)%", detail: "+"),
                GazeMenuItem(action: .cycleInterval, title: "间隔 \(intervalLabel)",
                             systemImage: "timer"),
                GazeMenuItem(action: .cyclePhotoMode, title: photoModeTitle,
                             systemImage: "view.3d"),
            ],
            VirtualScene.allCases.map {
                GazeMenuItem(action: .scene($0), title: $0.title, systemImage: $0.systemImage)
            },
            [
                GazeMenuItem(action: .recenter, title: "回正视角", systemImage: "scope"),
                GazeMenuItem(action: .exitGlasses, title: "退出眼镜",
                             systemImage: "eyeglasses.slash"),
                GazeMenuItem(action: .close, title: "关闭菜单", systemImage: "eye.slash.fill"),
            ],
        ]
    }

    private var videoItems: [[GazeMenuItem]] {
        let volumePercent = Int((volume * 100).rounded())
        let brightnessPercent = Int((brightness * 100).rounded())
        let rateLabel = rate == 1.0 ? "1.0x" : String(format: "%.2gx", rate)
        return [
            [
                GazeMenuItem(action: .seekBack, title: "后退", systemImage: "gobackward.10"),
                GazeMenuItem(action: .playPause,
                             title: isPlaying ? "暂停" : "播放",
                             systemImage: isPlaying ? "pause.fill" : "play.fill"),
                GazeMenuItem(action: .seekForward, title: "快进", systemImage: "goforward.10"),
                GazeMenuItem(action: .exit, title: "退出", systemImage: "xmark.circle.fill"),
            ],
            [
                GazeMenuItem(action: .volumeDown, title: "音量 \(volumePercent)%", detail: "−"),
                GazeMenuItem(action: .volumeUp, title: "音量 \(volumePercent)%", detail: "+"),
                GazeMenuItem(action: .brightnessDown, title: "亮度 \(brightnessPercent)%", detail: "−"),
                GazeMenuItem(action: .brightnessUp, title: "亮度 \(brightnessPercent)%", detail: "+"),
            ],
            VirtualScene.allCases.map {
                GazeMenuItem(action: .scene($0), title: $0.title, systemImage: $0.systemImage)
            },
            [
                GazeMenuItem(action: .cycleRate, title: "倍速 \(rateLabel)", systemImage: "speedometer"),
                GazeMenuItem(action: .recenter, title: "回正视角", systemImage: "scope"),
                GazeMenuItem(action: .exitGlasses, title: "退出眼镜",
                             systemImage: "eyeglasses.slash"),
                GazeMenuItem(action: .close, title: "关闭菜单", systemImage: "eye.slash.fill"),
            ],
        ]
    }

    /// 每个按钮在面板坐标系（左上角原点）中的矩形。
    func itemRects(panelWidth: CGFloat) -> [(GazeAction, CGRect)] {
        let layout = self.layout
        var result: [(GazeAction, CGRect)] = []
        var y = layout.padding + layout.titleHeight + layout.spacing
        for (rowIndex, row) in items.enumerated() {
            let height = layout.rowHeights[rowIndex]
            let available = panelWidth - layout.padding * 2
                - layout.spacing * CGFloat(row.count - 1)
            let width = available / CGFloat(row.count)
            for (column, item) in row.enumerated() {
                let x = layout.padding + CGFloat(column) * (width + layout.spacing)
                result.append((item.action, CGRect(x: x, y: y, width: width, height: height)))
            }
            y += height + layout.spacing
        }
        return result
    }

    // MARK: - 开关菜单

    func toggleMenu() {
        if menuVisible {
            closeMenu()
        } else {
            openMenu(viaLookDown: false)
        }
    }

    func openMenu(viaLookDown: Bool) {
        // 不再要求 hasPose：姿态还没来时菜单也应能被单击唤出
        // （锚点先用 0，姿态到达后偏移自然接上），避免静默无反应。
        guard gazeEnabled, glassesMode else { return }
        anchorYaw = lastYaw
        // 低头唤出时把锚点抬高：抬头回正过程中菜单扫入准星，
        // 不必继续低头瞄准。
        anchorPitch = viaLookDown ? max(lastPitch + 0.42, -0.18) : lastPitch
        nodBaseline = lastPitch
        nodDipStart = nil
        shakePhase = .idle
        hoveredAction = nil
        dwellProgress = 0
        dwellStart = nil
        cooldownUntil = Date().addingTimeInterval(0.35)
        gestureCooldownUntil = Date().addingTimeInterval(0.4)
        lastActivity = Date()
        menuVisible = true
        updateMenuOffset(yaw: lastYaw, pitch: lastPitch)
    }

    func closeMenu() {
        guard menuVisible else { return }
        menuVisible = false
        hoveredAction = nil
        dwellProgress = 0
        dwellStart = nil
        nodDipStart = nil
        shakePhase = .idle
        // 关闭后须先抬头才允许再次低头唤出，防低头状态下反复弹出
        reopenCooldownUntil = Date().addingTimeInterval(1.5)
        lookDownArmed = false
        lookDownSince = nil
        // 点头唤出冷却 + 基线重置到当前姿态，防关闭余震误重开
        nodSummonCooldownUntil = Date().addingTimeInterval(1.2)
        nodBaseline = lastPitch
    }

    /// 回正后菜单锚点跟随当前姿态，避免菜单被甩出视野。
    func reanchor() {
        anchorYaw = lastYaw
        anchorPitch = lastPitch
        nodBaseline = lastPitch
        updateMenuOffset(yaw: lastYaw, pitch: lastPitch)
    }

    // MARK: - 姿态输入

    func updatePose(yaw: Double, pitch: Double, now: Date = Date()) {
        let dt = now.timeIntervalSince(lastPoseTime)
        var yawVelocity = 0.0
        var pitchVelocity = 0.0
        if hasPose, dt > 0.004, dt < 0.1 {
            yawVelocity = Self.angleDiff(yaw, lastYaw) / dt
            pitchVelocity = (pitch - lastPitch) / dt
        }
        let previousYaw = lastYaw
        lastYaw = yaw
        lastPitch = pitch
        lastPoseTime = now
        hasPose = true
        _ = previousYaw

        guard gazeEnabled, glassesMode else {
            if menuVisible { closeMenu() }
            return
        }

        if !menuVisible {
            updateLookDownWake(pitch: pitch, now: now)
            if menuVisible { return }
            // 菜单关闭时点头唤出（打开时点头仍是确认、摇头仍是关闭）。
            // 沿用同一点头检测（快速下压 ≥7.5° 后回升），正常转头
            // 看片速度慢、无急回升不误弹；基线太低（已在低头看下方）
            // 时不走点头唤出，交给低头唤出，避免双重触发。
            if nodEnabled, now >= gestureCooldownUntil,
               now >= nodSummonCooldownUntil,
               abs(nodBaseline) < 0.45,
               detectNod(pitch: pitch, pitchVelocity: pitchVelocity, now: now) {
                gestureCooldownUntil = now.addingTimeInterval(1.2)
                openMenu(viaLookDown: false)
            }
            return
        }

        updateMenuOffset(yaw: yaw, pitch: pitch)

        // 转头太远菜单已出视野 / 长时间无注视：自动关闭
        if abs(Self.angleDiff(yaw, anchorYaw)) > 1.15
            || abs(pitch - anchorPitch) > 0.95
            || now.timeIntervalSince(lastActivity) > 20 {
            closeMenu()
            return
        }

        updateDwell(now: now)

        if nodEnabled, now >= gestureCooldownUntil {
            if detectNod(pitch: pitch, pitchVelocity: pitchVelocity, now: now) {
                gestureCooldownUntil = now.addingTimeInterval(1.2)
                if let hoveredAction {
                    trigger(hoveredAction, now: now)
                }
                return
            }
            if detectShake(yaw: yaw, yawVelocity: yawVelocity, now: now) {
                gestureCooldownUntil = now.addingTimeInterval(1.2)
                closeMenu()
            }
        }
    }

    /// 低头唤出：pitch 符号经 MotionManager.headYawPitch 对照确认——
    /// pitch = asin(前向向量 y)，抬头为正、低头为负，与 shader
    /// orientRay 同映射。阈值约 -27°（-0.47 rad）停留 0.5 秒唤出，
    /// 比旧版 -35°/0.7 秒顺手；抬头回到 -17° 以上重新武装。
    private func updateLookDownWake(pitch: Double, now: Date) {
        if pitch > -0.30 {
            lookDownArmed = true
            lookDownSince = nil
            return
        }
        guard lookDownArmed, now >= reopenCooldownUntil else { return }
        if pitch < -0.47 {
            if let since = lookDownSince {
                if now.timeIntervalSince(since) >= 0.5 {
                    lookDownArmed = false
                    lookDownSince = nil
                    openMenu(viaLookDown: true)
                }
            } else {
                lookDownSince = now
            }
        } else {
            lookDownSince = nil
        }
    }

    private func updateMenuOffset(yaw: Double, pitch: Double) {
        let scale = max(eyeSize.height, 1) * 0.72
        menuOffset = CGSize(
            width: CGFloat(Self.angleDiff(anchorYaw, yaw)) * scale,
            height: Self.baseOffsetY + CGFloat(pitch - anchorPitch) * scale
        )
    }

    private func updateDwell(now: Date) {
        let hovered = hoveredActionAtCrosshair()
        if hovered != hoveredAction {
            hoveredAction = hovered
            dwellStart = now
            dwellProgress = 0
            if hovered != nil { lastActivity = now }
            return
        }
        guard let hovered, now >= cooldownUntil else {
            dwellProgress = 0
            return
        }
        if dwellStart == nil { dwellStart = now }
        let elapsed = now.timeIntervalSince(dwellStart ?? now)
        let required = dwellSeconds(for: hovered)
        dwellProgress = min(elapsed / required, 1)
        if elapsed >= required {
            trigger(hovered, now: now)
        }
    }

    private func hoveredActionAtCrosshair() -> GazeAction? {
        guard eyeSize.width > 0, eyeSize.height > 0 else { return nil }
        let width = layout.panelWidth(eyeWidth: eyeSize.width)
        // 准星在单眼中心，换算到面板坐标系
        let point = CGPoint(x: width / 2 - menuOffset.width,
                            y: layout.panelHeight / 2 - menuOffset.height)
        for (action, rect) in itemRects(panelWidth: width) {
            if rect.insetBy(dx: -2, dy: -2).contains(point) {
                return action
            }
        }
        return nil
    }

    private func trigger(_ action: GazeAction, now: Date) {
        // 调节按钮短冷却：停留不动即可连发步进；普通按钮 0.9 秒
        // 冷却防连发（如快进误跳多次）
        let cooldown = action.isAdjust ? 0.15 : 0.9
        dwellProgress = 0
        dwellStart = now.addingTimeInterval(cooldown)
        cooldownUntil = now.addingTimeInterval(cooldown)
        lastActivity = now
        onAction?(action)
        if action == .close || action == .exit || action == .exitGlasses {
            closeMenu()
        }
    }

    // MARK: - 点头 / 摇头检测（仅菜单打开时武装）

    /// 点头：相对基线快速下压 ≥0.13 rad（约 7.5°，下压速度 ≥0.55
    /// rad/s）后 0.8 秒内回升 ≥0.11 rad。慢速低头瞄准不触发；
    /// 下压停留超过 0.9 秒视为新姿态，基线重捕。
    private func detectNod(pitch: Double, pitchVelocity: Double, now: Date) -> Bool {
        if pitch < nodBaseline - 0.06, pitchVelocity < -0.55 {
            nodPrimedUntil = now.addingTimeInterval(0.35)
        }
        if nodDipStart == nil {
            if pitch < nodBaseline - 0.13 {
                nodDipStart = now
                nodDipMin = pitch
                nodDipFast = now <= nodPrimedUntil || pitchVelocity < -0.55
            } else if abs(pitch - nodBaseline) < 0.05 {
                nodBaseline = nodBaseline * 0.9 + pitch * 0.1
            }
            return false
        }
        nodDipMin = min(nodDipMin, pitch)
        if pitchVelocity < -0.55 { nodDipFast = true }
        let dipDuration = now.timeIntervalSince(nodDipStart ?? now)
        if pitch >= nodDipMin + 0.11 {
            let fired = nodDipFast && dipDuration <= 0.8
            nodDipStart = nil
            nodBaseline = pitch
            return fired
        }
        if dipDuration > 0.9 {
            nodDipStart = nil
            nodBaseline = pitch
        }
        return false
    }

    /// 摇头：横摆速度 ≥1.05 rad/s 起摆，摆幅 ≥0.20 rad（约 11.5°）
    /// 后反向回摆 ≥0.16 rad。正常转头看全景速度慢、无急反向，不触发。
    private func detectShake(yaw: Double, yawVelocity: Double, now: Date) -> Bool {
        switch shakePhase {
        case .idle:
            if abs(yawVelocity) > 1.05 {
                shakePhase = .swing
                shakeDirection = yawVelocity > 0 ? 1 : -1
                shakeStartYaw = yaw
                shakeExtremeYaw = yaw
                shakeStartTime = now
            }
            return false
        case .swing:
            if shakeDirection > 0 {
                shakeExtremeYaw = max(shakeExtremeYaw, yaw)
            } else {
                shakeExtremeYaw = min(shakeExtremeYaw, yaw)
            }
            if abs(Self.angleDiff(yaw, shakeStartYaw)) >= 0.20 {
                shakePhase = .reverse
            } else if now.timeIntervalSince(shakeStartTime) > 0.5 {
                shakePhase = .idle
            }
            return false
        case .reverse:
            if shakeDirection > 0 {
                shakeExtremeYaw = max(shakeExtremeYaw, yaw)
            } else {
                shakeExtremeYaw = min(shakeExtremeYaw, yaw)
            }
            let reversal = Self.angleDiff(yaw, shakeExtremeYaw) * -shakeDirection
            if reversal >= 0.16, now.timeIntervalSince(shakeStartTime) <= 1.1 {
                shakePhase = .idle
                return true
            }
            if now.timeIntervalSince(shakeStartTime) > 1.1 {
                shakePhase = .idle
            }
            return false
        }
    }

    static func angleDiff(_ a: Double, _ b: Double) -> Double {
        var diff = a - b
        while diff > .pi { diff -= 2 * .pi }
        while diff < -.pi { diff += 2 * .pi }
        return diff
    }
}

// MARK: - 双眼 overlay

/// 眼镜模式注视层：左右眼各一份菜单与准星（与字幕/HUD 同做法，
/// 不做畸变预校正）。菜单随头部转动反向偏移，准星固定眼中心；
/// 两者都只在菜单打开时显示，没菜单时不留准星碍事。
struct GazeMenuOverlay: View {
    @ObservedObject var controller: GazeController

    var body: some View {
        GeometryReader { geo in
            let eyeWidth = geo.size.width / 2
            let eyeHeight = geo.size.height
            ZStack {
                eyeView(eyeWidth: eyeWidth, eyeHeight: eyeHeight)
                    .frame(width: eyeWidth, height: eyeHeight)
                    .position(x: eyeWidth / 2, y: eyeHeight / 2)
                eyeView(eyeWidth: eyeWidth, eyeHeight: eyeHeight)
                    .frame(width: eyeWidth, height: eyeHeight)
                    .position(x: eyeWidth * 1.5, y: eyeHeight / 2)
            }
            .onAppear {
                controller.eyeSize = CGSize(width: eyeWidth, height: eyeHeight)
            }
            .onChange(of: geo.size) { _, size in
                controller.eyeSize = CGSize(width: size.width / 2, height: size.height)
            }
        }
        .allowsHitTesting(false)
    }

    private func eyeView(eyeWidth: CGFloat, eyeHeight: CGFloat) -> some View {
        ZStack {
            // 菜单与准星只在菜单打开时显示：没菜单时画面中央不留
            // 圆圈白点，免得看片时碍事。关闭立即淡出。
            if controller.menuVisible {
                panel(eyeWidth: eyeWidth)
                    .position(x: eyeWidth / 2 + controller.menuOffset.width,
                              y: eyeHeight / 2 + controller.menuOffset.height)
                    .transition(.opacity)
                crosshair
                    .position(x: eyeWidth / 2, y: eyeHeight / 2)
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.2), value: controller.menuVisible)
    }

    private var crosshair: some View {
        ZStack {
            Circle()
                .stroke(Color.white.opacity(0.45), lineWidth: 2)
                .frame(width: 34, height: 34)
            if controller.dwellProgress > 0 {
                Circle()
                    .trim(from: 0, to: controller.dwellProgress)
                    .stroke(Color.orange, style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
                    .frame(width: 34, height: 34)
                    .rotationEffect(.degrees(-90))
            }
            Circle()
                .fill(Color.white.opacity(0.9))
                .frame(width: 5, height: 5)
        }
        .scaleEffect(controller.hoveredAction != nil ? 1.12 : 1)
        .animation(.easeOut(duration: 0.15), value: controller.hoveredAction)
    }

    private func panel(eyeWidth: CGFloat) -> some View {
        let layout = controller.layout
        let width = layout.panelWidth(eyeWidth: eyeWidth)
        return VStack(spacing: layout.spacing) {
            HStack {
                Text("注视菜单")
                    .font(.system(size: 13 * layout.scale, weight: .semibold))
                Spacer()
                Text("盯住触发 · 点头确认 · 摇头关闭")
                    .font(.system(size: 10 * layout.scale))
                    .foregroundStyle(.white.opacity(0.65))
            }
            .frame(height: layout.titleHeight)
            ForEach(Array(controller.items.enumerated()), id: \.offset) { rowIndex, row in
                HStack(spacing: layout.spacing) {
                    ForEach(row) { item in
                        button(item, layout: layout)
                    }
                }
                .frame(height: layout.rowHeights[rowIndex])
            }
        }
        .padding(layout.padding)
        .frame(width: width, height: layout.panelHeight)
        .background(.black.opacity(0.72),
                    in: RoundedRectangle(cornerRadius: 18 * layout.scale))
        .overlay(
            RoundedRectangle(cornerRadius: 18 * layout.scale)
                .stroke(Color.white.opacity(0.16), lineWidth: 1)
        )
        .foregroundStyle(.white)
    }

    private func button(_ item: GazeMenuItem, layout: GazeMenuLayout) -> some View {
        let hovered = controller.hoveredAction == item.action
        let selected: Bool = {
            if case .scene(let scene) = item.action {
                return scene == controller.currentScene
            }
            return false
        }()
        return ZStack {
            if let detail = item.detail {
                // 调节按钮：上行名称+当前百分比，下行 −/+ 大字
                VStack(spacing: 1) {
                    Text(item.title)
                        .font(.system(size: 10.5 * layout.scale, weight: .medium))
                        .monospacedDigit()
                    Text(detail)
                        .font(.system(size: 17 * layout.scale, weight: .semibold))
                }
            } else {
                HStack(spacing: 4 * layout.scale) {
                    Image(systemName: item.systemImage)
                        .font(.system(size: 15 * layout.scale))
                    Text(item.title)
                        .font(.system(size: 12 * layout.scale, weight: .medium))
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            hovered ? Color.orange.opacity(0.85) : Color.white.opacity(0.12),
            in: RoundedRectangle(cornerRadius: 12 * layout.scale)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12 * layout.scale)
                .stroke(selected ? Color.orange : Color.clear, lineWidth: 2)
        )
        .scaleEffect(hovered ? 1.04 : 1)
        .animation(.easeOut(duration: 0.12), value: hovered)
    }
}
