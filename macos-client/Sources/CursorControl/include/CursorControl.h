#import <CoreGraphics/CoreGraphics.h>
#import <stdbool.h>

/// Hides the pointer and keeps it in place while the mouse drives another computer. Main thread only.
/// Works while another app is active, which has no public API: it uses the same window server
/// property as Deskflow and Synergy. Without it only the hiding is lost.
void TRLockCursor(void);

/// Shows the pointer again at `point` (global display coordinates).
void TRUnlockCursor(CGPoint point);
