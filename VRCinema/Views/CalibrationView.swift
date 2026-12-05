import SwiftUI
import UIKit

/// 瞳距校准视图：双眼十字对齐图，拖滑杆调到左右十字重合最舒适。
struct CalibrationView: View {
    @EnvironmentObject private var store: LibraryStore
    @Environment(\.dismiss) private var dismiss
    var restoreOrientation: UIInterfaceOrientationMask = .portrait

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            GeometryReader { geometry in
                let halfWidth = geometry.size.width / 2
                HStack(spacing: 0) {
                    eyePanel(offsetX: -store.ipd * halfWidth)
                        .frame(width: halfWidth)
                    eyePanel(offsetX: store.ipd * halfWidth)
                        .frame(width: halfWidth)
                }
            }
            VStack {
                HStack {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.title)
                            .foregroundStyle(.white.opacity(0.85))
                    }
                    Spacer()
                    Text("戴上眼镜，拖动滑杆直到左右十字重合成一个")
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.85))
                    Spacer()
                    Color.clear.frame(width: 32, height: 32)
                }
                .padding()
                Spacer()
                VStack(spacing: 8) {
                    Text("瞳距 \(String(format: "%.3f", store.ipd))")
                        .foregroundStyle(.white)
                        .monospacedDigit()
                    Slider(value: $store.ipd, in: -0.12...0.12)
                        .padding(.horizontal, 40)
                }
                .padding(.bottom, 28)
            }
        }
        .statusBarHidden(true)
        .onAppear { OrientationLock.set(.landscape) }
        .onDisappear { OrientationLock.set(restoreOrientation) }
    }

    private func eyePanel(offsetX: Double) -> some View {
        ZStack {
            Circle()
                .stroke(Color.cyan, lineWidth: 2)
                .frame(width: 120, height: 120)
            Rectangle()
                .fill(Color.cyan)
                .frame(width: 2, height: 160)
            Rectangle()
                .fill(Color.cyan)
                .frame(width: 160, height: 2)
            Circle()
                .fill(Color.yellow)
                .frame(width: 8, height: 8)
        }
        .offset(x: offsetX)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
