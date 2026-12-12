#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <os/log.h>
#import "VCamHooks.h"
#import "VCamServer.h"

static UILabel *gStatusBadge = nil;

static UIWindow *vcamKeyWindow(void) {
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if ([scene isKindOfClass:[UIWindowScene class]]) {
            UIWindowScene *ws = (UIWindowScene *)scene;
            for (UIWindow *w in ws.windows) {
                if (w.isKeyWindow) return w;
            }
            if (ws.windows.firstObject) return ws.windows.firstObject;
        }
    }
    return nil;
}

static void vcamUpdateBadge(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *win = vcamKeyWindow();
        if (!win) return;

        if (!gStatusBadge) {
            UILabel *lbl = [[UILabel alloc] initWithFrame:CGRectMake(8, 22, 108, 18)];
            lbl.font = [UIFont monospacedSystemFontOfSize:10 weight:UIFontWeightBold];
            lbl.textColor = [UIColor whiteColor];
            lbl.textAlignment = NSTextAlignmentCenter;
            lbl.layer.cornerRadius = 6;
            lbl.layer.masksToBounds = YES;
            lbl.userInteractionEnabled = NO;
            gStatusBadge = lbl;
        }

        if (gStatusBadge.superview != win) {
            [win addSubview:gStatusBadge];
        }
        [win bringSubviewToFront:gStatusBadge];

        VCamServer *srv = [VCamServer sharedServer];
        if (srv.clientConnected) {
            gStatusBadge.backgroundColor = [[UIColor systemGreenColor] colorWithAlphaComponent:0.80];
            gStatusBadge.text = [NSString stringWithFormat:@"VCam :%u ON", srv.listenPort];
        } else {
            gStatusBadge.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.45];
            gStatusBadge.text = [NSString stringWithFormat:@"VCam :%u", srv.listenPort];
        }
    });
}

__attribute__((constructor))
static void VirtualCamInit(void) {
    @autoreleasepool {
        os_log_error(OS_LOG_DEFAULT, "[VirtualCam] Loaded into %{public}@", [[NSBundle mainBundle] bundleIdentifier]);
        [VCamHooks install];
        [[VCamServer sharedServer] start];

        // Refresh tiny status badge every 1.5s so user can verify dylib is loaded & port status
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            vcamUpdateBadge();
            [NSTimer scheduledTimerWithTimeInterval:1.5 repeats:YES block:^(NSTimer * _Nonnull timer) {
                vcamUpdateBadge();
            }];
        });
    }
}
