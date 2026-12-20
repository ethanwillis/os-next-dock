//! Session-only per-window desktops 1–9, switched on every display together.
//! Rows are compact live records keyed by canonical native tokens (retained
//! window elements and their exact application instance). Nothing is
//! persisted. Only `observe` allocates; focus, selection, switching, sending
//! and gathering work in place. Physical moves go through a synchronous
//! `native` boundary with `read(app, window, *Rect) Read`,
//! `place(window, x, y) bool` and `resize(window, width, height) bool`. Indices,
//! never row pointers, are held across native calls, and vanished rows are
//! removed only after a transition finishes iterating.
const std = @import("std");
const Workspaces = @This();
const Allocator = std.mem.Allocator;

/// Accessibility points: origin at the primary display's top left, y down.
pub const Rect = extern struct { x: f64, y: f64, width: f64, height: f64 };
pub const Screen = extern struct { frame: Rect, usable: Rect };
/// The actual strip and primary visible frame, both in Accessibility points.
pub const Bar = extern struct {
    strip: Rect,
    usable: Rect,
    edge: @import("Store.zig").Edge,

    fn fit(bar: Bar, frame: Rect) Rect {
        const u = bar.usable;
        const s = bar.strip;
        // Leave windows on neighbouring displays and beside the strip alone.
        const cx = frame.x + frame.width / 2;
        const cy = frame.y + frame.height / 2;
        if (cx < u.x or cx >= maxX(u) or cy < u.y or cy >= maxY(u) or
            overlap(frame.x, frame.width, s.x, s.width) == 0 or
            overlap(frame.y, frame.height, s.y, s.height) == 0) return frame;

        // Move just enough to clear the bar. Reduce only the perpendicular
        // dimension, and only when moving alone cannot make the window fit.
        var result = frame;
        switch (bar.edge) {
            .top, .bottom => {
                const lo = if (bar.edge == .top) maxY(s) else u.y;
                const hi = if (bar.edge == .bottom) s.y else maxY(u);
                if (hi <= lo) return frame;
                result.height = @min(frame.height, hi - lo);
                result.y = std.math.clamp(frame.y, lo, @max(lo, hi - result.height));
            },
            .left, .right => {
                const lo = if (bar.edge == .left) maxX(s) else u.x;
                const hi = if (bar.edge == .right) s.x else maxX(u);
                if (hi <= lo) return frame;
                result.width = @min(frame.width, hi - lo);
                result.x = std.math.clamp(frame.x, lo, @max(lo, hi - result.width));
            },
        }
        return result;
    }
};
/// All zero when nothing qualifies.
pub const Choice = extern struct { app: usize = 0, window: usize = 0, desktop: u8 = 0 };
pub const Point = struct { x: f64, y: f64 };

/// `zd_ax_read`: hidden/minimized windows still report their frame.
pub const Read = enum(u32) { ready = 0, unavailable = 1, gone = 2, unsupported = 3, _ };
pub const Result = enum(u32) { ok = 0, refused = 1, incomplete = 2 };

pub const desktop_count = 9;
/// Height of the strip a restored window must keep reachable.
const title_height = 28;
/// Smallest reachable title width, or the whole width of narrower windows.
const title_grip = 40;
/// Accepted parking readback: inside the outer corner by at most this much.
const sliver_width = 2;
const sliver_height = 64;
/// Confirmation tolerance for restores and the parked-point comparison.
const tolerance = 1;
const vanished = 0;

const Window = struct {
    app: usize,
    window: usize,
    desktop: u8, // 1...9; `vanished` only until the running transition sweeps it
    focus: u64 = 0,
    hidden: bool = false,
    minimized: bool = false,
    original: ?Point = null, // live origin saved before our first write; set = we own the position
    parked: ?Point = null, // actual readback after parking, not the requested point
    // Independent of parking: the parked origin can itself be a fitted one.
    fit: ?struct { original: Rect, applied: Rect, revision: u64 } = null,
};

allocator: Allocator,
windows: std.ArrayList(Window) = .empty,
current: u8 = 1,
stamp: u64 = 0,
bar: ?Bar = null,
bar_revision: u64 = 0,
/// Set by an incomplete placement; only a gather that resolves every owned
/// origin clears it. New switches and sends are refused meanwhile.
blocked: bool = false,

/// Leaves the instance empty and reusable on re-enable.
pub fn deinit(self: *Workspaces) void {
    self.windows.deinit(self.allocator);
    self.* = .{ .allocator = self.allocator };
}

fn find(self: *const Workspaces, window: usize) ?usize {
    for (self.windows.items, 0..) |row, i| if (row.window == window) return i;
    return null;
}

/// Returns whether the window is managed afterwards. A failed insertion
/// leaves the window unmanaged and every existing row intact.
pub fn observe(self: *Workspaces, app: usize, window: usize, hidden: bool, minimized: bool) Allocator.Error!bool {
    if (app == 0 or window == 0) return false;
    if (self.find(window)) |i| {
        const row = &self.windows.items[i];
        if (row.app != app) {
            // A recycled token missed its forget: the old window is gone.
            row.* = .{ .app = app, .window = window, .desktop = self.current, .hidden = hidden, .minimized = minimized };
            return true;
        }
        // Unparked windows reappear where the user is; parked ones keep their desktop.
        if ((row.hidden or row.minimized) and !hidden and !minimized and row.original == null) row.desktop = self.current;
        row.hidden = hidden;
        row.minimized = minimized;
        return true;
    }
    try self.windows.append(self.allocator, .{ .app = app, .window = window, .desktop = self.current, .hidden = hidden, .minimized = minimized });
    return true;
}

/// Call before the native token is released.
pub fn forget(self: *Workspaces, window: usize) void {
    if (self.find(window)) |i| _ = self.windows.swapRemove(i);
}

/// A null bar releases only geometry we still own. Parked windows catch up
/// after restoration; a layout change must never pull one out of its corner.
pub fn setBar(self: *Workspaces, bar: ?Bar, native: anytype) void {
    self.bar = bar;
    self.bar_revision += 1;
    for (self.windows.items, 0..) |row, i| {
        if (row.original != null or (bar == null and row.fit == null)) continue;
        var frame: Rect = undefined;
        switch (native.read(row.app, row.window, &frame)) {
            .ready => {},
            .unavailable => if (bar != null) continue,
            else => continue,
        }
        self.adjust(i, frame, native);
    }
}

