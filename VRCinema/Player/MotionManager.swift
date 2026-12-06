import CoreMotion
import Foundation
import simd
import UIKit

/// 陀螺仪姿态管理：输出相对回正参考姿态的四元数。
final class MotionManager: ObservableObject {
    private let manager = CMMotionManager()
    private var reference: simd_quatf?
    private var current: simd_quatf = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    private var hasSample = false

    /// 头部朝向回调（yaw 向右为正、pitch 向上为正，弧度），
    /// 注视选择/点头摇头检测用；主线程回调，约 60Hz。
    var onPose: ((Double, Double) -> Void)?

    var isAvailable: Bool { manager.isDeviceMotionAvailable }

    func start() {
        guard manager.isDeviceMotionAvailable, !manager.isDeviceMotionActive else { return }
        manager.deviceMotionUpdateInterval = 1.0 / 60.0
        manager.startDeviceMotionUpdates(using: .xArbitraryZVertical, to: .main) { [weak self] motion, _ in
            guard let self, let motion else { return }
            let q = motion.attitude.quaternion
            self.current = simd_quatf(ix: Float(q.x), iy: Float(q.y), iz: Float(q.z), r: Float(q.w))
            if !self.hasSample {
                self.hasSample = true
                self.reference = self.current
            }
            if let onPose = self.onPose {
                let pose = self.headYawPitch()
                onPose(pose.yaw, pose.pitch)
            }
        }
    }

    func stop() {
        manager.stopDeviceMotionUpdates()
    }

    /// 一键回正：把当前朝向设为正前方。
    func recenter() {
        reference = current
    }

    /// 相对参考姿态的旋转（参考系下表达），供着色器旋转视线。
    func relativeQuaternion() -> simd_quatf {
        guard let reference, hasSample else {
            return simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
        }
        let inverse = simd_quatf(ix: -reference.imag.x,
                                 iy: -reference.imag.y,
                                 iz: -reference.imag.z,
                                 r: reference.real)
        return simd_normalize(inverse * current)
    }

    /// 头部前向在世界系中的 yaw/pitch，与 Shaders.metal 的
    /// orientRay 对相机前向 (0,0,-1) 的变换保持一致，
    /// 保证注视菜单偏移方向与画面转动方向吻合。
    func headYawPitch() -> (yaw: Double, pitch: Double) {
        let quat = relativeQuaternion()
        // 相机前向 ray=(0,0,-1)，两种横屏朝向下 dev 均为 (0,0,-1)
        let ref = quat.act(SIMD3<Float>(0, 0, -1))
        let world: SIMD3<Float>
        if currentLandscapeFlip() == 0 {
            world = SIMD3<Float>(-ref.y, ref.x, ref.z)
        } else {
            world = SIMD3<Float>(ref.y, -ref.x, ref.z)
        }
        let yaw = atan2(Double(world.x), Double(-world.z))
        let pitch = asin(min(max(Double(world.y), -1), 1))
        return (yaw, pitch)
    }

    private func currentLandscapeFlip() -> Int32 {
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene }).first else { return 0 }
        // landscapeLeft：手机顶部朝右；landscapeRight：顶部朝左
        return scene.interfaceOrientation == .landscapeLeft ? 1 : 0
    }
}
