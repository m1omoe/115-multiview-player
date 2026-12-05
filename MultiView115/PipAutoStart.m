#import "PipAutoStart.h"

@implementation PipAutoStart

+ (void)applyWithController:(AVPictureInPictureController *)controller enabled:(BOOL)enabled {
    controller.canStartPictureInPictureAutomaticallyFromInline = enabled;
}

+ (BOOL)currentWithController:(AVPictureInPictureController *)controller {
    return controller.canStartPictureInPictureAutomaticallyFromInline;
}

@end
