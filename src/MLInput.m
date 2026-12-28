// MLInput.m -- capture Bluetooth HID keyboard/mouse/gamepad events on iOS 8.
//
// Apple TV 3 on iOS 8 has no usable GameController framework, so we tap the
// IOHIDEventSystemClient event stream via IOKit private functions resolved
// dynamically. Keyboard events, mouse motion/buttons/scroll, and generic HID
// gamepad button/axis events are translated into Moonlight input events.
#import "MLInput.h"
#import "MLLog.h"
#import "Limelight.h"

#import <CoreFoundation/CoreFoundation.h>
#import <dlfcn.h>
#import <math.h>
#import <string.h>

typedef struct __IOHIDEvent *IOHIDEventRef;
typedef struct __IOHIDEventQueue *IOHIDEventQueueRef;
typedef struct __IOHIDEventSystemClient *IOHIDEventSystemClientRef;

typedef void (*IOHIDEventCallback)(void *target, void *refcon,
                                   IOHIDEventQueueRef queue, IOHIDEventRef event);

// HID event types (IOHIDEventTypes.h)
#define HID_EVENT_BUTTON      ML_INPUT_GAMEPAD_BUTTON
#define HID_EVENT_KEYBOARD    3
#define HID_EVENT_TRANSLATION ML_INPUT_GAMEPAD_TRANSLATION
#define HID_EVENT_ROTATION    ML_INPUT_GAMEPAD_ROTATION
#define HID_EVENT_SCROLL      6
#define HID_EVENT_MOUSE       17

// HID event fields = (type << 16) + offset
#define HID_FIELD_KEY_USAGE_PAGE 0x30000
#define HID_FIELD_KEY_USAGE      0x30001
#define HID_FIELD_KEY_DOWN       0x30002
#define HID_FIELD_KEY_REPEAT     0x30003
#define HID_FIELD_BUTTON_MASK    0x20000
#define HID_FIELD_BUTTON_NUMBER  0x20001
#define HID_FIELD_BUTTON_PRESSURE 0x20003
#define HID_FIELD_TRANSLATION_X  0x40000
#define HID_FIELD_TRANSLATION_Y  0x40001
#define HID_FIELD_TRANSLATION_Z  0x40002
#define HID_FIELD_ROTATION_X     0x50000
#define HID_FIELD_ROTATION_Y     0x50001
#define HID_FIELD_ROTATION_Z     0x50002
#define HID_FIELD_SCROLL_X       0x60000
#define HID_FIELD_SCROLL_Y       0x60001
#define HID_FIELD_SCROLL_PIXELS  0x60003
#define HID_FIELD_MOUSE_X        0x110000
#define HID_FIELD_MOUSE_Y        0x110001
#define HID_FIELD_MOUSE_BUTTONS  0x110003

typedef int (*IOHIDEventGetType_t)(IOHIDEventRef);
typedef int (*IOHIDEventGetIntegerValue_t)(IOHIDEventRef, int);
typedef double (*IOHIDEventGetFloatValue_t)(IOHIDEventRef, int);
typedef IOHIDEventSystemClientRef (*CreateFn)(CFAllocatorRef);
typedef IOHIDEventSystemClientRef (*CreateWithTypeFn)(CFAllocatorRef, int);
typedef IOHIDEventSystemClientRef (*GetClientFn)(void);
typedef void (*RegisterCbFn)(IOHIDEventSystemClientRef, IOHIDEventCallback, void *, void *);
typedef void (*ScheduleFn)(IOHIDEventSystemClientRef, CFRunLoopRef, CFStringRef);

static MLInputKeyCallback gKeyCB;
static MLInputMouseMoveCallback gMoveCB;
static MLInputMouseButtonCallback gButtonCB;
static MLInputScrollCallback gScrollCB;
static MLInputGamepadCallback gGamepadCB;

static IOHIDEventSystemClientRef gClient;
static IOHIDEventGetType_t gGetType;
static IOHIDEventGetIntegerValue_t gGetInt;
static IOHIDEventGetFloatValue_t gGetFloat;

static char gModifiers = 0;
static int gLastButtonMask = 0;
static unsigned char gKeyDown[256];
static BOOL gLoggedFirstKey = NO;
static BOOL gLoggedFirstMouse = NO;
static BOOL gLoggedUnmapped = NO;
static BOOL gLoggedGamepadButton = NO;
static BOOL gLoggedGamepadAxis = NO;
static int gMouseEventsLogged = 0;
static int gButtonEventsLogged = 0;
static int gScrollEventsLogged = 0;
static double gScrollAccum = 0.0;

