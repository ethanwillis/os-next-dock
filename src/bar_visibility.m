#import "bar_visibility.h"

static const NSTimeInterval kTravelTime = 6;    // menu bar to the chosen edge
static const NSTimeInterval kExitGrace = 0.45;  // tolerate overshooting an icon

@implementation ZDBarVisibility {
    __weak NSView<ZDBarInteraction> *_bar;
    NSTimer *_hideTimer;
    id _outsideClicks;
    BOOL _entered;
}

- (instancetype)initWithBar:(NSView<ZDBarInteraction> *)bar {
    if ((self = [super init])) {
        _bar = bar;
        [bar addTrackingArea:[[NSTrackingArea alloc] initWithRect:NSZeroRect
            options:NSTrackingInVisibleRect | NSTrackingActiveAlways | NSTrackingMouseEnteredAndExited | NSTrackingEnabledDuringMouseDrag
              owner:self userInfo:nil]];
    }
    return self;
}

- (BOOL)pointerInside {
    return NSPointInRect(NSEvent.mouseLocation, _bar.window.frame);
}

- (void)cancelTimer {
    [_hideTimer invalidate];
    _hideTimer = nil;
}

- (void)endReveal {
    [self cancelTimer];
    if (_outsideClicks) {
        [NSEvent removeMonitor:_outsideClicks];
        _outsideClicks = nil;
    }
    [NSWorkspace.sharedWorkspace.notificationCenter removeObserver:self];
    _entered = NO;
}

- (void)dismiss {
    if (!_autoHides) return;
    [self endReveal];
    if (_bar.window.visible) [_bar.window orderOut:nil];
}

- (void)hideIfUnused:(NSTimer *)timer {
    _hideTimer = nil;
    if (![_bar usingBar] && !NSEvent.pressedMouseButtons && ![self pointerInside]) [self dismiss];
}

- (void)interactionChanged {
    if (!_autoHides || !_bar.window.visible) return;
    [self cancelTimer];
    if ([self pointerInside]) _entered = YES;
    else if (![_bar usingBar]) {
        _hideTimer = [NSTimer timerWithTimeInterval:(_entered ? kExitGrace : kTravelTime)
            target:self selector:@selector(hideIfUnused:) userInfo:nil repeats:NO];
        [NSRunLoop.mainRunLoop addTimer:_hideTimer forMode:NSRunLoopCommonModes];
    }
}

- (void)mouseEntered:(NSEvent *)event { [self interactionChanged]; }
- (void)mouseExited:(NSEvent *)event { [self interactionChanged]; }

- (void)appActivated:(NSNotification *)note {
    // A Finder drag can start outside the panel. Wait for its drop, not its press.
    if (![_bar usingBar] && !NSEvent.pressedMouseButtons) [self dismiss];
}

- (void)leftDesktop:(NSNotification *)note { [self dismiss]; }

- (void)toggle {
    if (!_autoHides) return;
    if (_bar.window.visible) { [self dismiss]; return; }
    [_bar.window orderFrontRegardless];
    // Observe only button releases, only during a deliberate reveal. The
    // original click goes to the other app; no event tap or AX access needed.
    __weak ZDBarVisibility *weakSelf = self;
    _outsideClicks = [NSEvent addGlobalMonitorForEventsMatchingMask:
        NSEventMaskLeftMouseUp | NSEventMaskRightMouseUp | NSEventMaskOtherMouseUp handler:^(NSEvent *event) {
            ZDBarVisibility *owner = weakSelf;
            if (owner && ![owner->_bar usingBar] && ![owner pointerInside]) [owner dismiss];
        }];
    NSNotificationCenter *events = NSWorkspace.sharedWorkspace.notificationCenter;
    [events addObserver:self selector:@selector(appActivated:) name:NSWorkspaceDidActivateApplicationNotification object:nil];
    [events addObserver:self selector:@selector(leftDesktop:) name:NSWorkspaceActiveSpaceDidChangeNotification object:nil];
    [events addObserver:self selector:@selector(leftDesktop:) name:NSWorkspaceSessionDidResignActiveNotification object:nil];
    [events addObserver:self selector:@selector(leftDesktop:) name:NSWorkspaceScreensDidSleepNotification object:nil];
    [self interactionChanged];
}

- (void)setAutoHides:(BOOL)enabled {
    _autoHides = enabled;
    [self endReveal];
    NSWindow *panel = _bar.window;
    NSWindowCollectionBehavior base = panel.collectionBehavior & ~(NSWindowCollectionBehaviorFullScreenAuxiliary | NSWindowCollectionBehaviorFullScreenNone);
    // In a native full-screen Space, only a deliberately summoned bar may overlay the app.
    panel.collectionBehavior = base | (enabled ? NSWindowCollectionBehaviorFullScreenAuxiliary : NSWindowCollectionBehaviorFullScreenNone);
    if (!enabled) [panel orderFrontRegardless];
    else if (panel.visible) [panel orderOut:nil];
}
@end
