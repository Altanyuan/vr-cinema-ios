import CoreMotion
import Foundation
import simd

/// 陀螺仪姿态管理：输出相对回正参考姿态的四元数。
final class MotionManager: ObservableObject {
    private let manager = CMMotionManager()
    private var reference: simd_quatf?
    private var current: simd_quatf = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    private var hasSample = false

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
}
