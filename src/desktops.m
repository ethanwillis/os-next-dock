#import "desktops.h"
#import "ax_windows.h"
#import "dock.h"
#import <ApplicationServices/ApplicationServices.h>
#include <notify.h>
#include <unistd.h>

// All AppKit and session state is main-only. The registry and the independent
// Zig workspace model are confined to one serial queue. No AX IPC on the tap.
static dispatch_queue_t desktopQueue;
static ZDAXRegistry *windows; // desktopQueue only
static NSData *layout; // workspaces only, retained until all parked windows return
static ZDBarLayout bar; // zero strip when auto-hiding or not authorized
static ZDFittingState fitting;
static int fittingToken = NOTIFY_TOKEN_INVALID;
static id accessObserver;
static bool tracking; // either feature needs the shared AX registry
static uint8_t current;
static bool paused, restoring, needsRestore, navigating;
static uint64_t navigation;
static void (^shutdownReply)(void);

uint8_t zdDesktopCurrent(void) { return current; }
bool zdDesktopNeedsRestore(void) { return needsRestore; }
bool zdDesktopBusy(void) { return paused || restoring || navigating || shutdownReply != nil; }

static ZDRect axRect(NSRect r, CGFloat top) {
    return (ZDRect){ NSMinX(r), top - NSMaxY(r), NSWidth(r), NSHeight(r) };
}

static NSData *screenLayout(void) {
    NSArray<NSScreen *> *screens = NSScreen.screens;
    if (!screens.count) return nil;
    CGFloat top = NSMaxY(screens.firstObject.frame);
    NSMutableData *snapshot = [NSMutableData dataWithLength:screens.count * sizeof(ZDScreen)];
    ZDScreen *out = snapshot.mutableBytes;
    for (NSScreen *screen in screens)
        *out++ = (ZDScreen){ axRect(screen.frame, top), axRect(screen.visibleFrame, top) };
    return snapshot;
}

static size_t screenCount(NSData *screens) { return screens.length / sizeof(ZDScreen); }
static uintptr_t token(id object) { return (uintptr_t)(__bridge void *)object; }

static void focused(NSRunningApplication *app, uintptr_t window);

static void releaseRegistry(void) {
    [windows invalidate];
    windows = nil;
    zd_ws_deinit();
}

// Registration and teardown are ordered with bar changes and workspace
// restoration. Neither feature owns a second observer or a second window list.
static void syncRegistry(void) {
    bool needed = layout || bar.strip.width > 0;
    if (tracking == needed) return;
    tracking = needed;
    if (!needed) {
        dispatch_async(desktopQueue, ^{ @autoreleasepool { releaseRegistry(); } });
        return;
    }
    if (!desktopQueue) desktopQueue = dispatch_queue_create("local.zigdock.desktops", DISPATCH_QUEUE_SERIAL);
    ZDBarLayout initial = bar;
    dispatch_async(desktopQueue, ^{
        windows = [[ZDAXRegistry alloc] initWithQueue:desktopQueue focus:^(NSRunningApplication *app, uintptr_t window) {
            focused(app, window);
        }];
        if (initial.strip.width > 0) [windows setBar:initial];
    });
    dockReplayDesktopApps();
}

static bool anotherInstance(void) {
    return [NSRunningApplication runningApplicationsWithBundleIdentifier:NSBundle.mainBundle.bundleIdentifier].count > 1;
}

ZDFittingState zdDesktopFitting(void) { return fitting; }

