// MLClassicBt.m -- classic (BR/EDR) Bluetooth via the private
// BluetoothManager framework, accessed entirely through the ObjC runtime.
//
// Notification names verified against the TV's dyld shared cache; method
// names verified against a live class dump taken on the target
// (tmp/btprobe2.txt).
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>
#import "MLClassicBt.h"
#import "MLLog.h"

#define BTM_FRAMEWORK_PATH \
    "/System/Library/PrivateFrameworks/BluetoothManager.framework/BluetoothManager"

// Note: "Comparision" is the spelling Apple uses.
#define N_DISCOVERED   @"BluetoothDeviceDiscoveredNotification"
#define N_UPDATED      @"BluetoothDeviceUpdatedNotification"
#define N_REMOVED      @"BluetoothDeviceRemovedNotification"
#define N_UNPAIRED     @"BluetoothDeviceUnpairedNotification"
#define N_AVAIL        @"BluetoothAvailabilityChangedNotification"
#define N_CONNOK       @"BluetoothDeviceConnectSuccessNotification"
#define N_CONNFAIL     @"BluetoothDeviceConnectFailedNotification"
#define N_DISCONNOK    @"BluetoothDeviceDisconnectSuccessNotification"
#define N_PINREQ       @"BluetoothPairingPINRequestNotification"
#define N_PASSKEY      @"BluetoothPairingPassKeyDisplayNotification"
#define N_SSPCOMPARE   @"BluetoothPairingUserNumericComparisionNotification"
#define N_SSPCONFIRM   @"BluetoothPairingUserConfirmationNotification"
#define N_PINSUCCESS   @"BluetoothPairingPINResultSuccessNotification"
#define N_PINFAILED    @"BluetoothPairingPINResultFailedNotification"

@implementation MLClassicBt {
    id _manager;               // BluetoothManager sharedInstance (retained)
    BOOL _observersInstalled;
    NSMutableDictionary *_devs;    // lowercase address -> BluetoothDevice
    NSMutableDictionary *_logged;  // name -> first-seen marker
    NSString *_pairingAddr;        // address of the pairing in progress
}

@synthesize delegate = _delegate;

+ (MLClassicBt *)shared {
    static MLClassicBt *s = nil;
    if (!s) s = [[MLClassicBt alloc] init];
    return s;
}

- (instancetype)init {
    self = [super init];
    if (!self) return nil;
    _devs = [[NSMutableDictionary alloc] init];
    _logged = [[NSMutableDictionary alloc] init];
    return self;
}

static void ml_log_once(NSMutableDictionary *dict, NSString *key, NSString *msg) {
    if ([dict objectForKey:key]) return;
    [dict setObject:@YES forKey:key];
    ml_log(@"%@", msg);
}

static void *ml_msg(id obj, SEL sel) { return ((void *(*)(id, SEL))objc_msgSend)(obj, sel); }
static int ml_msgInt(id obj, SEL sel) { return (int)((intptr_t (*)(id, SEL))objc_msgSend)(obj, sel); }
// Calls for methods whose argument(s) are C scalars, not objects. Passing an
// NSNumber there leaves garbage in the argument register and can crash or
// misconfigure the call.
static void ml_call_bool(id obj, SEL sel, BOOL v) {
    ((void (*)(id, SEL, BOOL))objc_msgSend)(obj, sel, v);
}
static void ml_call_uint(id obj, SEL sel, uint32_t v) {
    ((void (*)(id, SEL, uint32_t))objc_msgSend)(obj, sel, v);
}
static void ml_call_int_id(id obj, SEL sel, int v, id arg2) {
    ((void (*)(id, SEL, int, id))objc_msgSend)(obj, sel, v, arg2);
}

