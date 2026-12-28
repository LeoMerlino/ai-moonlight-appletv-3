// MLBluetoothTweak.m -- diagnostic hooks for Apple TV 3 Settings Bluetooth.
//
// The stock SettingsBluetoothController lists only classic Bluetooth devices
// with type 0x18 (keyboards). Earlier we widened the list to show other
// devices, but repeated discovery updates created duplicate rows because each
// notification carries a fresh BluetoothDevice instance. Keep this hook as a
// logger only for now; BLE HID mice are handled separately via CoreBluetooth.
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import "MLLog.h"

@interface NSObject (MLBTDevice)
- (NSString *)name;
- (NSString *)address;
- (int)type;
- (BOOL)connected;
- (BOOL)paired;
@end

static void (*gOrigAdd)(id, SEL, id, BOOL);
static NSMutableDictionary *gBTSeen;

static int ml_bt_type(id dev) {
    if (!dev || ![dev respondsToSelector:@selector(type)]) return -1;
    return ((int (*)(id, SEL))objc_msgSend)(dev, @selector(type));
}
static BOOL ml_bt_bool(id dev, SEL sel) {
    if (!dev || ![dev respondsToSelector:sel]) return NO;
    return ((BOOL (*)(id, SEL))objc_msgSend)(dev, sel);
}
static NSString *ml_bt_str(id dev, SEL sel) {
    if (!dev || ![dev respondsToSelector:sel]) return nil;
    id v = ((id (*)(id, SEL))objc_msgSend)(dev, sel);
    return [v isKindOfClass:[NSString class]] ? (NSString *)v : nil;
}

static void ml_bt_log_device(const char *where, id dev) {
    if (!dev) return;
    NSString *name = ml_bt_str(dev, @selector(name));
    NSString *addr = ml_bt_str(dev, @selector(address));
    int type = ml_bt_type(dev);
    BOOL connected = ml_bt_bool(dev, @selector(connected));
    BOOL paired = ml_bt_bool(dev, @selector(paired));
    if (!gBTSeen) gBTSeen = [[NSMutableDictionary alloc] init];
    NSString *key = addr.length ? addr : [NSString stringWithFormat:@"%p", dev];
    NSString *desc = [NSString stringWithFormat:@"name='%@' type=%d connected=%d paired=%d",
                      name ?: @"", type, connected ? 1 : 0, paired ? 1 : 0];
    NSString *old = [gBTSeen objectForKey:key];
    if (!old || ![old isEqualToString:desc]) {
        [gBTSeen setObject:desc forKey:key];
        ml_log(@"bt: %s %@ %@", where, key, desc);
    }
}

static void ml_bt_add(id self, SEL _cmd, id device, BOOL forceReload) {
    if (device) ml_bt_log_device("seen", device);
    if (gOrigAdd) gOrigAdd(self, _cmd, device, forceReload);
}

static BOOL ml_bt_swizzle(Class cls, SEL sel, IMP newImp, IMP *oldOut) {
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return NO;
    if (oldOut) *oldOut = method_getImplementation(m);
    method_setImplementation(m, newImp);
    return YES;
}

static void ml_bt_dump_class(Class cls) {
    if (!cls) return;
    ml_log(@"bt: == class %s (super %s)", class_getName(cls),
           class_getSuperclass(cls) ? class_getName(class_getSuperclass(cls)) : "nil");
    unsigned int n = 0;
    Method *ms = class_copyMethodList(cls, &n);
    for (unsigned int i = 0; i < n; i++) {
        ml_log(@"bt:   - %s [%s]", sel_getName(method_getName(ms[i])),
               method_getTypeEncoding(ms[i]));
    }
    free(ms);
    ms = class_copyMethodList(object_getClass(cls), &n);
    for (unsigned int i = 0; i < n; i++) {
        ml_log(@"bt:   + %s [%s]", sel_getName(method_getName(ms[i])),
               method_getTypeEncoding(ms[i]));
    }
    free(ms);
    Ivar *ivs = class_copyIvarList(cls, &n);
    for (unsigned int i = 0; i < n; i++) {
        ml_log(@"bt:   ivar %s type=%s", ivar_getName(ivs[i]), ivar_getTypeEncoding(ivs[i]));
    }
    free(ivs);
}

void ml_bt_tweak_install(void) {
    Class cls = objc_getClass("SettingsBluetoothController");
    if (!cls) {
        ml_log(@"bt: SettingsBluetoothController not found");
        return;
    }
    ml_bt_dump_class(cls);
    BOOL a = ml_bt_swizzle(cls, NSSelectorFromString(@"_addToAvailableDevicesIfNecessary:forceReload:"),
                           (IMP)ml_bt_add, (IMP *)&gOrigAdd);
    ml_log(@"bt: settings logging hook installed (add=%d)", a);
}
