#import "bar_visibility.h"
#import "fullscreen_notice.h"

static const NSTimeInterval kTravelTime = 6;    // menu bar to the chosen edge
static const NSTimeInterval kExitGrace = 0.45;  // tolerate overshooting an icon

@implementation ZDBarVisibility {
    __weak NSView<ZDBarInteraction> *_bar;
    NSTimer *_hideTimer;
    id _outsideClicks;
    BOOL _entered;
    int _presentationToken;
}

- (instancetype)initWithBar:(NSView<ZDBarInteraction> *)bar {
    if ((self = [super init])) {
        _bar = bar;
        _autoHides = YES; // no space reserved until the saved setting is applied
        _presentationToken = NOTIFY_TOKEN_INVALID;
        [bar addTrackingArea:[[NSTrackingArea alloc] initWithRect:NSZeroRect
            options:NSTrackingInVisibleRect | NSTrackingActiveAlways | NSTrackingMouseEnteredAndExited | NSTrackingEnabledDuringMouseDrag
              owner:self userInfo:nil]];
    }
    return self;
}

- (void)dealloc {
    if (_presentationToken != NOTIFY_TOKEN_INVALID) notify_cancel(_presentationToken);
}

// A same-desktop fullscreen window doesn't get Space-based panel exclusion.
// Keep ordinary windows fitted; only the panel's presentation changes.
- (void)presentPersistentBar {
    NSWindow *panel = _bar.window;
    uint64_t count = 0;
    if (_presentationToken != NOTIFY_TOKEN_INVALID) notify_get_state(_presentationToken, &count);
    if (count) {
        if (panel.visible) [panel orderOut:nil];
    } else if (!panel.visible) [panel orderFrontRegardless];
}

- (void)watchFrontmostApp:(NSNotification *)note {
    if (_presentationToken != NOTIFY_TOKEN_INVALID) {
        notify_cancel(_presentationToken);
        _presentationToken = NOTIFY_TOKEN_INVALID;
    }
    if (_autoHides) return;
    pid_t pid = NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier;
    if (pid > 0) {
        __weak ZDBarVisibility *weakSelf = self;
        NSString *key = zdPresentationName(pid, CGMainDisplayID());
        notify_register_dispatch(key.UTF8String, &_presentationToken, dispatch_get_main_queue(), ^(int token) {
            ZDBarVisibility *owner = weakSelf;
            if (owner && owner->_presentationToken == token) [owner presentPersistentBar];
        });
    }
    [self presentPersistentBar];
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
    NSNotificationCenter *events = NSNotificationCenter.defaultCenter;
    [events removeObserver:self name:NSApplicationDidChangeScreenParametersNotification object:nil];
    if (!enabled) {
        [NSWorkspace.sharedWorkspace.notificationCenter addObserver:self selector:@selector(watchFrontmostApp:) name:NSWorkspaceDidActivateApplicationNotification object:nil];
        [events addObserver:self selector:@selector(watchFrontmostApp:) name:NSApplicationDidChangeScreenParametersNotification object:nil];
    } else if (panel.visible) [panel orderOut:nil];
    [self watchFrontmostApp:nil];
}
@end