- (BOOL)attach {
    if (_manager) return YES;
    void *h = dlopen(BTM_FRAMEWORK_PATH, RTLD_LAZY);
    if (!h) {
        ml_log(@"bt: dlopen BluetoothManager failed: %s", dlerror());
        return NO;
    }
    Class c = objc_getClass("BluetoothManager");
    if (!c) {
        ml_log(@"bt: class BluetoothManager not found");
        return NO;
    }
    id m = (id)ml_msg(c, @selector(sharedInstance));
    if (!m) {
        ml_log(@"bt: sharedInstance returned nil");
        return NO;
    }
    _manager = [m retain];
    ml_call_bool(_manager, @selector(setEnabled:), YES);
    _observersInstalled = YES;

    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserver:self selector:@selector(nfyDiscovered:) name:N_DISCOVERED object:nil];
    [nc addObserver:self selector:@selector(nfyUpdated:) name:N_UPDATED object:nil];
    [nc addObserver:self selector:@selector(nfyRemoved:) name:N_REMOVED object:nil];
    [nc addObserver:self selector:@selector(nfyUnpaired:) name:N_UNPAIRED object:nil];
    [nc addObserver:self selector:@selector(nfyAvail:) name:N_AVAIL object:nil];
    [nc addObserver:self selector:@selector(nfyConnOK:) name:N_CONNOK object:nil];
    [nc addObserver:self selector:@selector(nfyConnFail:) name:N_CONNFAIL object:nil];
    [nc addObserver:self selector:@selector(nfyDisconnOK:) name:N_DISCONNOK object:nil];
    [nc addObserver:self selector:@selector(nfyPINREQ:) name:N_PINREQ object:nil];
    [nc addObserver:self selector:@selector(nfyPASSKEY:) name:N_PASSKEY object:nil];
    [nc addObserver:self selector:@selector(nfySSPCOMPARE:) name:N_SSPCOMPARE object:nil];
    [nc addObserver:self selector:@selector(nfySSPCONFIRM:) name:N_SSPCONFIRM object:nil];
    [nc addObserver:self selector:@selector(nfyPINSUCCESS:) name:N_PINSUCCESS object:nil];
    [nc addObserver:self selector:@selector(nfyPINFAILED:) name:N_PINFAILED object:nil];

    int powered = ml_msgInt(_manager, @selector(powered));
    int enabled = ml_msgInt(_manager, @selector(enabled));
    ml_log(@"bt: attached manager=%p powered=%d enabled=%d", _manager, powered, enabled);
    return YES;
}

- (BOOL)isAttached { return _manager != nil; }

- (id)deviceForAddress:(NSString *)addr {
    if (!addr) return nil;
    NSString *a = [addr lowercaseString];
    id dev = [_devs objectForKey:a];
    if (dev) return dev;
    return nil;
}

// Cache the framework's BluetoothDevice for an address (retained; we outlive
// the framework's own bookkeeping and it must stay valid for setPincode: /
// acceptSSP: calls).
- (void)cacheDevice:(id)dev addr:(NSString *)addr {
    if (!dev || !addr.length) return;
    NSString *a = [addr lowercaseString];
    if (![_devs objectForKey:a]) {
        [_devs setObject:dev forKey:a];
    }
}

- (void)trackFromPairs:(id)arr {
    if (![arr isKindOfClass:[NSArray class]]) return;
    for (id dev in arr) {
        NSString *addr = [[dev performSelector:@selector(address)] lowercaseString];
        if (addr.length) [self cacheDevice:dev addr:addr];
    }
}

