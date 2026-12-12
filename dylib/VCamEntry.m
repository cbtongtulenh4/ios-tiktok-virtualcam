#import <Foundation/Foundation.h>
#import "VCamHooks.h"
#import "VCamServer.h"

__attribute__((constructor))
static void VirtualCamInit(void) {
    @autoreleasepool {
        NSLog(@"[VirtualCam] Loaded into %@", [[NSBundle mainBundle] bundleIdentifier]);
        [VCamHooks install];
        [[VCamServer sharedServer] start];
    }
}
