import AVKit

/// 自动画中画标记的应用点。写在 extension 里、从 PlayerCell 以方法调用触发，不是风格选择：
/// 本工程在 Actions 上对 AVPictureInPictureController 的若干用法会触发 exit 65（v1.1.0 的
/// delegate 属性写、把控制器传给自由函数等均二分实证，机理无日志不可考），方法调用是已验证
/// 可编过的形状（startPictureInPicture 等同理）。
extension AVPictureInPictureController {
    /// 开/关「从内联播放自动进入画中画」（上滑回主屏/切到其他 App 时自动弹，前提是系统
    /// 设置里「自动开启画中画」打开）。全局只给目标格开，其余格由 AppState 维护为关。
    func applyPipAutoStart(_ enabled: Bool) {
        canStartPictureInPictureAutomaticallyFromInline = enabled
    }
}