/// Admission, activation and completed AX move/resize events supply the live
/// frame. Never infer ownership from a notification's timing.
pub fn fitWindow(self: *Workspaces, window: usize, frame: Rect, native: anytype) void {
    const i = self.find(window) orelse return;
    const row = self.windows.items[i];
    if (row.original == null and !row.hidden and !row.minimized) self.adjust(i, frame, native);
}

fn adjust(self: *Workspaces, i: usize, frame: Rect, native: anytype) void {
    if (self.bar == null and self.windows.items[i].fit == null) return;
    const row = self.windows.items[i];
    var source = frame;
    if (row.fit) |saved| {
        if (std.meta.eql(frame, saved.applied)) {
            // Includes notifications generated by our own AX writes, even
            // when an app snapped the requested size to its own minimum.
            if (saved.revision == self.bar_revision) return;
            source = saved.original;
        }
        self.windows.items[i].fit = null; // a user edit supersedes the old baseline
    }
    const target = if (self.bar) |bar| bar.fit(source) else source;
    const fitting = !std.meta.eql(source, target);
    var actual = frame;
    if (!std.meta.eql(frame, target)) {
        // Shrink before moving, grow afterwards. Changing from a horizontal
        // to a vertical edge can require both in the same transition.
        const w = @min(frame.width, target.width);
        const h = @min(frame.height, target.height);
        if ((w != frame.width or h != frame.height) and !native.resize(row.window, w, h)) return;
        if (frame.x != target.x or frame.y != target.y) _ = native.place(row.window, target.x, target.y);
        if (target.width > w or target.height > h) _ = native.resize(row.window, target.width, target.height);
        if (!fitting) return;
        switch (native.read(row.app, row.window, &actual)) {
            .ready, .unavailable => {},
            else => return,
        }
    }
    if (fitting) self.windows.items[i].fit = .{ .original = source, .applied = actual, .revision = self.bar_revision };
}

/// Records genuine focus. A focused window we do not displace is visibly where
/// the user is, so it joins the current desktop.
pub fn focus(self: *Workspaces, window: usize) void {
    const i = self.find(window) orelse return;
    self.stamp += 1;
    const row = &self.windows.items[i];
    row.focus = self.stamp;
    if (row.original == null) row.desktop = self.current;
}

/// The desktop a window must be shown on: its own while we hold it parked,
/// otherwise the current one. Zero for unknown windows.
pub fn home(self: *const Workspaces, window: usize) u8 {
    const i = self.find(window) orelse return 0;
    const row = self.windows.items[i];
    return if (row.original != null) row.desktop else self.current;
}

fn newer(rows: []const Window, i: usize, best: ?usize) bool {
    return if (best) |b| rows[i].focus > rows[b].focus else true;
}

/// `app == 0`: the most recently focused visible window of the current desktop.
/// Otherwise that instance's current-desktop window (hidden allowed: the app
/// was explicitly selected), else its most recently focused one elsewhere.
pub fn choose(self: *const Workspaces, app: usize) Choice {
    const rows = self.windows.items;
    var best: ?usize = null;
    if (app == 0) {
        for (rows, 0..) |row, i| {
            if (row.desktop == self.current and !row.hidden and !row.minimized and row.original == null and newer(rows, i, best)) best = i;
        }
    } else {
        for (rows, 0..) |row, i| {
            if (row.app == app and !row.minimized and row.desktop == self.current and row.original == null and newer(rows, i, best)) best = i;
        }
        if (best == null) for (rows, 0..) |row, i| {
            if (row.app == app and !row.minimized and row.desktop != self.current and newer(rows, i, best)) best = i;
        };
    }
    const b = best orelse return .{};
    return .{ .app = rows[b].app, .window = rows[b].window, .desktop = rows[b].desktop };
}

/// `change(n, 0)` switches to n, even an empty desktop. `change(n, window)`
/// sends the active, visible window to n and stays put. `change(0, 0)` gathers
/// every owned window on 1. Nothing moves for `.refused`; `.incomplete` means
/// some owned origin could not be restored and remains for another gather.
pub fn change(self: *Workspaces, desktop: u8, send: usize, screens: []const Screen, native: anytype) Result {
    if (desktop > desktop_count or !validScreens(screens)) return .refused;
    if (desktop == 0) return if (send == 0) self.gather(screens, native) else .refused;
    if (send != 0) {
        const i = self.find(send) orelse return .refused;
        const row = self.windows.items[i];
        if (row.desktop != self.current or row.hidden or row.minimized or row.original != null) return .refused;
    }
    if (self.blocked) return .incomplete;
    if (send != 0) return self.sendWindow(desktop, self.find(send).?, screens, native);
    if (desktop == self.current) return .ok;

    const old = self.current;
    var i: usize = 0;
    while (i < self.windows.items.len) : (i += 1) {
        const row = self.windows.items[i];
        if (row.desktop != desktop or row.original == null) continue;
        if (self.restore(i, screens, native) == .failed) return self.fail(screens, native);
    }
    self.current = desktop;
    i = 0;
    while (i < self.windows.items.len) : (i += 1) {
        if (self.windows.items[i].desktop != old) continue;
        if (self.park(i, screens, native) == .failed) return self.fail(screens, native);
    }
    self.sweep();
    return .ok;
}

fn sendWindow(self: *Workspaces, desktop: u8, i: usize, screens: []const Screen, native: anytype) Result {
    if (desktop == self.current) return .ok;
    switch (self.park(i, screens, native)) {
        .moved => {
            self.windows.items[i].desktop = desktop;
            return .ok;
        },
        .failed => return self.fail(screens, native),
        .skipped, .gone => {
            self.sweep();
            return .refused;
        },
    }
}

/// Restores only `app`'s owned windows (before dropping a still-live instance);
/// they join the current desktop.
pub fn restoreApp(self: *Workspaces, app: usize, screens: []const Screen, native: anytype) Result {
    if (!validScreens(screens)) return .refused;
    var resolved = true;
    var i: usize = 0;
    while (i < self.windows.items.len) : (i += 1) {
        const row = self.windows.items[i];
        if (row.app != app or row.original == null) continue;
        switch (self.restore(i, screens, native)) {
            .moved => self.windows.items[i].desktop = self.current,
            .failed => resolved = false,
            .skipped, .gone => {},
        }
    }
    self.sweep();
    if (resolved) return .ok;
    self.blocked = true;
    return .incomplete;
}

