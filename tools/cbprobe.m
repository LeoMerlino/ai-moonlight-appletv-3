// Dump CoreBluetooth private classes/methods related to pairing (armv7 iOS 8).
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <dlfcn.h>

static void dumpClass(Class cls) {
    if (!cls) return;
    const char *cn = class_getName(cls);
    printf("CLASS %s (super %s)\n", cn, class_getSuperclass(cls) ? class_getName(class_getSuperclass(cls)) : "-");
    unsigned int n = 0;
    Method *ms = class_copyMethodList(cls, &n);
    for (unsigned int i = 0; i < n; i++) {
        SEL s = method_getName(ms[i]);
        const char *sn = sel_getName(s);
        if (strcasestr(sn, "pair") || strcasestr(sn, "encrypt") || strcasestr(sn, "bond") || strcasestr(sn, "security")) {
            printf("  - %s  %s\n", sn, method_getTypeEncoding(ms[i]));
        }
    }
    free(ms);
    ms = class_copyMethodList(object_getClass(cls), &n);
    for (unsigned int i = 0; i < n; i++) {
        SEL s = method_getName(ms[i]);
        const char *sn = sel_getName(s);
        if (strcasestr(sn, "pair") || strcasestr(sn, "encrypt") || strcasestr(sn, "bond") || strcasestr(sn, "security")) {
            printf("  + %s  %s\n", sn, method_getTypeEncoding(ms[i]));
        }
    }
    free(ms);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        setbuf(stdout, NULL);
        void *h = dlopen("/System/Library/Frameworks/CoreBluetooth.framework/CoreBluetooth", RTLD_NOW);
        printf("dlopen=%p err=%s\n", h, dlerror());
        int n = objc_getClassList(NULL, 0);
        Class *classes = malloc(sizeof(Class) * n);
        n = objc_getClassList(classes, n);
        for (int i = 0; i < n; i++) {
            const char *cn = class_getName(classes[i]);
            // only CoreBluetooth image classes
            Dl_info info;
            if (dladdr((void *)classes[i], &info) && info.dli_fname && strstr(info.dli_fname, "CoreBluetooth")) {
                BOOL interesting = strcasestr(cn, "Pair") || strcasestr(cn, "Peripheral") || strcasestr(cn, "Central") || strcasestr(cn, "Security");
                if (interesting || argc > 1) dumpClass(classes[i]);
            }
        }
        free(classes);
    }
    return 0;
}
