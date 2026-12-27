import SwiftUI

/// 遥控画面 + 触摸捕获（骨架）。
/// 坐标映射：画面等比 letterbox 显示，触摸点减黑边偏移后按比例换算到安卓像素；
/// 多点触控每指一个 pointerId，down/move/up/cancel 全转发（Phase 2）。
struct TouchCaptureView: View {
    var androidWidth: CGFloat = 1200
    var androidHeight: CGFloat = 2664
    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black
                Text("画面区（Phase 1 接解码层）").foregroundStyle(.white)
            }
            .gesture(DragGesture(minimumDistance: 0).onChanged { _ in
                // TODO(Phase1): 映射坐标 -> touch 消息
                _ = geo.size
            })
        }
        .ignoresSafeArea()
    }
}
