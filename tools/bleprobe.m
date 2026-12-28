// Diagnostic BLE central scan probe for Apple TV 3 (armv7 iOS 8).
#import <Foundation/Foundation.h>
#import <CoreBluetooth/CoreBluetooth.h>

static CBCentralManager *gCentral = nil;
static int gFound = 0;
static int gRound = 0;

@interface BleProbeDelegate : NSObject <CBCentralManagerDelegate>
@end

@implementation BleProbeDelegate
- (void)centralManagerDidUpdateState:(CBCentralManager *)central {
    printf("BLE state=%ld isScanning=%d\n", (long)[central state], (int)[central isScanning]);
    fflush(stdout);
    if ([central state] == CBCentralManagerStatePoweredOn) {
        [central scanForPeripheralsWithServices:nil options:nil];
        printf("BLE nil-scan started isScanning=%d\n", (int)[central isScanning]);
        fflush(stdout);
    }
}
- (void)centralManager:(CBCentralManager *)central didDiscoverPeripheral:(CBPeripheral *)peripheral
     advertisementData:(NSDictionary *)advertisementData RSSI:(NSNumber *)RSSI {
    gFound++;
    NSString *name = [peripheral name];
    printf("BLE found #%d name='%s' id=%s rssi=%s adv=%s\n", gFound,
           name ? [name UTF8String] : "",
           [[[peripheral identifier] UUIDString] UTF8String],
           [[RSSI description] UTF8String],
           [[advertisementData description] UTF8String]);
    fflush(stdout);
}
@end

int main(int argc, char **argv) {
    @autoreleasepool {
        setbuf(stdout, NULL);
        int seconds = argc > 1 ? atoi(argv[1]) : 20;
        printf("bleprobe v4 starting for %d s\n", seconds);
        BleProbeDelegate *d = [[BleProbeDelegate alloc] init];
        printf("delegate responds didDiscover=%d\n",
               (int)[d respondsToSelector:@selector(centralManager:didDiscoverPeripheral:advertisementData:RSSI:)]);
        gCentral = [[CBCentralManager alloc] initWithDelegate:d queue:nil options:nil];
        printf("central=%p initial state=%ld\n", gCentral, (long)[gCentral state]);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            gRound++;
            NSArray *svcs = @[[CBUUID UUIDWithString:@"1812"], [CBUUID UUIDWithString:@"180F"], [CBUUID UUIDWithString:@"180D"]];
            [gCentral stopScan];
            [gCentral scanForPeripheralsWithServices:svcs options:@{ CBCentralManagerScanOptionAllowDuplicatesKey: @YES }];
            printf("BLE service-scan started isScanning=%d\n", (int)[gCentral isScanning]);
            fflush(stdout);
        });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            printf("BLE timeout: isScanning=%d found=%d state=%ld\n", (int)[gCentral isScanning], gFound, (long)[gCentral state]);
            [gCentral stopScan];
            CFRunLoopStop(CFRunLoopGetMain());
        });
        CFRunLoopRun();
        printf("bleprobe done found=%d\n", gFound);
    }
    return 0;
}