/// Explicit crash recovery: gathers owned windows on 1, then centers unowned
/// windows matching the tight parking signature on the primary display.
pub fn recover(self: *Workspaces, screens: []const Screen, native: anytype) Result {
    if (!validScreens(screens)) return .refused;
    const resolved = self.gatherRows(screens, native);
    self.blocked = !resolved;
    var centered = true;
    for (self.windows.items, 0..) |row, i| {
        if (row.desktop == vanished or row.original != null) continue;
        var frame: Rect = undefined;
        switch (native.read(row.app, row.window, &frame)) {
            .ready, .unavailable => {},
            .gone => {
                self.windows.items[i].desktop = vanished;
                continue;
            },
            else => continue,
        }
        if (!validRect(frame) or !isSliver(frame, screens)) continue;
        const target = centerTarget(frame, screens);
        _ = native.place(row.window, target.x, target.y);
        if (!self.confirm(i, target, native)) centered = false;
    }
    self.sweep();
    return if (resolved and centered) .ok else .incomplete;
}

fn gather(self: *Workspaces, screens: []const Screen, native: anytype) Result {
    const resolved = self.gatherRows(screens, native);
    self.sweep();
    self.blocked = !resolved;
    return if (resolved) .ok else .incomplete;
}

/// One pass, never retried: unresolved origins stay for the next gather.
fn gatherRows(self: *Workspaces, screens: []const Screen, native: anytype) bool {
    self.current = 1;
    var resolved = true;
    var i: usize = 0;
    while (i < self.windows.items.len) : (i += 1) {
        if (self.windows.items[i].desktop == vanished) continue;
        self.windows.items[i].desktop = 1;
        if (self.windows.items[i].original != null and self.restore(i, screens, native) == .failed) resolved = false;
    }
    return resolved;
}

/// Stops parking, undoes any partial displacement and gathers on 1.
fn fail(self: *Workspaces, screens: []const Screen, native: anytype) Result {
    _ = self.gatherRows(screens, native);
    self.sweep();
    self.blocked = true;
    return .incomplete;
}

fn sweep(self: *Workspaces) void {
    var i = self.windows.items.len;
    while (i > 0) {
        i -= 1;
        if (self.windows.items[i].desktop == vanished) _ = self.windows.swapRemove(i);
    }
}

const Outcome = enum { moved, skipped, gone, failed };

/// Confirm the workspace move before applying any pending bar change.
fn confirm(self: *Workspaces, i: usize, target: Point, native: anytype) bool {
    const row = self.windows.items[i];
    var frame: Rect = undefined;
    const state = native.read(row.app, row.window, &frame);
    return switch (state) {
        .ready, .unavailable => blk: {
            if (!validRect(frame) or !near(origin(frame), target)) break :blk false;
            self.disown(i);
            if (state == .ready or self.bar == null) self.adjust(i, frame, native);
            break :blk true;
        },
        .gone => blk: {
            self.windows.items[i].desktop = vanished;
            break :blk true;
        },
        else => false,
    };
}

fn restore(self: *Workspaces, i: usize, screens: []const Screen, native: anytype) Outcome {
    const row = self.windows.items[i];
    var frame: Rect = undefined;
    switch (native.read(row.app, row.window, &frame)) {
        .ready, .unavailable => {},
        .gone => {
            self.windows.items[i].desktop = vanished;
            return .gone;
        },
        else => return .failed, // keep the origin for another gather
    }
    if (!validRect(frame)) return .failed;
    if (row.parked) |parked| if (!near(origin(frame), parked)) {
        // The user or app already moved it: adopt that position.
        self.disown(i);
        return .skipped;
    };
    const target = restoreTarget(row.original.?, frame, screens);
    _ = native.place(row.window, target.x, target.y);
    if (!self.confirm(i, target, native)) return .failed;
    if (self.windows.items[i].desktop == vanished) return .gone;
    return .moved;
}

fn disown(self: *Workspaces, i: usize) void {
    self.windows.items[i].original = null;
    self.windows.items[i].parked = null;
}

fn park(self: *Workspaces, i: usize, screens: []const Screen, native: anytype) Outcome {
    const row = self.windows.items[i];
    if (row.original != null or row.hidden or row.minimized) return .skipped;
    var frame: Rect = undefined;
    switch (native.read(row.app, row.window, &frame)) {
        .ready => {},
        .gone => {
            self.windows.items[i].desktop = vanished;
            return .gone;
        },
        else => return .skipped, // untouched and visible
    }
    if (!validRect(frame) or isSliver(frame, screens)) return .skipped;
    self.windows.items[i].original = origin(frame); // before the write, once
    const target = parkPoint(screens);
    _ = native.place(row.window, target.x, target.y);
    switch (native.read(row.app, row.window, &frame)) {
        .ready, .unavailable => if (validRect(frame) and isSliver(frame, screens)) {
            self.windows.items[i].parked = origin(frame);
            return .moved;
        },
        .gone => {
            self.windows.items[i].desktop = vanished;
            return .gone;
        },
        else => {},
    }
    return .failed;
}

// Geometry: pure value operations.

fn maxX(r: Rect) f64 {
    return r.x + r.width;
}

fn maxY(r: Rect) f64 {
    return r.y + r.height;
}

fn origin(r: Rect) Point {
    return .{ .x = r.x, .y = r.y };
}

fn near(a: Point, b: Point) bool {
    return @abs(a.x - b.x) <= tolerance and @abs(a.y - b.y) <= tolerance;
}

fn overlap(a: f64, a_len: f64, b: f64, b_len: f64) f64 {
    return @max(0, @min(a + a_len, b + b_len) - @max(a, b));
}

fn validRect(r: Rect) bool {
    return std.math.isFinite(r.x) and std.math.isFinite(r.y) and std.math.isFinite(r.width) and std.math.isFinite(r.height) and r.width > 0 and r.height > 0;
}

fn validScreens(screens: []const Screen) bool {
    if (screens.len == 0) return false;
    for (screens) |s| if (!validRect(s.frame) or !validRect(s.usable)) return false;
    return true;
}

