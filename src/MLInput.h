// MLInput.h -- optional global HID capture for Bluetooth keyboards/mice.
#import <Foundation/Foundation.h>

typedef void (*MLInputKeyCallback)(short vk, BOOL down, char modifiers);
typedef void (*MLInputMouseMoveCallback)(int dx, int dy);
typedef void (*MLInputMouseButtonCallback)(int button, BOOL down);
typedef void (*MLInputScrollCallback)(int clicks);

// Starts listening for HID keyboard/mouse events via IOKit (private API,
// resolved with dlsym so the binary still links/loads if unavailable).
void MLInputStart(MLInputKeyCallback keyCB,
                  MLInputMouseMoveCallback moveCB,
                  MLInputMouseButtonCallback buttonCB,
                  MLInputScrollCallback scrollCB);

// Returns YES while the physical HID keyboard Escape key is held down.
BOOL MLInputIsEscapeDown(void);
