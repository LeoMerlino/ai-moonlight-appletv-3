// MobileSubstrate tweak for BTServer on Apple TV 3 / iOS 8.
// BTServer maps the BackRow appliance's BKSApplicationState 16 to unknown,
// disabling useful CoreBluetooth LE scan parameters. Treat 16 as foreground.
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <stdarg.h>
#include <stdio.h>
#include <unistd.h>

static unsigned (*orig_translate)(id, SEL, unsigned);
static int gHits;

static void blefix_log(const char *fmt, ...) {
    FILE *f = fopen("/var/mobile/Media/blefix.log", "a");
    if (!f) return;
    va_list ap;
    va_start(ap, fmt);
    vfprintf(f, fmt, ap);
    va_end(ap);
    fclose(f);
}

static unsigned repl_translate(id self, SEL _cmd, unsigned state) {
    unsigned r = orig_translate(self, _cmd, state);
    if (state == 16) {
        if (gHits++ < 20) blefix_log("translate: BKS state 16 -> 0x10 (was 0x%x)\n", r);
        return 0x10;
    }
    if (gHits++ < 20) blefix_log("translate: BKS state %u -> 0x%x\n", state, r);
    return r;
}

__attribute__((constructor)) static void atvblefix_init(void) {
    blefix_log("atvblefix loaded pid=%d\n", getpid());
    Class cls = objc_getClass("BTAppInteraction");
    if (!cls) { blefix_log("BTAppInteraction class missing\n"); return; }
    SEL sel = sel_registerName("translateApplicationState:");
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) { blefix_log("translateApplicationState: missing\n"); return; }
    orig_translate = (void *)method_getImplementation(m);
    method_setImplementation(m, (IMP)repl_translate);
    blefix_log("hooked translateApplicationState: orig=%p\n", orig_translate);
}