- (NSDictionary *)infoForDevice:(id)dev {
    if (!dev) return nil;
    NSString *addr = [[dev performSelector:@selector(address)] lowercaseString] ?: @"";
    NSString *nm = [dev performSelector:@selector(name)] ?: @"";
    unsigned cod = (unsigned)ml_msgInt(dev, @selector(majorClass));
    unsigned minor = (unsigned)ml_msgInt(dev, @selector(minorClass));
    int type = ml_msgInt(dev, @selector(type));
    BOOL paired = (bool)ml_msgInt(dev, @selector(paired));
    BOOL conn = (bool)ml_msgInt(dev, @selector(connected));
    [self cacheDevice:dev addr:addr];
    {
        NSString *lmsg = [NSString stringWithFormat:
                         @"bt: device cod=0x%x major=%u mm=%u minor=0x%x type=%d name='%s' paired=%d connected=%d",
                         cod, (cod >> 8) & 0x1F, (cod >> 13) & 0x3F, minor, type,
                         [nm UTF8String], (int)paired, (int)conn];
        ml_log_once(_logged, [NSString stringWithFormat:@"dev-%@", addr], lmsg);
    }
    return @{
        @"address": addr,
        @"name": nm,
        @"major": [NSNumber numberWithInt:(int)((cod >> 8) & 0x1F)],
        @"minor": [NSNumber numberWithUnsignedInt:minor],
        @"mm": [NSNumber numberWithInt:(int)((cod >> 13) & 0x3F)],
        @"cod": [NSNumber numberWithUnsignedLong:cod],
        @"type": [NSNumber numberWithInt:type],
        @"paired": [NSNumber numberWithBool:paired],
        @"connected": [NSNumber numberWithBool:conn]
    };
}

// Pull the BluetoothDevice out of a notification body.
static id ml_extract_device(NSNotification *n) {
    NSDictionary *info = n.userInfo;
    id d = [info objectForKey:@"device"];
    if ([d respondsToSelector:@selector(address)]) return d;
    d = [n object];
    if ([d respondsToSelector:@selector(address)] &&
        [d respondsToSelector:@selector(name)]) return d;
    for (id v in info.allValues) {
        if ([v isKindOfClass:[NSObject class]] &&
            [v respondsToSelector:@selector(address)] &&
            [v respondsToSelector:@selector(name)]) return v;
    }
    return nil;
}

- (void)btEvent:(NSString *)evt notif:(NSNotification *)n {
    {
        NSDictionary *ui = n.userInfo;
        NSString *lmsg = [NSString stringWithFormat:@"bt: notify %@ object=%@ userInfo=%@",
                          evt, [n object] ?: @"(nil)", ui ?: @{}];
        ml_log_once(_logged, [@"n_" stringByAppendingString:evt], lmsg);
    }
    id dev = ml_extract_device(n);
    // infoForDevice: results are autoreleased; the dispatch below outlives
    // this scope, so bump the count until the main queue consumes it.
    NSDictionary *info = [[self infoForDevice:dev] retain];
    // The display-PIN flow (Apple generates a code the user types into the
    // device) carries the value in userInfo; a 3-6 digit string is the
    // unambiguous shape of one.
    NSString *pin = nil;
    if (([evt isEqualToString:@"pinreq"] || [evt isEqualToString:@"passkey"]) &&
        n.userInfo.count) {
        for (id k in n.userInfo) {
            id v = [n.userInfo objectForKey:k];
            if (![v isKindOfClass:[NSString class]]) continue;
            NSString *s = (NSString *)v;
            if (s.length < 3 || s.length > 6) continue;
            BOOL all = YES;
            for (NSUInteger i = 0; i < s.length; i++) {
                unichar u = [s characterAtIndex:i];
                if (u < L'0' || u > L'9') { all = NO; break; }
            }
            if (all) { pin = [[NSString alloc] initWithString:s]; break; }
        }
    }
    id d = _delegate;
    if (!d) {
        if (info) [info release];
        if (pin) [pin release];
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        SEL s = nil;
        if ([evt isEqualToString:@"discovered"]) s = @selector(classicBtDiscoveredDevice:);
        else if ([evt isEqualToString:@"updated"]) s = @selector(classicBtDeviceUpdated:);
        else if ([evt isEqualToString:@"removed"]) s = @selector(classicBtDeviceRemoved:);
        else if ([evt isEqualToString:@"unpaired"]) s = @selector(classicBtDeviceRemoved:);
        else if ([evt isEqualToString:@"pinreq"]) s = @selector(classicBtPairingPINRequest:);
        else if ([evt isEqualToString:@"passkey"]) s = @selector(classicBtPassKeyDisplay:);
        else if ([evt isEqualToString:@"sspcmp"]) s = @selector(classicBtSSPNumericCompare:);
        else if ([evt isEqualToString:@"sspconfirm"]) s = @selector(classicBtSSPUserConfirmation:);
        else if ([evt isEqualToString:@"pinsuccess"]) s = @selector(classicBtPairingSucceeded:);
        else if ([evt isEqualToString:@"pinfailed"]) s = @selector(classicBtPairingFailed:);
        else if ([evt isEqualToString:@"connok"]) s = @selector(classicBtConnected:);
        else if ([evt isEqualToString:@"connfail"]) s = @selector(classicBtConnectionFailed:);
        if (s && [d respondsToSelector:s]) {
            ((void (*)(id, SEL, id))objc_msgSend)(d, s, info);
        }
        [info release];
        if (pin.length && [d respondsToSelector:@selector(classicBtPinText:)]) {
            ((void (*)(id, SEL, id))objc_msgSend)(d, @selector(classicBtPinText:), (id)pin);
        }
        if (pin) [pin release];
    });
}