// USB HID keyboard usage -> Windows VK code (US layout).
static short ml_hid_usage_to_vk(int usage) {
    if (usage >= 0x04 && usage <= 0x1D) return (short)(0x41 + (usage - 0x04)); // a-z
    if (usage >= 0x1E && usage <= 0x27) { // 1-9,0
        int digit = (usage == 0x27) ? 0 : (usage - 0x1E + 1);
        return (short)(0x30 + digit);
    }
    switch (usage) {
        case 0x28: return 0x0D; // Enter
        case 0x29: return 0x1B; // Escape
        case 0x2A: return 0x08; // Backspace
        case 0x2B: return 0x09; // Tab
        case 0x2C: return 0x20; // Space
        case 0x2D: return 0xBD; // -
        case 0x2E: return 0xBB; // =
        case 0x2F: return 0xDB; // [
        case 0x30: return 0xDD; // ]
        case 0x31: return 0xDC; // backslash
        case 0x33: return 0xBA; // ;
        case 0x34: return 0xDE; // '
        case 0x35: return 0xC0; // `
        case 0x36: return 0xBC; // ,
        case 0x37: return 0xBE; // .
        case 0x38: return 0xBF; // /
        case 0x39: return 0x14; // Caps Lock
        case 0x3A: return 0x70; // F1
        case 0x3B: return 0x71;
        case 0x3C: return 0x72;
        case 0x3D: return 0x73;
        case 0x3E: return 0x74;
        case 0x3F: return 0x75;
        case 0x40: return 0x76;
        case 0x41: return 0x77;
        case 0x42: return 0x78;
        case 0x43: return 0x79;
        case 0x44: return 0x7A;
        case 0x45: return 0x7B; // F12
        case 0x46: return 0x2C; // PrintScreen
        case 0x47: return 0x91; // ScrollLock
        case 0x48: return 0x13; // Pause
        case 0x49: return 0x2D; // Insert
        case 0x4A: return 0x24; // Home
        case 0x4B: return 0x21; // PageUp
        case 0x4C: return 0x2E; // Delete
        case 0x4D: return 0x23; // End
        case 0x4E: return 0x22; // PageDown
        case 0x4F: return 0x27; // Right
        case 0x50: return 0x25; // Left
        case 0x51: return 0x28; // Down
        case 0x52: return 0x26; // Up
        case 0x53: return 0x90; // NumLock
        case 0x54: return 0x6F; // keypad /
        case 0x55: return 0x6A; // keypad *
        case 0x56: return 0x6D; // keypad -
        case 0x57: return 0x6B; // keypad +
        case 0x58: return 0x0D; // keypad enter
        case 0x59: return 0x61; // keypad 1
        case 0x5A: return 0x62;
        case 0x5B: return 0x63;
        case 0x5C: return 0x64;
        case 0x5D: return 0x65;
        case 0x5E: return 0x66;
        case 0x5F: return 0x67;
        case 0x60: return 0x68;
        case 0x61: return 0x69; // keypad 9
        case 0x62: return 0x60; // keypad 0
        case 0x63: return 0x6E; // keypad .
        case 0x64: return 0xE2; // 102nd key (non-US backslash)
        case 0x65: return 0x5D; // context menu
        // Modifiers
        case 0xE0: return 0xA2; // LCtrl
        case 0xE1: return 0xA0; // LShift
        case 0xE2: return 0xA4; // LAlt
        case 0xE3: return 0x5B; // LGUI
        case 0xE4: return 0xA3; // RCtrl
        case 0xE5: return 0xA1; // RShift
        case 0xE6: return 0xA5; // RAlt
        case 0xE7: return 0x5C; // RGUI
        default: return 0;
    }
}

static char ml_hid_modifier_bit(int usage) {
    switch (usage) {
        case 0xE1: case 0xE5: return MODIFIER_SHIFT;
        case 0xE0: case 0xE4: return MODIFIER_CTRL;
        case 0xE2: case 0xE6: return MODIFIER_ALT;
        case 0xE3: case 0xE7: return MODIFIER_META;
        default: return 0;
    }
}

