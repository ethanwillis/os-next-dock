#pragma once
#import <AppKit/AppKit.h>
#include "desktops.h"

// Shared Accessibility registry for workspaces and persistent bar fitting.
// Every method and the zd_ax_* functions in desktops.h run on the serial desktop
// queue passed to init. Window tokens are the addresses of the registry's
// canonical retained AXUIElementRefs; instance tokens are the addresses of the
// retained NSRunningApplication objects passed to attach:. Both are forgotten in
// Zig (zd_ws_forget) before the registry releases them.
//
// The registry only observes, reads and places windows; it makes no desktop
// decisions. Callers restore owned positions before detach:/invalidate.
@interface ZDAXRegistry : NSObject
// focus runs on the queue, only for a genuine AX focused-window notification
// after re-reading current focus of the active, registered instance. attach:,
// refresh:, refreshUnsupported and focusedWindow: never invoke it.
- (instancetype)initWithQueue:(dispatch_queue_t)queue
                        focus:(void (^)(NSRunningApplication *app, uintptr_t window))focus;
- (instancetype)init NS_UNAVAILABLE;
// Enable end-of-move/resize notifications only for a persistent strip.
// An empty strip restores unmodified frames and stops fitting.
- (void)setBar:(ZDBarLayout)bar;
// Retains app, registers one app-level AXObserver (run-loop source on the main
// run loop's common modes) and reports its eligible windows via zd_ws_observe.
- (void)attach:(NSRunningApplication *)app;
// Forgets all of app's rows, removes notifications and releases its CF objects.
- (void)detach:(NSRunningApplication *)app;
// Re-reads the app's hidden state and window list now (e.g. on activation),
// retrying incomplete notification registration. Failed reads keep last state.
- (void)refresh:(NSRunningApplication *)app;
// For explicit desktop commands: refresh every instance whose notifications
// are unsupported or not yet registered. Nothing polls.
- (void)refreshUnsupported;
// Canonical token of app's current focused window, admitting it if eligible;
// 0 when none, unregistered or ineligible.
- (uintptr_t)focusedWindow:(NSRunningApplication *)app;
// kAXRaiseAction, then kAXMainAttribute when settable. NO for a stale token.
- (BOOL)raise:(uintptr_t)window forApp:(NSRunningApplication *)app;
// Detaches everything; the registry ignores all later calls and callbacks.
- (void)invalidate;
@end