// Notification forwarders (one per NSNotificationCenter registration).
- (void)nfyDiscovered:(NSNotification *)n { [self btEvent:@"discovered" notif:n]; }
- (void)nfyUpdated:(NSNotification *)n { [self btEvent:@"updated" notif:n]; }
- (void)nfyRemoved:(NSNotification *)n { [self btEvent:@"removed" notif:n]; }
- (void)nfyUnpaired:(NSNotification *)n { [self btEvent:@"unpaired" notif:n]; }
- (void)nfyAvail:(NSNotification *)n { [self btEvent:@"avail" notif:n]; }
- (void)nfyConnOK:(NSNotification *)n { [self btEvent:@"connok" notif:n]; }
- (void)nfyConnFail:(NSNotification *)n { [self btEvent:@"connfail" notif:n]; }
- (void)nfyDisconnOK:(NSNotification *)n { [self btEvent:@"disconnok" notif:n]; }
- (void)nfyPINREQ:(NSNotification *)n { [self btEvent:@"pinreq" notif:n]; }
- (void)nfyPASSKEY:(NSNotification *)n { [self btEvent:@"passkey" notif:n]; }
- (void)nfySSPCOMPARE:(NSNotification *)n { [self btEvent:@"sspcmp" notif:n]; }
- (void)nfySSPCONFIRM:(NSNotification *)n { [self btEvent:@"sspconfirm" notif:n]; }
- (void)nfyPINSUCCESS:(NSNotification *)n { [self btEvent:@"pinsuccess" notif:n]; }
- (void)nfyPINFAILED:(NSNotification *)n { [self btEvent:@"pinfailed" notif:n]; }

- (void)startScan {
    if (![self attach]) return;
    ml_call_bool(_manager, @selector(setDevicePairingEnabled:), YES);
    ml_call_bool(_manager, @selector(setDeviceScanningEnabled:), YES);
    ml_call_uint(_manager, @selector(scanForServices:), 0xffffffffu);
    int on = ml_msgInt(_manager, @selector(deviceScanningEnabled));
    int progress = ml_msgInt(_manager, @selector(deviceScanningInProgress));
    {
        id pd = (id)[_manager performSelector:@selector(pairedDevices)];
        if (pd) [self trackFromPairs:pd];
        id cd = (id)[_manager performSelector:@selector(connectedDevices)];
        if (cd) [self trackFromPairs:cd];
    }
    ml_log(@"bt: scan requested (enabled=%d inProgress=%d)", on, progress);
}