// A rebuilt ad-hoc app can be listed in Settings but fail the saved code
// requirement. The system's first-use prompt alone won't repair that entry.
static void offerFittingAccess(void) {
    NSAlert *alert = [NSAlert new];
    alert.messageText = @"Let ZigDock move and resize windows?";
    alert.informativeText = @"Without Accessibility access, windows can extend behind the Dock. In Accessibility, enable ZigDock. If it’s already listed, remove the old entry, then drag the selected ZigDock.app from Finder into the list and enable it.";
    [alert addButtonWithTitle:@"Open Accessibility"];
    [alert addButtonWithTitle:@"Not Now"];
    if ([alert runModal] != NSAlertFirstButtonReturn) return;
    NSWorkspace *workspace = NSWorkspace.sharedWorkspace;
    [workspace activateFileViewerSelectingURLs:@[NSBundle.mainBundle.bundleURL]];
    [workspace openURL:[NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"]];
}

void zdDesktopBarChanged(bool prompt) {
    if (paused || shutdownReply) return;
    ZDBarLayout next = {0};
    ZDFittingState state = ZDFitAutoHide;
    if (!dockBarAutoHides()) {
        NSScreen *screen = NSScreen.screens.firstObject;
        if (!screen) return;
        if (!AXIsProcessTrusted()) state = ZDFitNeedsAccess;
        else if (!tracking && anotherInstance()) state = ZDFitAnotherInstance;
        else {
            state = ZDFitEnabled;
            CGFloat top = NSMaxY(screen.frame);
            next.strip = axRect(dockBarFrame(&next.edge), top);
            next.usable = axRect(screen.visibleFrame, top);
        }
    }
    if (state != fitting) {
        fitting = state;
        if (fittingToken != NOTIFY_TOKEN_INVALID) notify_set_state(fittingToken, state);
        if (state == ZDFitNeedsAccess) NSLog(@"ZigDock: window fitting needs Accessibility for this build. Choose Allow Window Fitting… in Dock settings.");
    }
    if (prompt && state == ZDFitNeedsAccess) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!shutdownReply && !dockBarAutoHides() && !AXIsProcessTrusted()) offerFittingAccess();
        });
    }
    if (bar.edge == next.edge && !memcmp(&bar.strip, &next.strip, sizeof(ZDRect)) &&
        !memcmp(&bar.usable, &next.usable, sizeof(ZDRect))) return;
    bar = next;
    if (tracking) dispatch_async(desktopQueue, ^{ @autoreleasepool { [windows setBar:next]; } });
    syncRegistry();
}

static void explain(NSString *message) {
    NSAlert *alert = [NSAlert new];
    alert.messageText = @"ZigDock Workspaces";
    alert.informativeText = message;
    [alert runModal];
}

static void cancelNavigation(void) {
    ++navigation;
    navigating = false;
}

static void requireRecovery(void) {
    if (needsRestore || shutdownReply || !layout) return;
    cancelNavigation();
    needsRestore = true;
    zdDesktopKeys(false, zdVideoAvailable());
    NSBeep();
    NSLog(@"ZigDock: Could not restore all windows. Check Accessibility and choose Gather Windows on 1.");
}

void zdDesktopCheckAccess(void) {
    if (current && !needsRestore && !AXIsProcessTrusted()) requireRecovery();
    if (!dockBarAutoHides()) zdDesktopBarChanged(false);
}

// AppKit can be running its termination modal loop while the queue drains.
static void completeRestore(void (^block)(void)) {
    CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, block);
    CFRunLoopWakeUp(CFRunLoopGetMain());
}

static void gather(bool recoverCorners) {
    cancelNavigation();
    zdVideoStop();
    restoring = true;
    NSData *screens = layout;
    bool quitting = shutdownReply != nil;
    bool releaseBar = quitting && bar.strip.width > 0;
    bool disable = !current || quitting;
    dispatch_async(desktopQueue, ^{ @autoreleasepool {
        uint32_t result = 0;
        if (releaseBar) [windows setBar:(ZDBarLayout){0}];
        if (windows && screens) {
            if (!AXIsProcessTrusted()) result = 2;
            else if (recoverCorners) {
                [windows refreshUnsupported];
                result = zd_ws_recover(screens.bytes, screenCount(screens));
            } else result = zd_ws_change(0, 0, screens.bytes, screenCount(screens));
        }
        if (quitting) releaseRegistry();
        completeRestore(^{
            restoring = false;
            if (quitting) {
                if (result) NSLog(@"ZigDock: window restoration incomplete at shutdown; use Recover Corner Windows after relaunch");
                shutdownReply();
                return;
            }
            if (shutdownReply) { gather(false); return; }
            if (result) { requireRecovery(); return; }
            needsRestore = false;
            if (disable) {
                layout = nil;
                syncRegistry();
            } else current = 1;
            zdDesktopKeys(!disable && !paused, zdVideoAvailable() && !paused);
        });
    }});
}

void zdDesktopGather(bool recoverCorners) {
    if (!layout || zdDesktopBusy() || dock_switch_count() || !dockBarPrepareDesktopChange()) return;
    if (!AXIsProcessTrusted()) {
        requireRecovery();
        explain(@"Allow ZigDock in Accessibility, then choose Gather Windows on 1.");
        return;
    }
    gather(recoverCorners);
}

// The only tokens sent across queues are held as strong objects. A later
// navigation supersedes a pending focus change, not a committed window move.
typedef enum { SelectDesktop, SendWindow, ActivateApp, FollowWindow } Navigation;