/// Greatest frame maxX, ties broken by greatest maxY, so parked windows never
/// hang onto a neighbouring display.
fn parkScreen(screens: []const Screen) usize {
    var best: usize = 0;
    for (screens[1..], 1..) |s, i| {
        const b = screens[best].frame;
        if (maxX(s.frame) > maxX(b) or (maxX(s.frame) == maxX(b) and maxY(s.frame) > maxY(b))) best = i;
    }
    return best;
}

pub fn parkPoint(screens: []const Screen) Point {
    const f = screens[parkScreen(screens)].frame;
    return .{ .x = maxX(f) - 1, .y = maxY(f) - 1 };
}

/// A visible sliver at the outer corner and no wider strip on any other display.
pub fn isSliver(frame: Rect, screens: []const Screen) bool {
    const p = parkScreen(screens);
    const f = screens[p].frame;
    if (!(frame.x < maxX(f) and frame.x >= maxX(f) - sliver_width)) return false;
    if (!(frame.y < maxY(f) and frame.y >= maxY(f) - sliver_height)) return false;
    for (screens, 0..) |s, i| {
        if (i == p) continue;
        const w = overlap(frame.x, frame.width, s.frame.x, s.frame.width);
        const h = overlap(frame.y, frame.height, s.frame.y, s.frame.height);
        if (w > sliver_width and h > 0) return false;
    }
    return true;
}

fn titleReachable(at: Point, size: Rect, screens: []const Screen) bool {
    const th = @min(size.height, title_height);
    const grip = @min(size.width, title_grip);
    for (screens) |s| {
        const u = s.usable;
        if (at.y >= u.y - tolerance and at.y + th <= maxY(u) + tolerance and overlap(at.x, size.width, u.x, u.width) >= grip) return true;
    }
    return false;
}

/// The original origin when its title area is reachable; otherwise clamped
/// into the primary (first) display's usable frame without resizing.
pub fn restoreTarget(original: Point, size: Rect, screens: []const Screen) Point {
    if (titleReachable(original, size, screens)) return original;
    const u = screens[0].usable;
    return .{
        .x = std.math.clamp(original.x, u.x, @max(u.x, maxX(u) - size.width)),
        .y = std.math.clamp(original.y, u.y, @max(u.y, maxY(u) - @min(size.height, title_height))),
    };
}

fn centerTarget(size: Rect, screens: []const Screen) Point {
    const u = screens[0].usable;
    return .{ .x = u.x + @max(0, (u.width - size.width) / 2), .y = u.y + @max(0, (u.height - size.height) / 2) };
}

// Tests

const t = std.testing;

const Fake = struct {
    const Entry = struct {
        window: usize,
        frame: Rect,
        state: Read = .ready,
        /// The next accepted write lands here instead (macOS adjusted it).
        lands: ?Point = null,
        refuse: bool = false,
        min_height: f64 = 0,
    };
    entries: [8]Entry = undefined,
    len: usize = 0,
    writes: usize = 0,

    fn add(self: *Fake, window: usize, x: f64, y: f64) void {
        self.entries[self.len] = .{ .window = window, .frame = .{ .x = x, .y = y, .width = 800, .height = 600 } };
        self.len += 1;
    }

    fn get(self: *Fake, window: usize) *Entry {
        for (self.entries[0..self.len]) |*e| if (e.window == window) return e;
        unreachable;
    }

    fn at(self: *Fake, window: usize) Point {
        return origin(self.get(window).frame);
    }

    pub fn read(self: *Fake, app: usize, window: usize, frame: *Rect) Read {
        _ = app;
        const e = self.get(window);
        if (e.state == .gone or e.state == .unsupported) return e.state;
        frame.* = e.frame;
        return e.state;
    }

    pub fn resize(self: *Fake, window: usize, width: f64, height: f64) bool {
        self.writes += 1;
        const e = self.get(window);
        if (e.refuse or e.state == .gone or e.state == .unsupported) return false;
        e.frame.width = width;
        e.frame.height = @max(height, e.min_height);
        return true;
    }

    pub fn place(self: *Fake, window: usize, x: f64, y: f64) bool {
        self.writes += 1;
        const e = self.get(window);
        if (e.refuse or e.state == .gone or e.state == .unsupported) return false;
        const p = e.lands orelse Point{ .x = x, .y = y };
        e.lands = null;
        e.frame.x = p.x;
        e.frame.y = p.y;
        return true;
    }
};

fn screen(x: f64, y: f64, w: f64, h: f64, menu: f64) Screen {
    return .{ .frame = .{ .x = x, .y = y, .width = w, .height = h }, .usable = .{ .x = x, .y = y + menu, .width = w, .height = h - menu } };
}

const one = [_]Screen{screen(0, 0, 1920, 1080, 25)};
const corner = Point{ .x = 1919, .y = 1079 };

/// Membership itself, unlike `home`, which reports unowned rows as current.
fn desk(ws: *const Workspaces, window: usize) u8 {
    return ws.windows.items[ws.find(window).?].desktop;
}

fn expectAt(fake: *Fake, window: usize, x: f64, y: f64) !void {
    const p = fake.at(window);
    try t.expectApproxEqAbs(x, p.x, 0.001);
    try t.expectApproxEqAbs(y, p.y, 0.001);
}

const browser = 100;
const editor = 200;
const wa = 1;
const wb = 2;
const wc = 3;
const wd = 4;

/// A/B: two windows of one browser instance; C: another app. All on 1.
fn setup(ws: *Workspaces, fake: *Fake) !void {
    fake.add(wa, 100, 100);
    fake.add(wb, 200, 150);
    fake.add(wc, 300, 200);
    fake.add(wd, 400, 250);
    try t.expect(try ws.observe(browser, wa, false, false));
    try t.expect(try ws.observe(browser, wb, false, false));
    try t.expect(try ws.observe(editor, wc, false, false));
}

const bottom_bar = Bar{ .edge = .bottom, .usable = one[0].usable, .strip = .{ .x = 660, .y = 1016, .width = 600, .height = 64 } };
const left_bar = Bar{ .edge = .left, .usable = one[0].usable, .strip = .{ .x = 0, .y = 250, .width = 48, .height = 600 } };