- (void)stopScan {
    if (!_manager) return;
    ml_call_bool(_manager, @selector(setDeviceScanningEnabled:), NO);
    [_manager performSelector:@selector(resetDeviceScanning)];
    int on = ml_msgInt(_manager, @selector(deviceScanningEnabled));
    ml_log(@"bt: scan stopped (enabled=%d)", on);
}

- (void)startPairingDevice:(NSDictionary *)device {
    if (![self attach]) return;
    NSString *addr = [device objectForKey:@"address"];
    if (!addr.length) {
        ml_log(@"bt: pairing refused: selected row has no address (%@)", device);
        return;
    }
    id dev = [self deviceForAddress:addr];
    if (!dev) {
        ml_log(@"bt: no cached device object for %s", [addr UTF8String]);
        return;
    }
    [_pairingAddr release];
    _pairingAddr = [addr copy];
    ml_call_bool(_manager, @selector(setDevicePairingEnabled:), YES);
    [_manager performSelector:@selector(connectDevice:) withObject:dev];
    ml_log(@"bt: pairing+connect requested for %s", [addr UTF8String]);
}

- (void)cancelPairing {
    if (!_manager) return;
    [_manager performSelector:@selector(cancelPairing)];
    ml_call_bool(_manager, @selector(setDevicePairingEnabled:), NO);
    [_pairingAddr release];
    _pairingAddr = nil;
    ml_log(@"bt: pairing cancelled");
}

- (void)submitPIN:(NSString *)pin {
    if (!_manager) return;
    if (!_pairingAddr.length) {
        ml_log(@"bt: submitPIN ignored, no pairing in progress");
        return;
    }
    id dev = [self deviceForAddress:_pairingAddr];
    if (!dev) {
        ml_log(@"bt: submitPIN failed, no device object for %s", [_pairingAddr UTF8String]);
        return;
    }
    [_manager performSelector:@selector(setPincode:forDevice:)
                   withObject:[pin stringByTrimmingCharactersInSet:
                        [NSCharacterSet whitespaceAndNewlineCharacterSet]]
                   withObject:dev];
    ml_log(@"bt: submitted pincode for %s", [_pairingAddr UTF8String]);
}

- (void)acceptSSP:(NSString *)addr {
    if (!_manager) return;
    id dev = [self deviceForAddress:addr ?: _pairingAddr];
    if (!dev) return;
    // 0 = approve (mirrors the Settings pairing UI's confirm path).
    ml_call_int_id(_manager, @selector(acceptSSP:forDevice:), 0, dev);
    {
        NSString *a = [[dev performSelector:@selector(address)] lowercaseString];
        ml_log(@"bt: acceptSSP(0) for %s", [a UTF8String]);
    }
}

- (NSArray *)pairedDevicesInfo {
    if (![self attach]) return nil;
    id arr = (id)[_manager performSelector:@selector(pairedDevices)];
    if (![arr isKindOfClass:[NSArray class]]) return nil;
    NSMutableArray *out = [NSMutableArray array];
    for (id dev in arr) {
        NSString *addr = [[dev performSelector:@selector(address)] lowercaseString];
        if (addr.length) [self cacheDevice:dev addr:addr];
        NSDictionary *info = [self infoForDevice:dev];
        if (info) [out addObject:info];
    }
    ml_log_once(_logged, @"paired",
                [NSString stringWithFormat:@"bt: pairedDevices count=%lu", (unsigned long)out.count]);
    return out;
}

- (BOOL)unpairDeviceWithAddress:(NSString *)address {
    if (![self attach] || !address.length) return NO;
    id dev = [self deviceForAddress:address];
    if (!dev) {
        [self pairedDevicesInfo];
        dev = [self deviceForAddress:address];
    }
    if (!dev) {
        ml_log(@"bt: cannot forget %@: no cached BluetoothDevice", address);
        return NO;
    }
    [_manager performSelector:@selector(unpairDevice:) withObject:dev];
    ml_log(@"bt: requested unpair for %@", address);
    return YES;
}

@end