static void ml_hid_callback(void *target, void *refcon, IOHIDEventQueueRef queue,
                            IOHIDEventRef event) {
    (void)target; (void)refcon; (void)queue;
    if (!event || !gGetType || !gGetInt) return;
    int type = gGetType(event);

    if (gGamepadCB && type == HID_EVENT_BUTTON) {
        int mask = gGetInt(event, HID_FIELD_BUTTON_MASK);
        int number = gGetInt(event, HID_FIELD_BUTTON_NUMBER);
        float pressure = gGetFloat ? (float)gGetFloat(event, HID_FIELD_BUTTON_PRESSURE) : 0.0f;
        if (!gLoggedGamepadButton) {
            gLoggedGamepadButton = YES;
            ml_log(@"hid: gamepad button event mask=0x%x number=%d pressure=%.3f",
                   mask, number, pressure);
        }
        gGamepadCB(type, mask, number, pressure, 0, 0);
    } else if (gGamepadCB &&
               (type == HID_EVENT_TRANSLATION || type == HID_EVENT_ROTATION)) {
        int base = (type == HID_EVENT_TRANSLATION) ? HID_FIELD_TRANSLATION_X : HID_FIELD_ROTATION_X;
        float x = gGetFloat ? (float)gGetFloat(event, base) : (float)gGetInt(event, base);
        float y = gGetFloat ? (float)gGetFloat(event, base + 1) : (float)gGetInt(event, base + 1);
        float z = gGetFloat ? (float)gGetFloat(event, base + 2) : (float)gGetInt(event, base + 2);
        if (!gLoggedGamepadAxis) {
            gLoggedGamepadAxis = YES;
            ml_log(@"hid: gamepad axis event type=%d xyz=%.3f,%.3f,%.3f", type, x, y, z);
        }
        gGamepadCB(type, 0, 0, x, y, z);
    } else if (type == HID_EVENT_KEYBOARD && gKeyCB) {
        int usagePage = gGetInt(event, HID_FIELD_KEY_USAGE_PAGE);
        if (usagePage != 0x07) return; // keyboard page only
        int usage = gGetInt(event, HID_FIELD_KEY_USAGE);
        if (usage < 0 || usage > 255) return;
        if (gGetInt(event, HID_FIELD_KEY_REPEAT)) return; // host handles key repeat
        int down = gGetInt(event, HID_FIELD_KEY_DOWN) ? 1 : 0;
        // Ignore duplicate transitions (some stacks send both down/up pairs).
        if (gKeyDown[usage] == (unsigned char)down) return;
        gKeyDown[usage] = (unsigned char)down;
        short vk = ml_hid_usage_to_vk(usage);
        if (!vk) {
            if (!gLoggedUnmapped) {
                gLoggedUnmapped = YES;
                ml_log(@"hid: unmapped keyboard usage page=0x%x usage=0x%x down=%d",
                       usagePage, usage, down);
            }
            return;
        }
        char bit = ml_hid_modifier_bit(usage);
        if (bit) {
            // Keep modifier state in sync for subsequent keys/events.
            if (down) gModifiers |= bit;
            else gModifiers &= (char)~bit;
        }
        if (!gLoggedFirstKey) {
            gLoggedFirstKey = YES;
            ml_log(@"hid: first keyboard event usage=0x%x vk=0x%x down=%d mods=0x%x",
                   usage, (unsigned short)vk, down, (unsigned char)gModifiers);
        }
        gKeyCB(vk, down ? YES : NO, gModifiers);
    } else if (type == HID_EVENT_MOUSE && (gMoveCB || gButtonCB)) {
        if (!gLoggedFirstMouse) {
            gLoggedFirstMouse = YES;
            ml_log(@"hid: first mouse event");
        }
        double dx = gGetFloat ? gGetFloat(event, HID_FIELD_MOUSE_X) : 0;
        double dy = gGetFloat ? gGetFloat(event, HID_FIELD_MOUSE_Y) : 0;
        int ix = gGetInt ? gGetInt(event, HID_FIELD_MOUSE_X) : 0;
        int iy = gGetInt ? gGetInt(event, HID_FIELD_MOUSE_Y) : 0;
        int mask = gGetInt(event, HID_FIELD_MOUSE_BUTTONS);
        if (gMouseEventsLogged < 10) {
            gMouseEventsLogged++;
            ml_log(@"hid: mouse event dx=%.4f dy=%.4f ix=%d iy=%d mask=0x%x",
                   dx, dy, ix, iy, mask);
        }
        // iOS 8 sometimes stores mouse deltas as raw integers in the
        // fixed-point position fields, causing GetFloatValue to yield a
        // value too small to round to a pixel. Fall back to the integer
        // fields, treating large values as 16.16 fixed-point.
        if (fabs(dx) < 0.01 && fabs(dy) < 0.01 && (ix != 0 || iy != 0)) {
            if (ix > 4096 || ix < -4096) dx = ix / 65536.0; else dx = ix;
            if (iy > 4096 || iy < -4096) dy = iy / 65536.0; else dy = iy;
        }
        int idxx = (int)lround(dx), idxy = (int)lround(dy);
        if ((idxx || idxy) && gMoveCB) gMoveCB(idxx, idxy);
        int changed = mask ^ gLastButtonMask;
        if (changed && gButtonCB) {
            // IOHID button mask bits follow HID: 0=left, 1=right, 2=middle,
            // 3=back/X1, 4=forward/X2.
            static const int mlButtons[5] = {
                BUTTON_LEFT, BUTTON_RIGHT, BUTTON_MIDDLE, BUTTON_X1, BUTTON_X2
            };
            for (int b = 0; b < 5; b++) {
                int bit = 1 << b;
                if (changed & bit) {
                    if (gButtonEventsLogged < 5) {
                        gButtonEventsLogged++;
                        ml_log(@"hid: button %d %s (mask=0x%x)",
                               mlButtons[b], (mask & bit) ? "down" : "up", mask);
                    }
                    gButtonCB(mlButtons[b], (mask & bit) ? YES : NO);
                }
            }
        }
        gLastButtonMask = mask;
    } else if (type == HID_EVENT_SCROLL && gScrollCB && gGetFloat) {
        double sy = gGetFloat(event, HID_FIELD_SCROLL_Y);
        int isy = gGetInt ? gGetInt(event, HID_FIELD_SCROLL_Y) : 0;
        int isPixels = gGetInt ? gGetInt(event, HID_FIELD_SCROLL_PIXELS) : 0;
        // iOS 8 BLE HID wheel ticks arrive in the integer field; the float
        // accessor returns 0. Fall back to the integer value.
        if (fabs(sy) < 0.001 && isy != 0) sy = isy;
        if (gScrollEventsLogged < 5) {
            gScrollEventsLogged++;
            ml_log(@"hid: scroll y=%.2f iy=%d pixels=%d", sy, isy, isPixels);
        }
        if (isPixels) sy /= 20.0;
        gScrollAccum += sy;
        int clicks = (int)gScrollAccum;
        gScrollAccum -= clicks;
        if (clicks != 0) gScrollCB(clicks);
    }
}

