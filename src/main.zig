const std = @import("std");
const Model = @import("Model.zig");
const Store = @import("Store.zig");

comptime {
    _ = @import("Strip.zig");
    _ = @import("desktop_bridge.zig");
}

extern fn dock_run() void;
extern fn dock_ui_reload() void;
extern fn dock_switch_present(list_changed: bool) void;
extern fn dock_activate_token(instance: usize) void;
extern "c" fn getpid() c_int;

var model: Model = .{ .allocator = std.heap.c_allocator };
var store: Store = undefined;

pub fn main(init: std.process.Init) !void {
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const data_dir = init.environ_map.get("ZIG_DOCK_DATA_DIR") orelse try std.fmt.bufPrint(&path_buf, "{s}/Library/Application Support/ZigDock", .{
        init.environ_map.get("HOME") orelse return error.MissingHome,
    });
    if (!std.fs.path.isAbsolute(data_dir)) return error.DataDirectoryMustBeAbsolute;
    const dir = try std.Io.Dir.cwd().createDirPathOpen(init.io, data_dir, .{ .permissions = .fromMode(0o700) });
    defer dir.close(init.io);
    // A terminal preview and a login item cannot race to overwrite each other's pins.
    const lock = dir.createFile(init.io, "session.lock", .{
        .truncate = false,
        .lock = .exclusive,
        .lock_nonblocking = true,
        .permissions = .fromMode(0o600),
    }) catch |err| {
        std.log.err("locking {s}/session.lock: {s} (close any other ZigDock using this directory)", .{ data_dir, @errorName(err) });
        return err;
    };
    defer lock.close(init.io);
    store = .{ .dir = dir, .io = init.io };
    defer model.deinit();
    try clearKeyStatus();
    defer clearKeyStatus() catch {};
    store.load(&model) catch |err| {
        std.log.err("cannot load {s}/pins.json: {s}; existing pins left untouched", .{ data_dir, @errorName(err) });
        return err;
    };
    dock_run();
}

export fn dock_count() usize {
    return model.apps.items.len;
}

export fn dock_pinned_count() usize {
    return model.pinned;
}

export fn dock_path_at(index: usize) [*:0]const u8 {
    return model.apps.items[index].path.ptr;
}

export fn dock_running_at(index: usize) bool {
    return model.apps.items[index].instances != 0;
}

export fn dock_pin(path: [*:0]const u8, gap: usize) bool {
    const changed = model.pin(std.mem.span(path), gap, store) catch |err| {
        std.log.err("could not save pin: {s}", .{@errorName(err)});
        return false;
    };
    if (changed) dock_ui_reload();
    return true;
}

export fn dock_unpin(path: [*:0]const u8) bool {
    const changed = model.unpin(std.mem.span(path), store) catch |err| {
        std.log.err("could not save removal: {s}", .{@errorName(err)});
        return false;
    };
    if (changed) dock_ui_reload();
    return changed;
}

// An unreadable position never blocks startup or touches pins; the file stays
// as found until the user picks an edge.
export fn dock_position_load() Store.Edge {
    return store.loadEdge() catch |err| {
        std.log.err("ignoring {s}: {s}; using bottom", .{ Store.position_filename, @errorName(err) });
        return .bottom;
    };
}

export fn dock_position_save(edge: c_uint) bool {
    store.saveEdge(std.enums.fromInt(Store.Edge, edge) orelse return false) catch |err| {
        std.log.err("could not save position: {s}", .{@errorName(err)});
        return false;
    };
    return true;
}

// Same policy as the position: anything but a readable "off" means auto-hide,
// and the file stays as found until the user changes the mode.
export fn dock_autohide_load() bool {
    return store.loadAutoHide() catch |err| {
        std.log.err("ignoring {s}: {s}; hiding the bar automatically", .{ Store.autohide_filename, @errorName(err) });
        return true;
    };
}

export fn dock_autohide_save(enabled: bool) bool {
    store.saveAutoHide(enabled) catch |err| {
        std.log.err("could not save auto-hide setting: {s}", .{@errorName(err)});
        return false;
    };
    return true;
}

export fn dock_workspaces_load() bool {
    return store.loadWorkspaces() catch |err| {
        std.log.err("ignoring {s}: {s}; workspaces disabled", .{ Store.workspaces_filename, @errorName(err) });
        return false;
    };
}

export fn dock_workspaces_save(enabled: bool) bool {
    store.saveWorkspaces(enabled) catch |err| {
        std.log.err("could not save workspace setting: {s}", .{@errorName(err)});
        return false;
    };
    return true;
}

export fn dock_preferred_token(path: [*:0]const u8) usize {
    return model.preferredInstance(std.mem.span(path)) orelse 0;
}

export fn dock_process_up(token: usize, path: [*:0]const u8) void {
    const changed = model.processUp(token, std.mem.span(path)) catch |err| {
        std.log.err("could not track running app {s}: {s}", .{ path, @errorName(err) });
        return;
    };
    if (changed) dock_ui_reload();
}

export fn dock_process_down(token: usize) void {
    const choices = model.switcher.session.items.len;
    if (model.processDown(token)) dock_ui_reload();
    if (choices != model.switcher.session.items.len) dock_switch_present(true);
}

export fn dock_process_activated(token: usize) void {
    model.activated(token);
}

export fn dock_switch_count() usize {
    return model.switcher.session.items.len;
}

export fn dock_switch_index() usize {
    return model.switcher.selected;
}

export fn dock_switch_path_at(index: usize) [*:0]const u8 {
    return model.switcher.session.items[index].ptr;
}

export fn dock_switch_step(reverse: bool, frontmost: usize) bool {
    const opening = dock_switch_count() == 0;
    const handled = model.stepSwitch(reverse, frontmost) catch |err| {
        std.log.err("cannot open app switcher: {s}", .{@errorName(err)});
        return false;
    };
    if (handled) dock_switch_present(opening);
    return handled;
}

export fn dock_switch_select(index: usize) void {
    if (model.switcher.select(index)) dock_switch_present(false);
}

export fn dock_switch_end(commit: bool) void {
    if (dock_switch_count() == 0) return;
    const target = model.finishSwitch(commit);
    dock_switch_present(true);
    if (target) |instance| dock_activate_token(instance);
}

// Only the process holding session.lock publishes this marker. The control
// script matches it to the *current launchd PID*, never just its existence.
const status_file = "switcher.status";

fn clearKeyStatus() !void {
    store.dir.deleteFile(store.io, status_file) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

fn writeKeyStatus(ready: bool) !void {
    if (!ready) try clearKeyStatus();
    var file = try store.dir.createFileAtomic(store.io, status_file, .{ .replace = true, .permissions = .fromMode(0o600) });
    defer file.deinit(store.io);
    var buffer: [48]u8 = undefined;
    const text = try std.fmt.bufPrint(&buffer, "{d} {s}\n", .{ getpid(), if (ready) "ready" else "unavailable" });
    try file.file.writeStreamingAll(store.io, text);
    try file.replace(store.io);
}

export fn dock_keys_status(ready: bool) void {
    writeKeyStatus(ready) catch |err| std.log.err("cannot publish switcher status: {s}", .{@errorName(err)});
}
