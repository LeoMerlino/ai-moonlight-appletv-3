// MLAppliance.m -- registers "Moonlight" as an Apple TV 3 main-menu
// appliance (BackRow classes are resolved at runtime; beigelist loads the
// .frappliance bundle). Same technique as Jellyfin/BHJ ATV3 appliance glue.
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import "MLLog.h"
#import "MLRootView.h"

void ml_legacy_nav_install(void);
void ml_ble_mouse_install(void);
MLRootView *ml_current_root = nil;

#define ML_CATEGORY_ID @"moonlight"

@interface NSObject (MLBackRow)
+ (id)categoryWithName:(NSString *)name identifier:(NSString *)ident preferredOrder:(float)order;
+ (CGRect)interfaceFrame;
+ (CALayer *)rootLayer;
+ (id)sharedApplication;
- (void)setFirstResponder:(id)responder;
- (id)stack;
- (void)popController;
- (void)setTopShelfController:(id)c;
- (void)setApplianceCategories:(id)cats;
- (id)initWithApplianceInfo:(id)info;
- (MLRootView *)mlView;
- (void)setMlView:(MLRootView *)v;
@end

static Class BRWindowCls;
static Class BRApplianceInfoCls;
static Class BRApplianceCategoryCls;
static Class BRBaseApplianceCls;
static Class BRControllerCls;
static Class BRApplicationCls;
static char kViewKey, kCatsKey, kShelfKey;

static IMP ml_override(Class cls, SEL sel, IMP imp) {
    Class sup = class_getSuperclass(cls);
    Method m = class_getInstanceMethod(sup, sel);
    if (!m) { ml_log(@"base class %s lacks %@", class_getName(sup), NSStringFromSelector(sel)); return NULL; }
    class_addMethod(cls, sel, imp, method_getTypeEncoding(m));
    return method_getImplementation(m);
}

// ---- top shelf -------------------------------------------------------------------------
@interface MLTopShelfController : NSObject
@end
@implementation MLTopShelfController
- (void)selectCategoryWithIdentifier:(id)ident {}
- (id)topShelfView { return [[[objc_getClass("BRTopShelfView") alloc] init] autorelease]; }
- (id)mainMenuShelfView { return [[[objc_getClass("BRTopShelfView") alloc] init] autorelease]; }
- (void)refresh {}
@end

// ---- MLApplianceInfo : BRApplianceInfo ---------------------------------------------------
static NSDictionary *ml_bundle_info(void) {
    return [[NSBundle bundleForClass:[MLTopShelfController class]] infoDictionary];
}
static id MLInfo_key(id self, SEL _cmd)  { return [ml_bundle_info() objectForKey:(NSString *)kCFBundleIdentifierKey]; }
static id MLInfo_name(id self, SEL _cmd) {
    NSDictionary *info = ml_bundle_info();
    return [info objectForKey:@"CFBundleDisplayName"] ?: [info objectForKey:(NSString *)kCFBundleNameKey];
}
static id MLInfo_strings(id self, SEL _cmd) { return @"moonlight"; }

// ---- MLAppliance : BRBaseAppliance -------------------------------------------------------
static id (*MLApp_initWithInfo_orig)(id, SEL, id);
static id (*MLApp_init_orig)(id, SEL);

