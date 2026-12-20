#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include "position.h"

// Desktop queue only. Window and instance tokens borrow the registry's retained
// objects; neither a token nor a row pointer may outlive its registration.
typedef struct { double x, y, width, height; } ZDRect;
typedef struct { ZDRect frame, usable; } ZDScreen;
typedef struct { ZDRect strip, usable; DockEdge edge; } ZDBarLayout;
void zd_ws_bar(const ZDBarLayout *bar); // NULL releases persistent bar adjustments
void zd_ws_fit(uintptr_t window, const ZDRect *frame);
typedef struct { uintptr_t app, window; uint8_t desktop; } ZDChoice;
bool zd_ws_observe(uintptr_t app, uintptr_t window, bool hidden, bool minimized);
void zd_ws_forget(uintptr_t window);
void zd_ws_focus(uintptr_t window);
uint8_t zd_ws_home(uintptr_t window);
uint8_t zd_ws_current(void);
ZDChoice zd_ws_choose(uintptr_t app);
// Result: 0 success, 1 unavailable action, 2 failed placement / recovery.
// send == 0 switches; desktop == 0 and send == 0 gathers onto desktop 1.
uint32_t zd_ws_change(uint8_t desktop, uintptr_t send, const ZDScreen *screens, size_t count);
uint32_t zd_ws_restore_app(uintptr_t app, const ZDScreen *screens, size_t count);
uint32_t zd_ws_recover(const ZDScreen *screens, size_t count);
void zd_ws_deinit(void);
// Read: 0 ready, 1 hidden/minimized with readable frame, 2 gone, 3 unavailable.
uint32_t zd_ax_read(uintptr_t app, uintptr_t window, ZDRect *frame);
bool zd_ax_place(uintptr_t window, double x, double y);
bool zd_ax_resize(uintptr_t window, double width, double height);

// Main thread only, like dock.h. Current desktop is 0 while not managing.
bool dock_workspaces_load(void);
bool dock_workspaces_save(bool enabled);
uintptr_t dock_preferred_token(const char *path);
void dockReplayDesktopApps(void);
bool dockBarPrepareDesktopChange(void);

#ifdef __OBJC__
#import <AppKit/AppKit.h>
void zdDesktopsStart(void);
void zdDesktopsStop(void (^done)(void));
void zdDesktopApp(NSRunningApplication *app, bool present);
void zdDesktopActivated(NSRunningApplication *app);
void zdDesktopPause(bool paused);
void zdDesktopScreensChanged(void);
NSRect dockBarFrame(DockEdge *edge);
// Also reported by the running agent to scripts/zig-dock status.
typedef enum { ZDFitAutoHide = 1, ZDFitNeedsAccess, ZDFitAnotherInstance, ZDFitEnabled } ZDFittingState;
ZDFittingState zdDesktopFitting(void);
void zdDesktopBarChanged(bool prompt);
void zdDesktopActivate(NSRunningApplication *app, void (^fallback)(void));
void zdDesktopRequest(uint8_t desktop, bool send);
void zdDesktopGather(bool recoverCorners);
void zdDesktopToggle(void);
void zdDesktopCheckAccess(void);
uint8_t zdDesktopCurrent(void);
bool zdDesktopNeedsRestore(void);
bool zdDesktopBusy(void);
void zdInstallDesktopMenu(NSMenu *menu);
void zdUpdateDesktopMenu(void);
void zdDesktopKeys(bool desktops, bool video);
bool zdVideoAvailable(void);
bool zdVideoActive(void);
void zdVideoToggle(void);
void zdVideoStop(void);
#endif
