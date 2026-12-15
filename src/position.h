#pragma once
#include <stdbool.h>

// Screen edge holding the bar. Values are stored by Zig (Store.Edge); keep the order.
typedef enum { DockEdgeBottom, DockEdgeTop, DockEdgeLeft, DockEdgeRight } DockEdge;

// All calls are on AppKit's main thread, after main.zig has opened the data directory.

// Zig storage (<data dir>/position). Load never fails: a missing, unreadable or
// invalid file means Bottom and is left untouched. Save replaces the file
// atomically; false means nothing changed on disk and the bar must not move.
DockEdge dock_position_load(void);
bool dock_position_save(DockEdge edge);

// Zig storage (<data dir>/autohide, "on\n" or "off\n"). Same contract as the
// position: a missing, unreadable or invalid file means true (auto-hide) and is
// left untouched; false from save means nothing changed and the mode must not.
bool dock_autohide_load(void);
bool dock_autohide_save(bool enabled);

// Status-bar item (position_menu.m). Creates and retains the item once and
// returns the saved edge for the bar's first layout. It neither loads nor
// applies the auto-hide preference (dock_ui_start does, after the first
// layout); it calls dockBarSetEdge/dockBarSetAutoHide only after a user choice
// has been saved, and reads the bar's state through the getters below.
// Primary click (or AXPress): dockBarToggleVisibility while dockBarAutoHides,
// otherwise the settings menu. Right-click, Control-click, Option-click and the
// "Dock Settings" accessibility action always open the settings menu.
DockEdge dockInstallPositionMenu(void);

// Bar integration (bar.m): lay the existing panel out along `edge`.
void dockBarSetEdge(DockEdge edge);
// Bar integration (bar.m): auto-hide mode and current on-screen state.
bool dockBarAutoHides(void);
bool dockBarIsVisible(void);
// Reveal a hidden bar or dismiss a revealed one; only meaningful while auto-hiding.
void dockBarToggleVisibility(void);
// Apply a mode that has already been saved (or loaded at startup).
void dockBarSetAutoHide(bool enabled);
// true while the settings menu is open, false once it closes (balanced). A
// chosen item's action can arrive after the false call.
void dockBarSettingsTracking(bool tracking);
