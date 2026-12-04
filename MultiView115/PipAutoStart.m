#import "PipAutoStart.h"

@implementation PipAutoStart

+ (void)applyWithController:(AVPictureInPictureController *)controller enabled:(BOOL)enabled {
    controller.canStartPictureInPictureAutomaticallyFromInline = enabled;
}

@end
