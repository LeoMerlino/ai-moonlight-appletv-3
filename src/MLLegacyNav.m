// MLLegacyNav.m -- auto-open our single category on Apple TV Software 8.4.
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import "MLLog.h"

@interface NSObject (MLLegacyNav)
- (id)stack;
- (void)pushController:(id)c;
- (void)popController;
- (id)controllerForIdentifier:(id)ident args:(id)args;
@end

static char kOpenedKey;
static void (*BLCat_activated_orig)(id, SEL);

static id ml_our_appliance(id list) {
    Class ml = objc_getClass("MLAppliance");
    if ([list respondsToSelector:@selector(legacyAppliance)]) {
        id a = [list performSelector:@selector(legacyAppliance)];
        return [a isKindOfClass:ml] ? a : nil;
    }
    for (Class c = object_getClass(list); c && ml; c = class_getSuperclass(c)) {
        unsigned n = 0;
        Ivar *ivars = class_copyIvarList(c, &n);
        for (unsigned i = 0; i < n; i++) {
            const char *type = ivar_getTypeEncoding(ivars[i]);
            if (!type || type[0] != '@') continue;
            id v = object_getIvar(list, ivars[i]);
            if (v && [v isKindOfClass:ml]) { free(ivars); return v; }
        }
        free(ivars);
    }
    return nil;
}

static void BLCat_activated(id self, SEL _cmd) {
    BLCat_activated_orig(self, _cmd);
    id app = ml_our_appliance(self);
    if (!app) return;
    if (!objc_getAssociatedObject(self, &kOpenedKey)) {
        objc_setAssociatedObject(self, &kOpenedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        ml_log(@"category list shown: opening MoonlightTest directly");
        id ctl = [app controllerForIdentifier:@"moonlight" args:nil];
        if (ctl) [[self stack] pushController:ctl];
    } else {
        ml_log(@"back from MoonlightTest: closing category list");
        id stack = [self stack];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 4), dispatch_get_main_queue(), ^{
            [stack popController];
        });
    }
}

void ml_legacy_nav_install(void) {
    Class c = objc_getClass("BLAppLegacyCategoryController");
    if (!c) { ml_log(@"BLAppLegacyCategoryController not present"); return; }
    SEL sel = @selector(controlWasActivated);
    Method m = class_getInstanceMethod(c, sel);
    if (!m) { ml_log(@"no controlWasActivated"); return; }
    BLCat_activated_orig = (void (*)(id, SEL))method_getImplementation(m);
    if (!class_addMethod(c, sel, (IMP)BLCat_activated, method_getTypeEncoding(m)))
        method_setImplementation(m, (IMP)BLCat_activated);
    ml_log(@"category list hook installed");
}
