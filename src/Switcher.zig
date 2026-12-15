const std = @import("std");
const Switcher = @This();
const Allocator = std.mem.Allocator;
pub const Path = [:0]const u8;

// Both lists borrow unique path allocations from Model. Activations change
// future MRU order, never the order beneath a held Command key.
recent: std.ArrayList(Path) = .empty,
session: std.ArrayList(Path) = .empty,
selected: usize = 0,

pub fn deinit(self: *Switcher, allocator: Allocator) void {
    self.session.deinit(allocator);
    self.recent.deinit(allocator);
}

fn find(paths: []const Path, path: Path) ?usize {
    for (paths, 0..) |entry, i| if (entry.ptr == path.ptr) return i;
    return null;
}

pub fn activated(self: *Switcher, path: Path) void {
    const items = self.recent.items;
    const i = find(items, path) orelse return;
    if (i == 0) return;
    @memmove(items[1 .. i + 1], items[0..i]);
    items[0] = path;
}

/// Called before the final instance disappears and Model may free its path.
pub fn stopped(self: *Switcher, path: Path) void {
    _ = self.recent.orderedRemove(find(self.recent.items, path).?);
    const i = find(self.session.items, path) orelse return;
    _ = self.session.orderedRemove(i);
    if (i < self.selected) self.selected -= 1;
    if (self.selected >= self.session.items.len) self.selected = 0;
}

pub fn step(self: *Switcher, allocator: Allocator, front: ?Path, reverse: bool) !bool {
    if (self.session.items.len == 0) {
        if (self.recent.items.len == 0) return false;
        if (front) |path| self.activated(path);
        try self.session.appendSlice(allocator, self.recent.items);
        self.selected = if (reverse) self.session.items.len - 1 else if (front != null and self.session.items.len > 1) 1 else 0;
    } else if (reverse) {
        self.selected = if (self.selected == 0) self.session.items.len - 1 else self.selected - 1;
    } else {
        self.selected += 1;
        if (self.selected == self.session.items.len) self.selected = 0;
    }
    return true;
}

/// Select within the held session without changing MRU order or activating an app.
pub fn select(self: *Switcher, index: usize) bool {
    if (index >= self.session.items.len or index == self.selected) return false;
    self.selected = index;
    return true;
}

pub fn finish(self: *Switcher) ?Path {
    if (self.session.items.len == 0) return null;
    const path = self.session.items[self.selected];
    self.session.clearRetainingCapacity();
    self.selected = 0;
    return path;
}
