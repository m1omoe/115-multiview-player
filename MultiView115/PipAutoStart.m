#import "PipAutoStart.h"

@implementation PipAutoStart

+ (void)applyWithController:(AVPictureInPictureController *)controller enabled:(BOOL)enabled {
    // fallback（#48 实证）：连 ObjC 写该自动启动属性也让 Actions 构建失败，
    // 故此处不再写该属性——自动画中画先下线，手动 PiP、设置页总开关、
    // 双按钮与目标迁移逻辑全部保留，待日后找到可编过的写入口再恢复。
    (void)controller;
    (void)enabled;
}

@end
