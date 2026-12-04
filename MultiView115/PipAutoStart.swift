import AVKit

/// 把自动画中画标记写到控制器上。单独成文件不是风格选择：往 AVPictureInPictureController
/// 写属性的代码放进 PlayerCell.swift 会让 Actions 构建 exit 65（v1.1.0 的 delegate 属性写、
/// v1.1.1 的 canStart 属性直写与 KVC 写均二分实证，机理无日志不可考），隔离到本文件规避。
func applyPipAutoStart(_ ctrl: AVPictureInPictureController, _ enabled: Bool) {
    // 二分第42次：函数体暂空（调用点保留），验证失败是否只由那一行属性写引起（#42 本身是 runner 未接单的基础设施失败；#43 同树 exit 65，本次原样再验环境抖动）
    _ = ctrl
    _ = enabled
}
