// MLDevHooks.m -- commands over /var/mobile/Media/ml_cmd.txt:
//   open | shot | reload | select | up | down | play | refresh | pair | stop
//   bleopen | bleclose          (jump straight to / out of the BT mouse overlay)
//   pin <NNNN>   (submit a BT PIN for the classic pairing in progress)
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import "MLLog.h"
#import "MLRootView.h"
#import "MLClassicBt.h"

extern MLRootView *ml_current_root;

#define ML_CMD  @"/var/mobile/Media/ml_cmd.txt"
#define ML_SHOT @"/var/mobile/Media/ml_shot.png"

@interface NSObject (MLDevBackRow)
+ (CALayer *)rootLayer;
+ (CGRect)interfaceFrame;
@end

static UIImage *ml_screen_image(void) {
    Class win = objc_getClass("BRWindow");
    CALayer *root = [win rootLayer];
    if (!root) return nil;
    CGRect r = [win interfaceFrame];
    UIGraphicsBeginImageContextWithOptions(r.size, YES, 1);
    [root renderInContext:UIGraphicsGetCurrentContext()];
    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return img;
}

static void ml_remote(int action) {
    MLRootView *r = ml_current_root;
    if (!r) return;
    [r handleRemoteAction:action value:1];
    [r handleRemoteAction:action value:0];
}

static void ml_poll(void) {
    NSString *cmd = [NSString stringWithContentsOfFile:ML_CMD encoding:NSUTF8StringEncoding error:NULL];
    cmd = [cmd stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (cmd.length) {
        [[NSFileManager defaultManager] removeItemAtPath:ML_CMD error:NULL];
        ml_log(@"dev command: %@", cmd);
        if ([cmd isEqualToString:@"shot"]) {
            NSData *png = UIImagePNGRepresentation(ml_screen_image());
            [png writeToFile:ML_SHOT atomically:YES];
            ml_log(@"shot wrote %lu bytes", (unsigned long)png.length);
        } else if ([cmd isEqualToString:@"reload"]) {
            exit(0);
        } else if ([cmd isEqualToString:@"select"] || [cmd isEqualToString:@"pair"]) {
            ml_remote(5);
        } else if ([cmd isEqualToString:@"up"]) {
            ml_remote(3);
        } else if ([cmd isEqualToString:@"down"]) {
            ml_remote(4);
        } else if ([cmd isEqualToString:@"play"]) {
            ml_remote(16);
        } else if ([cmd isEqualToString:@"left"]) {
            ml_remote(6);
        } else if ([cmd isEqualToString:@"right"]) {
            ml_remote(7);
        } else if ([cmd isEqualToString:@"forward"]) {
            ml_remote(18);
        } else if ([cmd isEqualToString:@"rewind"]) {
            ml_remote(19);
        } else if ([cmd isEqualToString:@"stop"] || [cmd isEqualToString:@"menu"]) {
            MLRootView *r = ml_current_root;
            if (r && [r isStreaming]) [r disconnectStream];
            else if (r) [r handleRemoteAction:1 value:1];
        } else if ([cmd isEqualToString:@"refresh"]) {
            [ml_current_root refresh];
        } else if ([cmd isEqualToString:@"bleopen"]) {
            MLRootView *r = ml_current_root;
            if (r) [r showBlePairing];
        } else if ([cmd isEqualToString:@"bleclose"]) {
            MLRootView *r = ml_current_root;
            if (r) [r closeBlePairing];
        } else if ([cmd isEqualToString:@"open"]) {
            if (ml_current_root) {
                ml_log(@"open ignored: controller already active");
            } else {
                id mgr = [objc_getClass("BRApplicationStackManager") performSelector:@selector(singleton)];
                id ctl = [[[objc_getClass("MLController") alloc] init] autorelease];
                if (mgr && ctl) [[mgr performSelector:@selector(stack)] performSelector:@selector(pushController:) withObject:ctl];
            }
        } else if ([cmd hasPrefix:@"test "]) {
            [ml_current_root refresh];
        } else if ([cmd hasPrefix:@"pin "]) {
            [[MLClassicBt shared] submitPIN:[cmd substringFromIndex:4]];
        }
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{ ml_poll(); });
}

static __attribute__((constructor)) void ml_dev_start(void) {
    if (!objc_getClass("BRBaseAppliance")) return;
    dispatch_async(dispatch_get_main_queue(), ^{ ml_poll(); });
}
