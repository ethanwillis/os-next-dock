#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

// All calls are on AppKit's main thread. Borrowed paths are NUL-terminated
// filesystem representations and remain valid only until the next mutation.
size_t dock_count(void);
size_t dock_pinned_count(void);
const char *dock_path_at(size_t index);
bool dock_running_at(size_t index);
// gap is an insertion boundary in the pin list BEFORE removing an old pin.
bool dock_pin(const char *path, size_t gap);
bool dock_unpin(const char *path);
void dock_open(const char *path);

// Native view, created once after the initial model snapshot.
void dock_ui_start(void);
void dock_ui_reload(void);

// Allocation-free strip geometry (points). Coordinates are stable during drags.
typedef struct {
    size_t count, pins;
    double icon, pitch, width, pin_end, edge, scroll, max_scroll;
} DockGeometry;
DockGeometry dock_measure(size_t count, size_t pins, double available, double scroll);
double dock_item_x(const DockGeometry *strip, size_t index);
size_t dock_hit(const DockGeometry *strip, double view_x); // SIZE_MAX for non-icons
size_t dock_gap(const DockGeometry *strip, double view_x);

// Workspace supplies stable opaque instance tokens, not recyclable PIDs.
void dock_run(void);
void dock_process_up(uintptr_t instance, const char *path);
void dock_process_down(uintptr_t instance);
void dock_process_activated(uintptr_t instance);

// A switch session is a snapshot of running apps in most-recently-used order.
// Count zero means no session. Borrowed paths obey the same rules as the bar.
size_t dock_switch_count(void);
size_t dock_switch_index(void);
const char *dock_switch_path_at(size_t index);
bool dock_switch_step(bool reverse, uintptr_t frontmost);
void dock_switch_select(size_t index); // highlight only; release still owns activation
void dock_switch_sync_pointer(void); // consume pending movement over the visible HUD
void dock_switch_end(bool commit);
void dock_switch_present(bool list_changed); // defer HUD update; hide if empty
uintptr_t dock_front_token(void);
void dock_activate_token(uintptr_t instance); // activate only a still-running instance
void dock_keys_start(void);
void dock_keys_stop(void);
void dock_keys_switching(bool open); // reserve Cmd-Escape only during a switch session
void dock_keys_status(bool ready);

#ifdef __OBJC__
#import <AppKit/AppKit.h>
// nil for anything other than a local application bundle. Canonical URL paths
// give Finder drops and NSWorkspace observations the same identity.
NSString *dockCanonicalAppPath(NSURL *url);
// Shared bar cache: no second copy of application icons in the switcher.
NSImage *dockBarIcon(NSString *path);
NSString *dockBarName(NSString *path);
#endif