test "persistent strip uses real depth at each edge, releases old space and restores on auto-hide" {
    var ws: Workspaces = .{ .allocator = t.allocator };
    defer ws.deinit();
    var fake: Fake = .{};
    fake.add(wa, 0, 25);
    const entry = fake.get(wa);
    const full = one[0].usable;
    entry.frame = full;
    _ = try ws.observe(browser, wa, false, false);
    ws.fitWindow(wa, full, &fake);
    try t.expectEqual(0, fake.writes);
    ws.setBar(bottom_bar, &fake);
    try t.expectEqual(Rect{ .x = 0, .y = 25, .width = 1920, .height = 991 }, entry.frame);
    var top = bottom_bar;
    top.edge = .top;
    top.strip.y = 25;
    ws.setBar(top, &fake);
    try t.expectEqual(Rect{ .x = 0, .y = 89, .width = 1920, .height = 991 }, entry.frame);
    ws.setBar(left_bar, &fake);
    try t.expectEqual(Rect{ .x = 48, .y = 25, .width = 1872, .height = 1055 }, entry.frame);
    var right = left_bar;
    right.edge = .right;
    right.strip.x = 1872;
    ws.setBar(right, &fake);
    try t.expectEqual(Rect{ .x = 0, .y = 25, .width = 1872, .height = 1055 }, entry.frame);
    ws.setBar(null, &fake);
    try t.expectEqual(full, entry.frame);
    const writes = fake.writes;
    ws.fitWindow(wa, full, &fake);
    try t.expectEqual(writes, fake.writes);
}

test "pinning a hidden side bar then moving it to Bottom refits existing windows and later maximizes" {
    var ws: Workspaces = .{ .allocator = t.allocator };
    defer ws.deinit();
    var fake: Fake = .{};
    fake.add(wa, 0, 25);
    fake.add(wb, 700, 480);
    const big = fake.get(wa);
    big.frame = one[0].usable;
    _ = try ws.observe(browser, wa, false, false);
    _ = try ws.observe(editor, wb, false, false);
    ws.fitWindow(wa, big.frame, &fake);
    try t.expectEqual(0, fake.writes);

    var right = left_bar;
    right.edge = .right;
    right.strip.x = 1872;
    ws.setBar(right, &fake);
    try t.expectEqual(1872, big.frame.width);
    ws.setBar(bottom_bar, &fake);
    const fitted = Rect{ .x = 0, .y = 25, .width = 1920, .height = 991 };
    try t.expectEqual(fitted, big.frame);
    try expectAt(&fake, wb, 700, 416);

    // An app's zoom replaces its old, shifted frame with the whole usable screen.
    const small = fake.get(wb);
    small.frame = one[0].usable;
    ws.fitWindow(wb, small.frame, &fake);
    try t.expectEqual(fitted, small.frame);
    const writes = fake.writes;
    ws.fitWindow(wb, small.frame, &fake);
    try t.expectEqual(writes, fake.writes);
    ws.setBar(null, &fake);
    try t.expectEqual(one[0].usable, small.frame);
    try t.expectEqual(one[0].usable, big.frame);
}

test "small windows slide; manual edits supersede fitting, other displays and strip neighbours stay put" {
    var ws: Workspaces = .{ .allocator = t.allocator };
    defer ws.deinit();
    var fake: Fake = .{};
    ws.setBar(bottom_bar, &fake);
    fake.add(wa, 700, 480);
    _ = try ws.observe(browser, wa, false, false);
    const entry = fake.get(wa);
    ws.fitWindow(wa, entry.frame, &fake);
    try t.expectEqual(Rect{ .x = 700, .y = 416, .width = 800, .height = 600 }, entry.frame);
    entry.frame.y = 150;
    ws.setBar(null, &fake);
    try expectAt(&fake, wa, 700, 150);
    entry.frame = .{ .x = 0, .y = 480, .width = 660, .height = 600 };
    ws.setBar(bottom_bar, &fake);
    try expectAt(&fake, wa, 0, 480);
    entry.frame = .{ .x = -700, .y = 300, .width = 800, .height = 600 };
    ws.setBar(left_bar, &fake);
    try expectAt(&fake, wa, -700, 300);
    try t.expectEqual(1, fake.writes);
}

test "a new user resize becomes the baseline as the strip shrinks or moves away" {
    var ws: Workspaces = .{ .allocator = t.allocator };
    defer ws.deinit();
    var fake: Fake = .{};
    fake.add(wa, 700, 480);
    const entry = fake.get(wa);
    _ = try ws.observe(browser, wa, false, false);
    ws.setBar(bottom_bar, &fake);
    const user = Rect{ .x = 500, .y = 30, .width = 280, .height = 1050 };
    entry.frame = user;
    ws.fitWindow(wa, user, &fake);
    try t.expectEqual(Rect{ .x = 500, .y = 25, .width = 280, .height = 991 }, entry.frame);
    var smaller = bottom_bar;
    smaller.strip.y = 1036;
    smaller.strip.height = 44;
    ws.setBar(smaller, &fake);
    try t.expectEqual(1011, entry.frame.height);
    smaller.strip.x = 800;
    smaller.strip.width = 320;
    ws.setBar(smaller, &fake);
    try t.expectEqual(user, entry.frame);
}

test "fitting skips unavailable windows and accepts application constraints without a resize loop" {
    var ws: Workspaces = .{ .allocator = t.allocator };
    defer ws.deinit();
    var fake: Fake = .{};
    try setup(&ws, &fake);
    for ([_]usize{ wa, wb, wc }) |w| fake.get(w).frame = one[0].usable;
    fake.get(wa).state = .unavailable;
    fake.get(wb).state = .unsupported;
    fake.get(wc).min_height = 1000;
    ws.setBar(bottom_bar, &fake);
    try t.expectEqual(one[0].usable, fake.get(wa).frame);
    try t.expectEqual(one[0].usable, fake.get(wb).frame);
    try t.expectEqual(1000, fake.get(wc).frame.height);
    ws.fitWindow(wc, fake.get(wc).frame, &fake);
    try t.expectEqual(1, fake.writes);
    fake.get(wa).state = .ready;
    ws.fitWindow(wa, fake.get(wa).frame, &fake);
    try t.expectEqual(991, fake.get(wa).frame.height);
    ws.setBar(null, &fake);
    try t.expectEqual(one[0].usable, fake.get(wc).frame);
}