static void finishNavigation(uint64_t request, Navigation action, uint32_t result, uint8_t active,
                             NSRunningApplication *target, id window, void (^fallback)(void)) {
    if (request != navigation) return;
    navigating = false;
    current = active;
    if (result) {
        if (result == 2) requireRecovery();
        else if (action != FollowWindow) NSBeep();
        return;
    }
    if (!window) {
        if (fallback) fallback();
        else if (action != FollowWindow) {
            // Don't send keystrokes on an empty desktop to a parked window.
            if (@available(macOS 14.0, *)) [NSApp activate];
            else [NSRunningApplication.currentApplication activateWithOptions:0];
        }
        return;
    }
    if (target.terminated || target.activationPolicy != NSApplicationActivationPolicyRegular) return;
    navigating = true;
    if (action == ActivateApp && target.hidden) [target unhide];
    if (action != FollowWindow && ![target activateWithOptions:0]) { navigating = false; NSBeep(); return; }
    dispatch_async(desktopQueue, ^{ @autoreleasepool {
        if (!target.terminated && zd_ws_home(token(window)) == zd_ws_current() &&
            [windows raise:token(window) forApp:target]) zd_ws_focus(token(window));
        dispatch_async(dispatch_get_main_queue(), ^{ if (request == navigation) navigating = false; });
    }});
}

static void navigate(Navigation action, uint8_t destination, NSRunningApplication *app, void (^fallback)(void)) {
    uint64_t request = ++navigation;
    navigating = true;
    NSData *screens = layout;
    zdVideoStop();
    dispatch_async(desktopQueue, ^{ @autoreleasepool {
        [windows refreshUnsupported];
        if (app) [windows refresh:app];
        ZDChoice choice = {0};
        uint32_t result = 0;
        uint8_t desk = destination;
        uintptr_t send = 0;
        if (action == ActivateApp) {
            choice = zd_ws_choose(token(app));
            desk = choice.desktop; // 0 means normal launcher/switcher fallback
        } else if (action == SendWindow || action == FollowWindow) {
            uintptr_t focused = app.active ? [windows focusedWindow:app] : 0;
            if (!focused) result = 1;
            else if (action == SendWindow) send = focused;
            else {
                desk = zd_ws_home(focused);
                if (!desk || desk == zd_ws_current()) result = 1;
                choice = (ZDChoice){ token(app), focused, desk };
            }
        }
        if (!result && desk) {
            result = zd_ws_change(desk, send, screens.bytes, screenCount(screens));
            if (!result && (action == SelectDesktop || action == SendWindow)) choice = zd_ws_choose(0);
        }
        uint8_t active = zd_ws_current();
        NSRunningApplication *target = (__bridge NSRunningApplication *)(void *)choice.app;
        id window = (__bridge id)(void *)choice.window;
        dispatch_async(dispatch_get_main_queue(), ^{
            finishNavigation(request, action, result, active, target, window, fallback);
        });
    }});
}

void zdDesktopRequest(uint8_t desktop, bool send) {
    zdDesktopCheckAccess();
    if (!current || needsRestore || paused || restoring || shutdownReply || desktop < 1 || desktop > 9 ||
        dock_switch_count() || (send && navigating) || !dockBarPrepareDesktopChange()) return;
    if (desktop == current && !navigating) return;
    NSRunningApplication *front = send ? (__bridge NSRunningApplication *)(void *)dock_front_token() : nil;
    if (send && !front) { NSBeep(); return; }
    navigate(send ? SendWindow : SelectDesktop, desktop, front, nil);
}

void zdDesktopActivate(NSRunningApplication *app, void (^fallback)(void)) {
    if (shutdownReply || paused) return;
    zdDesktopCheckAccess();
    if (!current || needsRestore || restoring) { fallback(); return; }
    navigate(ActivateApp, 0, app, ^{
        if (!app.terminated && app.activationPolicy == NSApplicationActivationPolicyRegular) fallback();
    });
}

// Called on the desktop queue. Only follow a parked window if it is still
// really focused after returning to AppKit (not an echo from our own raise).
static void focused(NSRunningApplication *app, uintptr_t window) {
    if (!window || !app.active) return;
    uint8_t home = zd_ws_home(window);
    if (!home) return;
    if (home == zd_ws_current()) { zd_ws_focus(window); return; }
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!current || zdDesktopBusy() || !app.active || dock_front_token() != token(app) || dock_switch_count()) return;
        zdDesktopCheckAccess();
        if (!needsRestore && dockBarPrepareDesktopChange()) navigate(FollowWindow, 0, app, nil);
    });
}

void zdDesktopActivated(NSRunningApplication *app) {
    if (needsRestore || zdDesktopBusy()) return;
    if (!tracking) {
        // Permission may have been granted in System Settings since launch.
        if (!dockBarAutoHides()) zdDesktopBarChanged(false);
        return;
    }
    dispatch_async(desktopQueue, ^{ @autoreleasepool {
        if (app.active && !app.terminated) {
            [windows refresh:app];
            focused(app, [windows focusedWindow:app]);
        }
    }});
}

