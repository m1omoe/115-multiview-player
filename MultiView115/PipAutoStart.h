#import <Foundation/Foundation.h>
#import <AVKit/AVKit.h>

NS_ASSUME_NONNULL_BEGIN

/// 自动画中画标记的 ObjC 应用点。Swift 侧凡写 AVPictureInPictureController 该属性的
/// 写法（直写/KVC/自由函数/extension，#35-#47 二分实证）都让 Actions 构建 exit 65，
/// 故这一行写操作放 ObjC 由 clang 编译，Swift 只调类方法（NS_SWIFT_NAME 固定签名）。
@interface PipAutoStart : NSObject

+ (void)applyWithController:(AVPictureInPictureController *)controller enabled:(BOOL)enabled
    NS_SWIFT_NAME(applyPipAutoStart(controller:enabled:));

/// 读回该属性的实际值（v1.2.2 诊断：每次写入后立刻读回核对，确认写没写进去）
+ (BOOL)currentWithController:(AVPictureInPictureController *)controller
    NS_SWIFT_NAME(readPipAutoStart(controller:));

@end

NS_ASSUME_NONNULL_END
