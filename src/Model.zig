const std = @import("std");
const Model = @This();
const Allocator = std.mem.Allocator;
const Switcher = @import("Switcher.zig");

pub const App = struct {
    path: [:0]const u8,
    instances: usize = 0,
    preferred: usize = 0, // most recently activated live instance, or zero when stopped
};

allocator: Allocator,
// Unique bundle paths. [0..pinned] is durable user order; the suffix contains
// only running applications. Reordering moves records, never their path bytes.
apps: std.ArrayList(App) = .empty,
pinned: usize = 0,
// Each live workspace instance borrows the path owned by its App.
processes: std.AutoHashMapUnmanaged(usize, [:0]const u8) = .empty,
switcher: Switcher = .{},

pub fn deinit(self: *Model) void {
    self.switcher.deinit(self.allocator);
    self.processes.deinit(self.allocator);
    for (self.apps.items) |app| self.allocator.free(app.path);
    self.apps.deinit(self.allocator);
}

fn indexOf(self: *const Model, path: []const u8) ?usize {
    for (self.apps.items, 0..) |app, i| {
        if (std.mem.eql(u8, app.path, path)) return i;
    }
    return null;
}

fn insert(self: *Model, i: usize, path: []const u8) !void {
    const owned = try self.allocator.dupeZ(u8, path);
    errdefer self.allocator.free(owned);
    try self.apps.insert(self.allocator, i, .{ .path = owned });
}

fn move(self: *Model, from: usize, to: usize) void {
    const a = self.apps.items;
    const entry = a[from];
    if (from < to) {
        @memmove(a[from..to], a[from + 1 .. to + 1]);
    } else if (from > to) {
        @memmove(a[to + 1 .. from + 1], a[to..from]);
    }
    a[to] = entry;
}

pub fn restorePin(self: *Model, path: []const u8) !void {
    if (self.indexOf(path) != null) return;
    try self.insert(self.pinned, path);
    self.pinned += 1;
}

/// Mutations become observable only after the new pin list is on disk. A
/// failed write restores the previous partition and order without allocating.
pub fn pin(self: *Model, path: []const u8, before: usize, store: anytype) !bool {
    const gap = @min(before, self.pinned);
    if (self.indexOf(path)) |from| {
        const was_pinned = from < self.pinned;
        const to = gap - @intFromBool(was_pinned and from < gap);
        if (was_pinned and from == to) return false;
        self.move(from, to);
        if (!was_pinned) self.pinned += 1;
        errdefer {
            if (!was_pinned) self.pinned -= 1;
            self.move(to, from);
        }
        try store.save(self.apps.items[0..self.pinned]);
    } else {
        try self.insert(gap, path);
        self.pinned += 1;
        errdefer {
            self.pinned -= 1;
            self.allocator.free(self.apps.orderedRemove(gap).path);
        }
        try store.save(self.apps.items[0..self.pinned]);
    }
    return true;
}

pub fn unpin(self: *Model, path: []const u8, store: anytype) !bool {
    const from = self.indexOf(path) orelse return false;
    if (from >= self.pinned) return false;
    self.pinned -= 1;
    errdefer self.pinned += 1;
    if (self.apps.items[from].instances != 0) {
        // Becoming the first transient app is also correct when from == pinned.
        self.move(from, self.pinned);
        errdefer self.move(self.pinned, from);
        try store.save(self.apps.items[0..self.pinned]);
    } else {
        const entry = self.apps.orderedRemove(from);
        errdefer self.apps.insertAssumeCapacity(from, entry);
        try store.save(self.apps.items[0..self.pinned]);
        self.allocator.free(entry.path);
    }
    return true;
}

/// Returns whether the strip changed (a second instance adds no icon/dot).
pub fn processUp(self: *Model, token: usize, path: []const u8) !bool {
    const slot = try self.processes.getOrPut(self.allocator, token);
    if (slot.found_existing) return false;
    errdefer _ = self.processes.remove(token);
    const existing = self.indexOf(path);
    const i = existing orelse new: {
        const end = self.apps.items.len;
        try self.insert(end, path);
        break :new end;
    };
    const app = &self.apps.items[i];
    if (app.instances == 0) {
        self.switcher.recent.append(self.allocator, app.path) catch |err| {
            if (existing == null) self.allocator.free(self.apps.orderedRemove(i).path);
            return err;
        };
        app.preferred = token;
    }
    slot.value_ptr.* = app.path;
    app.instances += 1;
    return app.instances == 1;
}

pub fn processDown(self: *Model, token: usize) bool {
    const process = self.processes.fetchRemove(token) orelse return false;
    const i = self.indexOf(process.value).?;
    const app = &self.apps.items[i];
    app.instances -= 1;
    if (app.instances != 0) {
        if (app.preferred == token) {
            var it = self.processes.iterator();
            while (it.next()) |entry| {
                if (entry.value_ptr.ptr == app.path.ptr) {
                    app.preferred = entry.key_ptr.*;
                    break;
                }
            } else unreachable;
        }
        return false;
    }
    self.switcher.stopped(app.path);
    app.preferred = 0;
    if (i >= self.pinned) self.allocator.free(self.apps.orderedRemove(i).path);
    return true;
}

pub fn activated(self: *Model, token: usize) void {
    const path = self.processes.get(token) orelse return;
    self.apps.items[self.indexOf(path).?].preferred = token;
    self.switcher.activated(path);
}

pub fn stepSwitch(self: *Model, reverse: bool, frontmost: usize) !bool {
    return self.switcher.step(self.allocator, self.processes.get(frontmost), reverse);
}

pub fn preferredInstance(self: *const Model, path: []const u8) ?usize {
    const app = self.apps.items[self.indexOf(path) orelse return null];
    return if (app.instances == 0) null else app.preferred;
}

pub fn finishSwitch(self: *Model, commit: bool) ?usize {
    const path = self.switcher.finish() orelse return null;
    return if (commit) self.preferredInstance(path) else null;
}