void zdDesktopApp(NSRunningApplication *app, bool present) {
    if (!tracking || shutdownReply) return;
    NSData *screens = layout;
    dispatch_async(desktopQueue, ^{ @autoreleasepool {
        if (!windows) return;
        if (present) {
            if (!app.terminated && app.activationPolicy == NSApplicationActivationPolicyRegular) [windows attach:app];
        } else {
            if (screens && !app.terminated && (!AXIsProcessTrusted() ||
                zd_ws_restore_app(token(app), screens.bytes, screenCount(screens)))) {
                dispatch_async(dispatch_get_main_queue(), ^{ requireRecovery(); });
                return;
            }
            [windows detach:app];
        }
    }});
}

void zdDesktopScreensChanged(void) {
    zdVideoStop();
    if (!layout || paused || shutdownReply) return;
    NSData *next = screenLayout();
    if (!next.length || [layout isEqualToData:next]) return;
    bool changed = layout.length != next.length;
    const ZDScreen *old = layout.bytes, *new = next.bytes;
    for (size_t i = 0; !changed && i < screenCount(next); ++i)
        changed = memcmp(&old[i].frame, &new[i].frame, sizeof(ZDRect)) != 0;
    layout = next;
    if (changed && !restoring) gather(false);
}

void zdDesktopPause(bool suspend) {
    if (paused == suspend || shutdownReply) return;
    paused = suspend;
    if (paused) { cancelNavigation(); zdVideoStop(); }
    else {
        zdDesktopCheckAccess();
        zdDesktopScreensChanged();
        if (current && !restoring) dispatch_async(desktopQueue, ^{
            uint8_t active = zd_ws_current();
            dispatch_async(dispatch_get_main_queue(), ^{ if (current && !navigating) current = active; });
        });
    }
    zdDesktopKeys(!paused && current && !needsRestore, !paused && zdVideoAvailable());
}

static void enableDesktops(bool interactive) {
    if (!AXIsProcessTrusted()) {
        if (interactive) {
            AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)@{ (__bridge NSString *)kAXTrustedCheckOptionPrompt: @YES });
            explain(@"Allow ZigDock in Accessibility, then enable workspaces again.");
        }
        return;
    }
    if (anotherInstance()) {
        if (interactive) explain(@"Close the other ZigDock before enabling workspaces.");
        return;
    }
    NSData *snapshot = screenLayout();
    if (!snapshot.length || (interactive && !dock_workspaces_save(true))) { NSBeep(); return; }
    layout = snapshot;
    current = 1;
    syncRegistry();
    zdDesktopKeys(true, zdVideoAvailable());
}

void zdDesktopToggle(void) {
    if (zdDesktopBusy() || needsRestore || dock_switch_count() || !dockBarPrepareDesktopChange()) return;
    if (!current) { enableDesktops(true); return; }
    if (!dock_workspaces_save(false)) { NSBeep(); return; }
    current = 0;
    zdDesktopKeys(false, zdVideoAvailable());
    gather(false);
}

void zdDesktopsStart(void) {
    // Cmd-Tab can work without AX. Report this process's actual fitting
    // state, not that of a Terminal preview or a previous build.
    NSString *key = [NSString stringWithFormat:@"user.uid.%u.local.zigdock.fitting.%d", getuid(), getpid()];
    if (notify_register_check(key.UTF8String, &fittingToken) == NOTIFY_STATUS_OK && fitting)
        notify_set_state(fittingToken, fitting);
    // Access can be granted while Settings remains frontmost. A notification
    // is only a hint; always re-check trust in this process before attaching.
    accessObserver = [NSDistributedNotificationCenter.defaultCenter addObserverForName:@"com.apple.accessibility.api"
        object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
            zdDesktopCheckAccess();
        }];
    zdDesktopBarChanged(false);
    if (dock_workspaces_load()) enableDesktops(false);
    if (!current) zdDesktopKeys(false, zdVideoAvailable());
}

void zdDesktopsStop(void (^done)(void)) {
    shutdownReply = done;
    if (accessObserver) [NSDistributedNotificationCenter.defaultCenter removeObserver:accessObserver];
    if (fittingToken != NOTIFY_TOKEN_INVALID) notify_cancel(fittingToken);
    zdDesktopKeys(false, false);
    zdVideoStop();
    if (!desktopQueue) completeRestore(done);
    else if (!restoring) gather(false);
}