static void ml_app_setup(id self) {
    [self setTopShelfController:[[[MLTopShelfController alloc] init] autorelease]];
    id cat = [BRApplianceCategoryCls categoryWithName:@"Moonlight" identifier:ML_CATEGORY_ID preferredOrder:0];
    [self setApplianceCategories:@[cat]];
    ml_log(@"appliance created");
}
static id MLApp_initWithInfo(id self, SEL _cmd, id info) {
    if ((self = MLApp_initWithInfo_orig(self, _cmd, info))) ml_app_setup(self);
    return self;
}
static id MLApp_init(id self, SEL _cmd) {
    if (MLApp_initWithInfo_orig) return [self initWithApplianceInfo:nil];
    if ((self = MLApp_init_orig(self, _cmd))) ml_app_setup(self);
    return self;
}
static id MLApp_applianceInfo(id self, SEL _cmd) {
    return [[[objc_getClass("MLApplianceInfo") alloc] init] autorelease];
}
static id MLApp_shelf(id self, SEL _cmd) { return objc_getAssociatedObject(self, &kShelfKey); }
static void MLApp_setShelf(id self, SEL _cmd, id c) { objc_setAssociatedObject(self, &kShelfKey, c, OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
static id MLApp_cats(id self, SEL _cmd) { return objc_getAssociatedObject(self, &kCatsKey); }
static void MLApp_setCats(id self, SEL _cmd, id c) { objc_setAssociatedObject(self, &kCatsKey, c, OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
static id MLApp_alias(id self, SEL _cmd, id alias) { return ML_CATEGORY_ID; }
static BOOL MLApp_select(id self, SEL _cmd, id a, id b) { return YES; }

static id MLApp_controller(id self, SEL _cmd, id ident, id args) {
    ml_log(@"controllerForIdentifier: %@", ident);
    id ctl = [[objc_getClass("MLController") alloc] init];
    id app = [objc_getClass("BRApplication") sharedApplication];
    if (app) [app setFirstResponder:ctl];
    else [BRApplicationCls setFirstResponder:ctl];
    return [ctl autorelease];
}

// ---- MLController : BRController ---------------------------------------------------------
static id   (*MLCtl_init_orig)(id, SEL);
static void (*MLCtl_dealloc_orig)(id, SEL);
static void (*MLCtl_activated_orig)(id, SEL);
static void (*MLCtl_deactivated_orig)(id, SEL);
static BOOL (*MLCtl_event_orig)(id, SEL, id);

static id MLCtl_view(id self, SEL _cmd) { return objc_getAssociatedObject(self, &kViewKey); }
static void MLCtl_setView(id self, SEL _cmd, id v) { objc_setAssociatedObject(self, &kViewKey, v, OBJC_ASSOCIATION_RETAIN_NONATOMIC); }

static void ml_exit(id ctl) {
    ml_log(@"exiting app");
    id stack = [ctl stack];
    if (stack) [stack popController];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC * 6 / 10), dispatch_get_main_queue(), ^{
        ml_log(@"forcing exit");
        exit(0);
    });
}

static id MLCtl_init(id self, SEL _cmd) {
    if ((self = MLCtl_init_orig(self, _cmd))) {
        MLRootView *v = [[MLRootView alloc] initWithFrame:[BRWindowCls interfaceFrame]];
        [self setMlView:v];
        [v release];
    }
    return self;
}
static void MLCtl_dealloc(id self, SEL _cmd) {
    [[self mlView].layer removeFromSuperlayer];
    MLCtl_dealloc_orig(self, _cmd);
}
static void MLCtl_activated(id self, SEL _cmd) {
    ml_log(@"controller activated");
    MLCtl_activated_orig(self, _cmd);
    MLRootView *v = [self mlView];
    [[BRWindowCls rootLayer] addSublayer:v.layer];
    ml_current_root = v;
    [v didAppear];
}
static void MLCtl_deactivated(id self, SEL _cmd) {
    ml_log(@"controller deactivated");
    MLRootView *v = [self mlView];
    [v willDisappear];
    [v.layer removeFromSuperlayer];
    if (ml_current_root == v) ml_current_root = nil;
    MLCtl_deactivated_orig(self, _cmd);
}
static BOOL MLCtl_recreate(id self, SEL _cmd) { return YES; }

static int ml_int(id o, SEL sel) { return ((int (*)(id, SEL))objc_msgSend)(o, sel); }

static BOOL MLCtl_event(id self, SEL _cmd, id event) {
    int action = ml_int(event, @selector(remoteAction));
    int value  = ml_int(event, @selector(value));
    ml_log(@"remote action=%d value=%d", action, value);
    bool menu = (action == 1 || action == 2 || action == 65670 || action == 786496);
    MLRootView *view = [self mlView];
    if (view && [view handleRemoteAction:action value:value]) {
        return YES;
    }
    if (menu) {
        ml_exit(self);
        return YES;
    }
    if (MLCtl_event_orig) return MLCtl_event_orig(self, _cmd, event);
    return YES;
}

// ---- registration ----------------------------------------------------------------------------
static __attribute__((constructor)) void ml_register(void) {
    @autoreleasepool {
        if (objc_getClass("MLAppliance")) return;
        if (!objc_getClass("BRBaseAppliance")) {
            ml_log(@"not inside AppleTV.app, not registering");
            return;
        }
        ml_log(@"loading test appliance");
        BRWindowCls = objc_getClass("BRWindow");
        BRApplianceInfoCls = objc_getClass("BRApplianceInfo");
        BRApplianceCategoryCls = objc_getClass("BRApplianceCategory");
        BRBaseApplianceCls = objc_getClass("BRBaseAppliance");
        BRControllerCls = objc_getClass("BRController");
        BRApplicationCls = objc_getClass("BRApplication");
        ml_log(@"classes: BRWindow=%p BRBaseAppliance=%p BRController=%p BRApplianceInfo=%p",
               BRWindowCls, BRBaseApplianceCls, BRControllerCls, BRApplianceInfoCls);
        if (!BRWindowCls || !BRBaseApplianceCls || !BRControllerCls || !BRApplianceInfoCls) return;

        Class info = objc_allocateClassPair(BRApplianceInfoCls, "MLApplianceInfo", 0);
        ml_override(info, @selector(key), (IMP)MLInfo_key);
        ml_override(info, @selector(name), (IMP)MLInfo_name);
        ml_override(info, @selector(localizedStringsFileName), (IMP)MLInfo_strings);
        objc_registerClassPair(info);

        Class app = objc_allocateClassPair(BRBaseApplianceCls, "MLAppliance", 0);
        class_addMethod(app, @selector(setTopShelfController:), (IMP)MLApp_setShelf, "v@:@");
        class_addMethod(app, @selector(setApplianceCategories:), (IMP)MLApp_setCats, "v@:@");
        MLApp_init_orig = (void *)ml_override(app, @selector(init), (IMP)MLApp_init);
        MLApp_initWithInfo_orig = (void *)ml_override(app, @selector(initWithApplianceInfo:), (IMP)MLApp_initWithInfo);
        ml_override(app, @selector(applianceInfo), (IMP)MLApp_applianceInfo);
        ml_override(app, @selector(topShelfController), (IMP)MLApp_shelf);
        ml_override(app, @selector(applianceCategories), (IMP)MLApp_cats);
        ml_override(app, @selector(identifierForContentAlias:), (IMP)MLApp_alias);
        ml_override(app, @selector(handleObjectSelection:userInfo:), (IMP)MLApp_select);
        ml_override(app, @selector(controllerForIdentifier:args:), (IMP)MLApp_controller);
        objc_registerClassPair(app);

        Class ctl = objc_allocateClassPair(BRControllerCls, "MLController", 0);
        class_addMethod(ctl, @selector(mlView), (IMP)MLCtl_view, "@@:");
        class_addMethod(ctl, @selector(setMlView:), (IMP)MLCtl_setView, "v@:@");
        MLCtl_init_orig        = (void *)ml_override(ctl, @selector(init), (IMP)MLCtl_init);
        MLCtl_dealloc_orig     = (void *)ml_override(ctl, @selector(dealloc), (IMP)MLCtl_dealloc);
        MLCtl_activated_orig   = (void *)ml_override(ctl, @selector(controlWasActivated), (IMP)MLCtl_activated);
        MLCtl_deactivated_orig = (void *)ml_override(ctl, @selector(controlWasDeactivated), (IMP)MLCtl_deactivated);
        MLCtl_event_orig       = (void *)ml_override(ctl, @selector(brEventAction:), (IMP)MLCtl_event);
        ml_override(ctl, @selector(recreateOnReselect), (IMP)MLCtl_recreate);
        objc_registerClassPair(ctl);

        ml_log(@"appliance registered");
        ml_ble_mouse_install();
        ml_legacy_nav_install();
    }
}
