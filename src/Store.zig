const std = @import("std");
const Model = @import("Model.zig");
const Store = @This();

io: std.Io,
dir: std.Io.Dir,

const filename = "pins.json";
const max_bytes = 4 * 1024 * 1024;

/// Screen edge holding the bar. Order matches DockEdge in position.h.
pub const Edge = enum(c_uint) { bottom, top, left, right };
/// Settings live in their own one-word files beside pins.json, so no file can
/// corrupt or reset another.
pub const position_filename = "position";
/// "on\n" (the default) hides the bar until revealed; "off\n" keeps it shown.
pub const autohide_filename = "autohide";
pub const workspaces_filename = "workspaces";
const Toggle = enum { off, on };

pub fn load(self: Store, model: *Model) !void {
    const bytes = self.dir.readFileAlloc(self.io, filename, model.allocator, .limited(max_bytes + 1)) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer model.allocator.free(bytes);
    if (bytes.len > max_bytes) return error.PinListTooLarge;
    const pins = try std.json.parseFromSlice([]const []const u8, model.allocator, bytes, .{});
    defer pins.deinit();
    for (pins.value) |path| {
        if (!std.fs.path.isAbsolute(path) or !std.ascii.endsWithIgnoreCase(path, ".app") or
            std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidAppPath;
        // A disconnected drive or a temporarily missing app must not erase a pin.
        try model.restorePin(path);
    }
}

pub fn save(self: Store, pins: []const Model.App) !void {
    var file = try self.dir.createFileAtomic(self.io, filename, .{ .replace = true, .permissions = .fromMode(0o600) });
    defer file.deinit(self.io);
    var buffer: [2048]u8 = undefined;
    var writer = file.file.writer(self.io, &buffer);
    var json: std.json.Stringify = .{ .writer = &writer.interface };
    try json.beginArray();
    for (pins) |pin| try json.write(pin.path);
    try json.endArray();
    try writer.interface.writeByte('\n');
    if (writer.logicalPos() > max_bytes) return error.PinListTooLarge;
    try writer.flush();
    try file.file.sync(self.io);
    try file.replace(self.io);
}

/// A missing file is the default. Other failures leave the file in place for
/// the caller to report; only an explicit choice replaces it.
pub fn loadEdge(self: Store) !Edge {
    return self.loadWord(Edge, position_filename, .bottom);
}

pub fn saveEdge(self: Store, edge: Edge) !void {
    try self.saveWord(Edge, position_filename, edge);
}

/// Same contract as loadEdge; a missing file means auto-hide is on.
pub fn loadAutoHide(self: Store) !bool {
    return try self.loadWord(Toggle, autohide_filename, .on) == .on;
}

pub fn saveAutoHide(self: Store, enabled: bool) !void {
    try self.saveWord(Toggle, autohide_filename, if (enabled) .on else .off);
}

// Moving other apps' windows is opt-in. Membership and geometry are session-only.
pub fn loadWorkspaces(self: Store) !bool {
    return try self.loadWord(Toggle, workspaces_filename, .off) == .on;
}

pub fn saveWorkspaces(self: Store, enabled: bool) !void {
    try self.saveWord(Toggle, workspaces_filename, if (enabled) .on else .off);
}

/// Longest canonical file ("<longest tag>\n"); reads take one more byte to
/// detect oversized files.
fn wordMax(comptime T: type) usize {
    var longest: usize = 0;
    for (std.meta.fieldNames(T)) |name| longest = @max(longest, name.len);
    return longest + 1;
}

fn loadWord(self: Store, comptime T: type, sub_path: []const u8, default: T) !T {
    const max = comptime wordMax(T);
    var buffer: [max + 1]u8 = undefined;
    const bytes = self.dir.readFile(self.io, sub_path, &buffer) catch |err| switch (err) {
        error.FileNotFound => return default,
        else => return err,
    };
    if (bytes.len > max) return error.InvalidSetting;
    return std.meta.stringToEnum(T, std.mem.trim(u8, bytes, &std.ascii.whitespace)) orelse error.InvalidSetting;
}

fn saveWord(self: Store, comptime T: type, sub_path: []const u8, value: T) !void {
    var file = try self.dir.createFileAtomic(self.io, sub_path, .{ .replace = true, .permissions = .fromMode(0o600) });
    defer file.deinit(self.io);
    var buffer: [wordMax(T)]u8 = undefined;
    try file.file.writeStreamingAll(self.io, try std.fmt.bufPrint(&buffer, "{s}\n", .{@tagName(value)}));
    try file.file.sync(self.io);
    try file.replace(self.io);
}
