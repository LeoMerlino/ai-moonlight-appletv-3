// MLInput.h -- optional global HID capture for Bluetooth keyboards/mice.
#import <Foundation/Foundation.h>

typedef void (*MLInputKeyCallback)(short vk, BOOL down, char modifiers);
typedef void (*MLInputMouseMoveCallback)(int dx, int dy);
typedef void (*MLInputMouseButtonCallback)(int button, BOOL down);
typedef void (*MLInputScrollCallback)(int clicks);
typedef void (*MLInputGamepadCallback)(int eventType, int buttonMask,
                                       int buttonNumber, float x, float y, float z);

// Gamepad-capable event types emitted by the iOS HID event system.
#define ML_INPUT_GAMEPAD_BUTTON      2
#define ML_INPUT_GAMEPAD_TRANSLATION 4
#define ML_INPUT_GAMEPAD_ROTATION    5

// Starts listening for HID keyboard/mouse/gamepad events via IOKit (private API,
// resolved with dlsym so the binary still links/loads if unavailable).
void MLInputStart(MLInputKeyCallback keyCB,
                  MLInputMouseMoveCallback moveCB,
                  MLInputMouseButtonCallback buttonCB,
                  MLInputScrollCallback scrollCB,
                  MLInputGamepadCallback gamepadCB);

// Returns YES while the physical HID keyboard Escape key is held down.
BOOL MLInputIsEscapeDown(void);