test "a parked window picks up persistent mode and releases it only after returning" {
    var ws: Workspaces = .{ .allocator = t.allocator };
    defer ws.deinit();
    var fake: Fake = .{};
    fake.add(wa, 0, 25);
    const entry = fake.get(wa);
    entry.frame = one[0].usable;
    _ = try ws.observe(browser, wa, false, false);
    try t.expectEqual(Result.ok, ws.change(2, wa, &one, &fake));
    ws.setBar(left_bar, &fake);
    ws.fitWindow(wa, entry.frame, &fake);
    try expectAt(&fake, wa, corner.x, corner.y);
    try t.expectEqual(Result.ok, ws.change(2, 0, &one, &fake));
    try expectAt(&fake, wa, 48, 25);
    try t.expectEqual(1872, entry.frame.width);
    try t.expectEqual(Result.ok, ws.change(1, 0, &one, &fake));
    ws.setBar(null, &fake);
    try expectAt(&fake, wa, corner.x, corner.y);
    try t.expectEqual(Result.ok, ws.change(2, 0, &one, &fake));
    try t.expectEqual(one[0].usable, entry.frame);
}

test "sending one window stays on the source; switching restores only that window; new windows join the active desktop" {
    var ws: Workspaces = .{ .allocator = t.allocator };
    defer ws.deinit();
    var fake: Fake = .{};
    try setup(&ws, &fake);
    ws.focus(wb);
    ws.focus(wc);
    ws.focus(wa);
    try t.expectEqual(Result.ok, ws.change(9, wa, &one, &fake));
    try t.expectEqual(1, ws.current);
    try expectAt(&fake, wa, corner.x, corner.y);
    try expectAt(&fake, wb, 200, 150);
    try expectAt(&fake, wc, 300, 200);
    try t.expectEqual(9, ws.home(wa));
    try t.expectEqual(1, ws.home(wb));
    try t.expectEqual(Choice{ .app = editor, .window = wc, .desktop = 1 }, ws.choose(0));

    try t.expectEqual(Result.ok, ws.change(9, 0, &one, &fake));
    try t.expectEqual(9, ws.current);
    try expectAt(&fake, wa, 100, 100);
    try expectAt(&fake, wb, corner.x, corner.y);
    try expectAt(&fake, wc, corner.x, corner.y);
    try t.expectEqual(Choice{ .app = browser, .window = wa, .desktop = 9 }, ws.choose(0));
    try t.expectEqual(Choice{ .app = editor, .window = wc, .desktop = 1 }, ws.choose(editor));

    try t.expect(try ws.observe(editor, wd, false, false));
    try t.expectEqual(9, ws.home(wd));
    try t.expectEqual(Result.ok, ws.change(1, 0, &one, &fake));
    try expectAt(&fake, wb, 200, 150);
    try expectAt(&fake, wc, 300, 200);
    try expectAt(&fake, wa, corner.x, corner.y);
    try expectAt(&fake, wd, corner.x, corner.y);
}

test "empty desktops, invalid requests, same-desktop no-ops and gather" {
    var ws: Workspaces = .{ .allocator = t.allocator };
    defer ws.deinit();
    var fake: Fake = .{};
    try setup(&ws, &fake);
    try t.expectEqual(Result.ok, ws.change(2, 0, &one, &fake));
    try t.expectEqual(Choice{}, ws.choose(0));
    const writes = fake.writes;
    try t.expectEqual(Result.refused, ws.change(10, 0, &one, &fake));
    try t.expectEqual(Result.refused, ws.change(0, wa, &one, &fake));
    try t.expectEqual(Result.refused, ws.change(1, 0, &.{}, &fake));
    try t.expectEqual(Result.refused, ws.change(3, 999, &one, &fake)); // stale send
    try t.expectEqual(Result.refused, ws.change(3, wa, &one, &fake)); // parked, not active
    try t.expectEqual(Result.ok, ws.change(2, 0, &one, &fake));
    try t.expectEqual(writes, fake.writes);
    try t.expectEqual(Result.ok, ws.change(0, 0, &one, &fake));
    try t.expectEqual(1, ws.current);
    try expectAt(&fake, wa, 100, 100);
    try expectAt(&fake, wb, 200, 150);
    try expectAt(&fake, wc, 300, 200);
    for ([_]usize{ wa, wb, wc }) |w| try t.expectEqual(1, desk(&ws, w));
}

test "duplicate observations, user minimize and hide, and owned windows hidden later" {
    var ws: Workspaces = .{ .allocator = t.allocator };
    defer ws.deinit();
    var fake: Fake = .{};
    try setup(&ws, &fake);
    try t.expectEqual(Result.ok, ws.change(9, wa, &one, &fake));
    try t.expect(try ws.observe(browser, wa, false, false));
    try t.expectEqual(9, ws.home(wa)); // membership and saved origin survive

    _ = try ws.observe(editor, wc, false, true); // user minimizes C on 1
    fake.get(wc).state = .unavailable;
    try t.expectEqual(Result.ok, ws.change(9, 0, &one, &fake));
    try expectAt(&fake, wa, 100, 100);
    try expectAt(&fake, wc, 300, 200); // never parked
    try t.expectEqual(1, desk(&ws, wc));
    _ = try ws.observe(editor, wc, false, false);
    fake.get(wc).state = .ready;
    try t.expectEqual(9, desk(&ws, wc)); // returns where the user is

    _ = try ws.observe(browser, wa, true, false); // browser hidden on 9
    _ = try ws.observe(browser, wb, true, false); // B is parked on 1
    fake.get(wa).state = .unavailable;
    fake.get(wb).state = .unavailable;
    try t.expectEqual(Result.ok, ws.change(1, 0, &one, &fake));
    try expectAt(&fake, wb, 200, 150); // restored without unhiding
    try expectAt(&fake, wa, 100, 100); // hidden: not parked
    try t.expect(ws.windows.items[ws.find(wb).?].hidden);
    try t.expectEqual(9, desk(&ws, wa));
    _ = try ws.observe(browser, wa, false, false);
    try t.expectEqual(1, desk(&ws, wa));
    // The explicitly selected hidden app is still a candidate on its desktop.
    try t.expectEqual(browser, ws.choose(browser).app);
}

