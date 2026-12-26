#import "CursorControl.h"
#import <dlfcn.h>

static bool locked = false;

static void allowBackgroundCursor(void) {
    typedef int (*DefaultConnection)(void);
    typedef CGError (*SetProperty)(int, int, CFStringRef, CFTypeRef);
    DefaultConnection connection = (DefaultConnection)dlsym(RTLD_DEFAULT, "_CGSDefaultConnection");
    SetProperty set = (SetProperty)dlsym(RTLD_DEFAULT, "CGSSetConnectionProperty");
    if (connection && set) set(connection(), connection(), CFSTR("SetsCursorInBackground"), kCFBooleanTrue);
}

// Otherwise macOS ignores the mouse for a quarter of a second after moving the pointer.
static void warp(CGPoint point) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    CGSetLocalEventsSuppressionInterval(0);
#pragma clang diagnostic pop
    CGWarpMouseCursorPosition(point);
}

void TRLockCursor(void) {
    if (locked) return;
    locked = true;
    allowBackgroundCursor();
    CGDisplayHideCursor(kCGDirectMainDisplay);
    CGAssociateMouseAndMouseCursorPosition(false);
}

void TRUnlockCursor(CGPoint point) {
    if (!locked) return;
    locked = false;
    warp(point);
    CGAssociateMouseAndMouseCursorPosition(true);
    CGDisplayShowCursor(kCGDirectMainDisplay);
}