BOOL MLInputIsEscapeDown(void) {
    return gKeyDown[0x29] ? YES : NO;
}

void MLInputStart(MLInputKeyCallback keyCB,
                  MLInputMouseMoveCallback moveCB,
                  MLInputMouseButtonCallback buttonCB,
                  MLInputScrollCallback scrollCB,
                  MLInputGamepadCallback gamepadCB) {
    gKeyCB = keyCB;
    gMoveCB = moveCB;
    gButtonCB = buttonCB;
    gScrollCB = scrollCB;
    gGamepadCB = gamepadCB;
    if (gClient) return;

    void *h = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY);
    if (!h) {
        ml_log(@"hid: IOKit dlopen failed: %s", dlerror());
        return;
    }
    CreateFn create = (CreateFn)dlsym(h, "IOHIDEventSystemClientCreate");
    CreateWithTypeFn createWithType = (CreateWithTypeFn)dlsym(h, "IOHIDEventSystemClientCreateWithType");
    GetClientFn getClient = (GetClientFn)dlsym(h, "IOHIDEventSystemClient");
    RegisterCbFn regCb = (RegisterCbFn)dlsym(h, "IOHIDEventSystemClientRegisterEventCallback");
    ScheduleFn schedule = (ScheduleFn)dlsym(h, "IOHIDEventSystemClientScheduleWithRunLoop");
    gGetType = (IOHIDEventGetType_t)dlsym(h, "IOHIDEventGetType");
    gGetInt = (IOHIDEventGetIntegerValue_t)dlsym(h, "IOHIDEventGetIntegerValue");
    gGetFloat = (IOHIDEventGetFloatValue_t)dlsym(h, "IOHIDEventGetFloatValue");

    if (!regCb || !schedule || !gGetType || !gGetInt) {
        ml_log(@"hid: missing IOHID symbols (reg=%p schedule=%p type=%p int=%p)",
               regCb, schedule, gGetType, gGetInt);
        return;
    }
    if (create) gClient = create(kCFAllocatorDefault);
    else if (createWithType) gClient = createWithType(kCFAllocatorDefault, 0);
    else if (getClient) gClient = getClient();
    if (!gClient) {
        ml_log(@"hid: failed to create IOHID event system client");
        return;
    }
    regCb(gClient, ml_hid_callback, NULL, NULL);
    schedule(gClient, CFRunLoopGetMain(), kCFRunLoopDefaultMode);
    memset(gKeyDown, 0, sizeof(gKeyDown));
    gModifiers = 0;
    gLastButtonMask = 0;
    ml_log(@"hid: IOHID event capture started (float=%p)", gGetFloat);
}