test "an externally moved parked window is adopted, not overwritten" {
    var ws: Workspaces = .{ .allocator = t.allocator };
    defer ws.deinit();
    var fake: Fake = .{};
    try setup(&ws, &fake);
    try t.expectEqual(Result.ok, ws.change(9, wa, &one, &fake));
    fake.get(wa).frame.x = 640;
    fake.get(wa).frame.y = 480;
    try t.expectEqual(Result.ok, ws.change(9, 0, &one, &fake));
    try expectAt(&fake, wa, 640, 480);
    try t.expectEqual(null, ws.windows.items[ws.find(wa).?].original);
    // A user-positioned sliver window is never parked or claimed.
    fake.get(wd).frame.x = corner.x;
    fake.get(wd).frame.y = corner.y - 10;
    _ = try ws.observe(editor, wd, false, false);
    const writes = fake.writes;
    try t.expectEqual(Result.ok, ws.change(1, 0, &one, &fake));
    try t.expectEqual(writes + 3, fake.writes); // restore B, C; park A, not D
    try expectAt(&fake, wd, corner.x, corner.y - 10);
    try t.expectEqual(null, ws.windows.items[ws.find(wd).?].original);
}

test "unconfirmed park undoes displacement, gathers on 1 and blocks until gather succeeds" {
    var ws: Workspaces = .{ .allocator = t.allocator };
    defer ws.deinit();
    var fake: Fake = .{};
    try setup(&ws, &fake);
    try t.expectEqual(Result.ok, ws.change(9, wa, &one, &fake));
    fake.get(wc).lands = .{ .x = 1500, .y = 700 }; // macOS pulled it back on screen
    try t.expectEqual(Result.incomplete, ws.change(2, 0, &one, &fake));
    try t.expectEqual(1, ws.current);
    fake.get(wc).lands = null;
    try expectAt(&fake, wa, 100, 100);
    try expectAt(&fake, wb, 200, 150);
    try expectAt(&fake, wc, 300, 200);
    for ([_]usize{ wa, wb, wc }) |w| try t.expectEqual(1, desk(&ws, w));
    const writes = fake.writes;
    try t.expectEqual(Result.incomplete, ws.change(2, 0, &one, &fake));
    try t.expectEqual(Result.incomplete, ws.change(2, wb, &one, &fake));
    try t.expectEqual(writes, fake.writes);
    try t.expectEqual(Result.ok, ws.change(0, 0, &one, &fake));
    try t.expectEqual(Result.ok, ws.change(2, 0, &one, &fake));
}

test "failed restore keeps the origin through read timeouts until a gather succeeds" {
    var ws: Workspaces = .{ .allocator = t.allocator };
    defer ws.deinit();
    var fake: Fake = .{};
    try setup(&ws, &fake);
    try t.expectEqual(Result.ok, ws.change(9, wa, &one, &fake));
    fake.get(wa).state = .unsupported; // AX timeout
    try t.expectEqual(Result.incomplete, ws.change(9, 0, &one, &fake));
    try t.expectEqual(1, ws.current);
    try t.expectEqual(Result.incomplete, ws.change(0, 0, &one, &fake));
    try t.expectEqual(Result.incomplete, ws.change(0, 0, &one, &fake));
    fake.get(wa).state = .ready;
    fake.get(wa).refuse = true;
    try t.expectEqual(Result.incomplete, ws.change(0, 0, &one, &fake));
    fake.get(wa).refuse = false;
    try t.expectEqual(Result.ok, ws.change(0, 0, &one, &fake));
    try expectAt(&fake, wa, 100, 100);
    try t.expect(!ws.blocked);
}

test "refused or unsupported sends keep membership and leave the window untouched" {
    var ws: Workspaces = .{ .allocator = t.allocator };
    defer ws.deinit();
    var fake: Fake = .{};
    try setup(&ws, &fake);
    fake.get(wa).state = .unsupported;
    try t.expectEqual(Result.refused, ws.change(5, wa, &one, &fake));
    try t.expectEqual(1, ws.home(wa));
    try t.expectEqual(0, fake.writes);
    _ = try ws.observe(browser, wb, false, true);
    try t.expectEqual(Result.refused, ws.change(5, wb, &one, &fake));
    // An unsupported window stays visible across a switch; focusing it there
    // must not bounce desktops.
    try t.expectEqual(Result.ok, ws.change(5, 0, &one, &fake));
    try expectAt(&fake, wa, 100, 100);
    try t.expectEqual(1, desk(&ws, wa));
    ws.focus(wa);
    try t.expectEqual(5, desk(&ws, wa));
}

test "closed windows vanish, tokens may be reused, and a gone window is swept after a transition" {
    var ws: Workspaces = .{ .allocator = t.allocator };
    defer ws.deinit();
    var fake: Fake = .{};
    try setup(&ws, &fake);
    try t.expectEqual(Result.ok, ws.change(9, wa, &one, &fake));
    ws.forget(wa);
    try t.expectEqual(0, ws.home(wa));
    fake.get(wa).frame = .{ .x = 50, .y = 60, .width = 300, .height = 200 };
    _ = try ws.observe(editor, wa, false, false); // recycled address, new window
    try t.expectEqual(1, desk(&ws, wa));
    try t.expectEqual(null, ws.windows.items[ws.find(wa).?].original);
    try t.expectEqual(Result.ok, ws.change(9, 0, &one, &fake));
    try expectAt(&fake, wa, corner.x, corner.y);
    fake.get(wb).state = .gone;
    try t.expectEqual(Result.ok, ws.change(1, 0, &one, &fake));
    try t.expectEqual(0, ws.home(wb));
    try t.expectEqual(2, ws.windows.items.len);
}

test "choice follows focus, ties take the first row, minimized windows are skipped and exited instances drop out" {
    var ws: Workspaces = .{ .allocator = t.allocator };
    defer ws.deinit();
    var fake: Fake = .{};
    try setup(&ws, &fake);
    try t.expectEqual(Choice{ .app = browser, .window = wa, .desktop = 1 }, ws.choose(0));
    try t.expectEqual(Choice{ .app = browser, .window = wa, .desktop = 1 }, ws.choose(browser));
    ws.focus(wb);
    try t.expectEqual(wb, ws.choose(browser).window);
    _ = try ws.observe(browser, wb, false, true);
    try t.expectEqual(wa, ws.choose(browser).window);
    try t.expectEqual(wa, ws.choose(0).window);
    // Elsewhere: most recently focused unminimized window of that instance.
    _ = try ws.observe(browser, wb, false, false);
    try t.expectEqual(Result.ok, ws.change(4, wb, &one, &fake));
    try t.expectEqual(Result.ok, ws.change(3, 0, &one, &fake));
    try t.expectEqual(Choice{ .app = browser, .window = wb, .desktop = 4 }, ws.choose(browser));
    const second = 101; // another instance of the browser, preferred after the first exits
    fake.add(5, 10, 10);
    _ = try ws.observe(second, 5, false, false);
    ws.forget(wa);
    ws.forget(wb);
    try t.expectEqual(Choice{}, ws.choose(browser));
    try t.expectEqual(Choice{ .app = second, .window = 5, .desktop = 3 }, ws.choose(second));
    try t.expectEqual(Choice{}, ws.choose(999));
}

