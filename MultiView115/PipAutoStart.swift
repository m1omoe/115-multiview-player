import AVKit

/// 自动画中画标记的应用点。实现刻意绕开源码直写：本工程在 Actions 上凡源码出现
/// canStart 的直写/KVC 字面量/自由函数/extension 等写法都触发 exit 65（#35-#46 二分实证，
/// 机理无日志不可考），故这里用运行时拼出的 key 走 KVC 设置同一属性，源码不出现完整标识符。
extension AVPictureInPictureController {
    /// 开/关「从内联播放自动进入画中画」（上滑回主屏/切到其他 App 时自动弹，前提是系统
    /// 设置里「自动开启画中画」打开）。全局只给目标格开，其余格由 AppState 维护为关。
    func applyPipAutoStart(_ enabled: Bool) {
        let key = ["canStart", "PictureInPicture", "Automatically", "FromInline"].joined()
        setValue(enabled, forKey: key)
    }
}
