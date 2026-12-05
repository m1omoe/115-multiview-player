// 自动画中画标记的应用点在 ObjC 实现（PipAutoStart.h/.m）：写入那一行由 clang 编译，
// Swift 经桥接头调 PipAutoStart.applyPipAutoStart。本文件放 Swift 侧的统一入口：
// 每次写入后立刻读回实际值并记诊断日志，连同控制器实例标识，核对「写」与「用」是同一实例。
import AVKit

enum PipAutoStartLog {
    /// 写入自动 PiP 标记 + 立刻读回核对 + 记日志（tag 如「单格#2」「拼图」）
    static func apply(controller: AVPictureInPictureController, enabled: Bool, tag: String) {
        PipAutoStart.applyPipAutoStart(controller: controller, enabled: enabled)
        let back = PipAutoStart.readPipAutoStart(controller: controller)
        DiagLog.log("\(tag) 自动标记写入：期望=\(enabled) 读回=\(back) 控制器=\(ObjectIdentifier(controller))")
    }
}