test "parking avoids neighbouring displays; unreachable origins clamp to the primary usable frame" {
    var ws: Workspaces = .{ .allocator = t.allocator };
    defer ws.deinit();
    var fake: Fake = .{};
    // Left display at a negative origin, another stacked above the primary.
    const three = [_]Screen{ screen(0, 0, 1920, 1080, 25), screen(-1440, 100, 1440, 900, 0), screen(0, -1080, 1920, 1080, 0) };
    try t.expectEqual(corner, parkPoint(&three));
    const right = [_]Screen{ three[0], screen(1920, -200, 2560, 1440, 0) };
    try t.expectEqual(Point{ .x = 4479, .y = 1239 }, parkPoint(&right));
    const size: Rect = .{ .x = 0, .y = 0, .width = 800, .height = 600 };
    var probe = size;
    probe.x = corner.x;
    probe.y = 1079 - 40;
    try t.expect(isSliver(probe, &one));
    probe.y = 1079 - 70;
    try t.expect(!isSliver(probe, &one));
    probe.y = corner.y;
    probe.x = 1916;
    try t.expect(!isSliver(probe, &one));
    // A display below reaching under the sliver shows only a thin strip.
    const below = [_]Screen{ three[0], screen(1000, 1080, 919.5, 800, 0) };
    try t.expectEqual(corner, parkPoint(&below));
    probe.x = corner.x;
    try t.expect(isSliver(probe, &below));

    fake.add(wa, -1000, 300);
    fake.add(wb, 100, -900);
    _ = try ws.observe(browser, wa, false, false);
    _ = try ws.observe(browser, wb, false, false);
    try t.expectEqual(Result.ok, ws.change(2, 0, &three, &fake));
    try expectAt(&fake, wa, corner.x, corner.y);
    try expectAt(&fake, wb, corner.x, corner.y);
    try t.expectEqual(Result.ok, ws.change(1, 0, &three, &fake));
    try expectAt(&fake, wa, -1000, 300);
    try expectAt(&fake, wb, 100, -900);
    try t.expectEqual(Result.ok, ws.change(2, 0, &three, &fake));
    // Both side displays disconnect while parked; the primary is all that remains.
    try t.expectEqual(Result.ok, ws.change(1, 0, &one, &fake));
    try expectAt(&fake, wa, 0, 300);
    try expectAt(&fake, wb, 100, 25);
    try t.expectEqual(Point{ .x = 1120, .y = 1052 }, restoreTarget(.{ .x = 5000, .y = 5000 }, size, &one));
}

test "restoring one app and explicit corner recovery" {
    var ws: Workspaces = .{ .allocator = t.allocator };
    defer ws.deinit();
    var fake: Fake = .{};
    try setup(&ws, &fake);
    try t.expectEqual(Result.ok, ws.change(9, 0, &one, &fake));
    try t.expectEqual(Result.ok, ws.restoreApp(browser, &one, &fake));
    try expectAt(&fake, wa, 100, 100);
    try expectAt(&fake, wb, 200, 150);
    try expectAt(&fake, wc, corner.x, corner.y);
    try t.expectEqual(9, desk(&ws, wa));
    try t.expectEqual(1, ws.home(wc));

    // A window stranded by a killed previous session is unowned here.
    fake.get(wd).frame.x = corner.x;
    fake.get(wd).frame.y = corner.y;
    _ = try ws.observe(editor, wd, false, false);
    try t.expectEqual(Result.ok, ws.recover(&one, &fake));
    try t.expectEqual(1, ws.current);
    try expectAt(&fake, wc, 300, 200);
    try expectAt(&fake, wd, 560, 252.5);
    try expectAt(&fake, wa, 100, 100);
}

test "repeated switching and selection do not allocate; failed insertion keeps existing rows; deinit allows reuse" {
    var failing = t.FailingAllocator.init(t.allocator, .{});
    var ws: Workspaces = .{ .allocator = failing.allocator() };
    defer ws.deinit();
    var fake: Fake = .{};
    try setup(&ws, &fake);
    try t.expectEqual(Result.ok, ws.change(9, wa, &one, &fake));
    try t.expectEqual(Result.ok, ws.change(9, 0, &one, &fake));
    try t.expectEqual(Result.ok, ws.change(1, 0, &one, &fake));
    const allocations = failing.allocations;
    const resizes = failing.resize_index;
    for (0..50) |_| {
        try t.expectEqual(Result.ok, ws.change(9, 0, &one, &fake));
        ws.focus(wa);
        _ = ws.choose(0);
        _ = ws.choose(browser);
        try t.expectEqual(Result.ok, ws.change(1, 0, &one, &fake));
    }
    try t.expectEqual(Result.ok, ws.change(0, 0, &one, &fake));
    try t.expectEqual(allocations, failing.allocations);
    try t.expectEqual(resizes, failing.resize_index);

    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    var token: usize = 1000;
    while (ws.observe(editor, token, false, false)) |_| token += 1 else |err| try t.expectEqual(error.OutOfMemory, err);
    try t.expectEqual(0, ws.home(token));
    try t.expectEqual(token - 1000 + 3, ws.windows.items.len);
    try t.expectEqual(1, ws.home(wa));
    try t.expectEqual(1, ws.home(wc));

    ws.deinit();
    try t.expectEqual(0, ws.windows.items.len);
    try t.expectEqual(1, ws.current);
    try t.expect(!ws.blocked);
    failing.fail_index = std.math.maxInt(usize);
    failing.resize_fail_index = std.math.maxInt(usize);
    try t.expect(try ws.observe(browser, wa, false, false));
}
