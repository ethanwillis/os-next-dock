//! C ABI for `desktops.h`. The single instance is touched only on the
//! `local.zigdock.desktops` serial queue; the AX calls below block on other
//! applications and must never run on main.
const std = @import("std");
const Workspaces = @import("Workspaces.zig");
const Rect = Workspaces.Rect;
const Screen = Workspaces.Screen;

/// Queue-only (`ax_windows.m`). Tokens are canonical retained AX elements.
extern fn zd_ax_read(app: usize, window: usize, frame: *Rect) u32;
extern fn zd_ax_place(window: usize, x: f64, y: f64) bool;
extern fn zd_ax_resize(window: usize, width: f64, height: f64) bool;

var workspaces: Workspaces = .{ .allocator = std.heap.c_allocator };

const Native = struct {
    pub fn read(_: Native, app: usize, window: usize, frame: *Rect) Workspaces.Read {
        return @enumFromInt(zd_ax_read(app, window, frame));
    }

    pub fn place(_: Native, window: usize, x: f64, y: f64) bool {
        return zd_ax_place(window, x, y);
    }

    pub fn resize(_: Native, window: usize, width: f64, height: f64) bool {
        return zd_ax_resize(window, width, height);
    }
};

fn screenSlice(screens: ?[*]const Screen, count: usize) []const Screen {
    const list = screens orelse return &.{};
    return list[0..count];
}

export fn zd_ws_bar(bar: ?*const Workspaces.Bar) void {
    workspaces.setBar(if (bar) |layout| layout.* else null, Native{});
}

export fn zd_ws_fit(window: usize, frame: *const Rect) void {
    workspaces.fitWindow(window, frame.*, Native{});
}

/// True when the window is managed afterwards.
export fn zd_ws_observe(app: usize, window: usize, hidden: bool, minimized: bool) bool {
    return workspaces.observe(app, window, hidden, minimized) catch {
        std.log.err("cannot track a new window: out of memory; leaving it unmanaged", .{});
        return false;
    };
}

export fn zd_ws_forget(window: usize) void {
    workspaces.forget(window);
}

export fn zd_ws_focus(window: usize) void {
    workspaces.focus(window);
}

export fn zd_ws_home(window: usize) u8 {
    return workspaces.home(window);
}

export fn zd_ws_current() u8 {
    return workspaces.current;
}

export fn zd_ws_choose(app: usize) Workspaces.Choice {
    return workspaces.choose(app);
}

export fn zd_ws_change(desktop: u8, send: usize, screens: ?[*]const Screen, count: usize) u32 {
    return @intFromEnum(workspaces.change(desktop, send, screenSlice(screens, count), Native{}));
}

export fn zd_ws_restore_app(app: usize, screens: ?[*]const Screen, count: usize) u32 {
    return @intFromEnum(workspaces.restoreApp(app, screenSlice(screens, count), Native{}));
}

export fn zd_ws_recover(screens: ?[*]const Screen, count: usize) u32 {
    return @intFromEnum(workspaces.recover(screenSlice(screens, count), Native{}));
}

export fn zd_ws_deinit() void {
    workspaces.deinit();
}
