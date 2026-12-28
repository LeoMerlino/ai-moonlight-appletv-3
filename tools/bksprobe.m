// Query BKSApplicationStateMonitor (armv7 iOS 8).
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <unistd.h>
#include <mach-o/dyld.h>

@interface BKSApplicationStateMonitor : NSObject
- (id)initWithBundleIDs:(NSArray *)bundleIDs states:(unsigned)states;
- (void)setHandler:(id)handler;
- (unsigned)applicationStateForApplication:(NSString *)bundleID;
- (void)updateInterestedBundleIDs:(NSArray *)ids;
- (void)invalidate;
@end

int main(int argc, char **argv) {
    @autoreleasepool {
        setbuf(stdout, NULL);
        char exe[1024]; uint32_t sz = sizeof(exe);
        _NSGetExecutablePath(exe, &sz);
        NSString *mbid = [[NSBundle mainBundle] bundleIdentifier];
        printf("exe=%s pid=%d mainBundleID=%s\n", exe, getpid(), mbid ? [mbid UTF8String] : "(nil)");
        BKSApplicationStateMonitor *m = [[BKSApplicationStateMonitor alloc] initWithBundleIDs:@[] states:0x1f];
        NSMutableArray *ids = [NSMutableArray arrayWithObjects:
            @"com.apple.lowtide", @"com.apple.frontrow.appliance.moonlighttest",
            @"com.apple.SpringBoard", @"com.apple.BTLEServer", @"com.apple.BTServer",
            @"bleprobe_v5", @"bksprobe", @"com.foo.bar", @"", nil];
        for (int i=1;i<argc;i++) [ids addObject:[NSString stringWithUTF8String:argv[i]]];
        for (NSString *b in ids) {
            unsigned s = [m applicationStateForApplication:b];
            printf("state '%s' = %u\n", [b UTF8String], s);
        }
        [m invalidate];
        [m release];
    }
    return 0;
}
