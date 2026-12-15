const std = @import("std");
const Model = @import("Model.zig");
const Store = @import("Store.zig");
const t = std.testing;

comptime {
    _ = @import("Strip.zig");
    _ = @import("Workspaces.zig");
    _ = @import("VideoGeometry.zig");
}

fn expectStrip(model: Model, pins: usize, paths: []const []const u8) !void {
    try t.expectEqual(pins, model.pinned);
    try t.expectEqual(paths.len, model.apps.items.len);
    for (paths, model.apps.items) |path, app| try t.expectEqualStrings(path, app.path);
}

test "rightward drag, pinning a running app, and multi-instance quit survive relaunch" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const store: Store = .{ .io = t.io, .dir = tmp.dir };
    var m: Model = .{ .allocator = t.allocator };
    defer m.deinit();
    const a = "/Apps/Café & \"Tea\".app";
    const b = "/Apps/B.app";
    const c = "/Apps/C.app";
    try t.expect(try m.pin(a, 0, store));
    try t.expect(try m.pin(b, 1, store));
    try t.expect(try m.processUp(12, c));
    try t.expect(!try m.processUp(12, c)); // duplicate observation of one instance
    try t.expect(!try m.processUp(34, c)); // distinct instance, same icon
    try expectStrip(m, 2, &.{ a, b, c });
    try t.expect(try m.pin(c, 1, store));
    try t.expect(try m.pin(a, 3, store));
    try expectStrip(m, 3, &.{ c, b, a });
    try t.expect(!try m.pin(a, 3, store));
    try t.expect(try m.unpin(c, store));
    try expectStrip(m, 2, &.{ b, a, c });
    try t.expect(!m.processDown(12));
    try t.expectEqual(1, m.apps.items[2].instances);
    try t.expect(m.processDown(34));
    try expectStrip(m, 2, &.{ b, a });
    try t.expect(try m.processUp(56, a));
    try t.expect(m.processDown(56));
    try t.expectEqual(0, m.apps.items[1].instances); // the pin, unlike its dot, stays

    var relaunched: Model = .{ .allocator = t.allocator };
    defer relaunched.deinit();
    try store.load(&relaunched);
    try expectStrip(relaunched, 2, &.{ b, a });
}

test "unwritable pin destination preserves both the partition and running references" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    // Atomic replacement of a directory by a regular file fails even as root.
    try tmp.dir.createDir(t.io, "pins.json", .default_dir);
    const store: Store = .{ .io = t.io, .dir = tmp.dir };
    var m: Model = .{ .allocator = t.allocator };
    defer m.deinit();
    const a = "/A.app";
    const b = "/B.app";
    const c = "/C.app";
    try m.restorePin(a);
    try m.restorePin(b);
    _ = try m.processUp(1, a);
    _ = try m.processUp(2, c);
    if (m.pin(c, 0, store)) |_| return error.LostFailedPin else |_| {}
    if (m.unpin(a, store)) |_| return error.LostRunningPin else |_| {}
    if (m.unpin(b, store)) |_| return error.LostInactivePin else |_| {}
    if (m.pin(b, 0, store)) |_| return error.LostPosition else |_| {}
    if (m.pin("/New.app", 1, store)) |_| return error.InsertedUnsavedPin else |_| {}
    try expectStrip(m, 2, &.{ a, b, c });
    try t.expect(m.processDown(2));
    try t.expect(m.processDown(1));
    try expectStrip(m, 2, &.{ a, b });
}

test "bar position defaults to bottom, survives relaunch, rejects junk, and is independent of pins" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const store: Store = .{ .io = t.io, .dir = tmp.dir };
    try t.expectEqual(Store.Edge.bottom, try store.loadEdge());
    try store.saveEdge(.left);
    try store.saveEdge(.right);
    try t.expectEqual(Store.Edge.right, try store.loadEdge());
    var m: Model = .{ .allocator = t.allocator };
    defer m.deinit();
    try store.load(&m); // a position alone creates no pins
    try expectStrip(m, 0, &.{});
    try t.expect(try m.pin("/A.app", 0, store));
    try t.expectEqual(Store.Edge.right, try store.loadEdge());
    for ([_][]const u8{ "", "Left\n", "diagonal", "top top", "bottom\n\n" }) |junk| {
        try tmp.dir.writeFile(t.io, .{ .sub_path = Store.position_filename, .data = junk });
        try t.expectError(error.InvalidSetting, store.loadEdge());
    }
    var relaunched: Model = .{ .allocator = t.allocator };
    defer relaunched.deinit();
    try store.load(&relaunched); // a bad position file leaves pins loadable
    try expectStrip(relaunched, 1, &.{"/A.app"});
}

test "unwritable position destination reports failure rather than a saved move" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(t.io, Store.position_filename, .default_dir);
    const store: Store = .{ .io = t.io, .dir = tmp.dir };
    if (store.saveEdge(.top)) |_| return error.ReportedUnsavedPosition else |_| {}
    if (store.loadEdge()) |_| return error.ReadDirectoryAsPosition else |_| {}
}

test "auto-hide defaults on, overwrites both ways, rejects junk, and is independent of pins and position" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const store: Store = .{ .io = t.io, .dir = tmp.dir };
    try t.expect(try store.loadAutoHide());
    try store.saveEdge(.left);
    var m: Model = .{ .allocator = t.allocator };
    defer m.deinit();
    try t.expect(try m.pin("/A.app", 0, store));
    try store.saveAutoHide(false);
    try t.expect(!try store.loadAutoHide());
    try store.saveAutoHide(true);
    try t.expect(try store.loadAutoHide());
    try store.saveAutoHide(false);
    try store.saveEdge(.top); // other settings leave the mode alone
    try t.expect(try m.unpin("/A.app", store));
    try t.expect(!try store.loadAutoHide());
    for ([_][]const u8{ "", "On\n", "true", "off off", "off\n\n" }) |junk| {
        try tmp.dir.writeFile(t.io, .{ .sub_path = Store.autohide_filename, .data = junk });
        try t.expectError(error.InvalidSetting, store.loadAutoHide());
    }
    try t.expectEqual(Store.Edge.top, try store.loadEdge()); // a bad mode file leaves the edge loadable
    var relaunched: Model = .{ .allocator = t.allocator };
    defer relaunched.deinit();
    try store.load(&relaunched);
    try expectStrip(relaunched, 0, &.{});
}

test "unreadable or unwritable auto-hide file reports failure and leaves neighbours intact" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(t.io, Store.autohide_filename, .default_dir);
    const store: Store = .{ .io = t.io, .dir = tmp.dir };
    try store.saveEdge(.right);
    if (store.saveAutoHide(false)) |_| return error.ReportedUnsavedMode else |_| {}
    if (store.loadAutoHide()) |_| return error.ReadDirectoryAsMode else |_| {}
    try t.expectEqual(Store.Edge.right, try store.loadEdge());
}

test "workspace control is opt-in and cannot replace other settings or pins" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const store: Store = .{ .io = t.io, .dir = tmp.dir };
    try t.expect(!try store.loadWorkspaces());
    try store.saveEdge(.top);
    try store.saveAutoHide(false);
    var m: Model = .{ .allocator = t.allocator };
    defer m.deinit();
    try t.expect(try m.pin("/Pinned.app", 0, store));
    try store.saveWorkspaces(true);
    try t.expect(try store.loadWorkspaces());
    try store.saveWorkspaces(false);
    try t.expect(!try store.loadWorkspaces());
    for ([_][]const u8{ "", "ON", "enabled", "on\noff\n" }) |junk| {
        try tmp.dir.writeFile(t.io, .{ .sub_path = Store.workspaces_filename, .data = junk });
        try t.expectError(error.InvalidSetting, store.loadWorkspaces());
    }
    try tmp.dir.deleteFile(t.io, Store.workspaces_filename);
    try tmp.dir.createDir(t.io, Store.workspaces_filename, .default_dir);
    if (store.saveWorkspaces(true)) |_| return error.ReportedUnsavedMode else |_| {}
    if (store.loadWorkspaces()) |_| return error.ReadDirectoryAsWorkspaces else |_| {}
    try t.expectEqual(Store.Edge.top, try store.loadEdge());
    try t.expect(!try store.loadAutoHide());
    var reopened: Model = .{ .allocator = t.allocator };
    defer reopened.deinit();
    try store.load(&reopened);
    try expectStrip(reopened, 1, &.{"/Pinned.app"});
}

test "launcher resolves the switcher's live preferred instance, not a pin or an exited copy" {
    var m: Model = .{ .allocator = t.allocator };
    defer m.deinit();
    const path = "/Browser.app";
    try m.restorePin(path);
    try t.expectEqual(@as(?usize, null), m.preferredInstance(path));
    _ = try m.processUp(10, path);
    _ = try m.processUp(11, path);
    m.activated(11);
    try t.expectEqual(@as(?usize, 11), m.preferredInstance(path));
    _ = m.processDown(11);
    try t.expectEqual(@as(?usize, 10), m.preferredInstance(path));
    _ = m.processDown(10);
    try t.expectEqual(@as(?usize, null), m.preferredInstance(path));
    try t.expectEqual(@as(?usize, null), m.preferredInstance("/Elsewhere/Browser.app"));
}

test "Cmd-Tab toggles recent running apps, freezes order while held, and cancels without activating" {
    var m: Model = .{ .allocator = t.allocator };
    defer m.deinit();
    try m.restorePin("/Stopped.app");
    _ = try m.processUp(1, "/First.app");
    _ = try m.processUp(2, "/Second.app");
    _ = try m.processUp(3, "/Third.app");
    m.activated(3);
    m.activated(2);
    m.activated(1);
    try t.expect(try m.stepSwitch(false, 1));
    try t.expectEqual(@as(?usize, 2), m.finishSwitch(true));
    m.activated(2);
    _ = try m.stepSwitch(false, 2);
    try t.expectEqual(@as(?usize, 1), m.finishSwitch(true));
    m.activated(1);
    _ = try m.stepSwitch(true, 1);
    try t.expectEqualStrings("/Third.app", m.switcher.session.items[m.switcher.selected]);
    _ = try m.processUp(4, "/OpenedDuringGesture.app");
    m.activated(4);
    _ = try m.stepSwitch(false, 0);
    try t.expectEqualStrings("/First.app", m.switcher.session.items[m.switcher.selected]);
    try t.expectEqual(@as(?usize, null), m.finishSwitch(false));
    _ = try m.stepSwitch(false, 0); // foreground is now an unlisted accessory
    try t.expectEqual(@as(?usize, 4), m.finishSwitch(true));
}

test "hover follows the displayed session, survives removal before the target, and becomes the keyboard starting point" {
    var m: Model = .{ .allocator = t.allocator };
    defer m.deinit();
    _ = try m.processUp(1, "/A.app");
    _ = try m.processUp(2, "/B.app");
    _ = try m.processUp(3, "/C.app");
    _ = try m.processUp(4, "/D.app");
    _ = try m.stepSwitch(false, 1); // B highlighted
    _ = m.switcher.select(2); // hover C
    _ = m.processDown(2);
    _ = m.switcher.select(3); // stale cell; must not select another app
    try t.expectEqual(@as(?usize, 3), m.finishSwitch(true));
    _ = try m.stepSwitch(false, 1);
    _ = m.switcher.select(2); // D
    _ = try m.stepSwitch(false, 0); // wraps to A from D, not from C
    try t.expectEqual(@as(?usize, 1), m.finishSwitch(true));
    _ = m.switcher.select(0); // mouse event delivered after dismissal
    try t.expectEqual(@as(?usize, null), m.finishSwitch(true));
}

test "quitting during Cmd-Tab selects only live instances, including after last-instance exit" {
    var m: Model = .{ .allocator = t.allocator };
    defer m.deinit();
    _ = try m.processUp(1, "/A.app");
    _ = try m.processUp(2, "/B.app");
    _ = try m.processUp(3, "/B.app");
    _ = try m.processUp(4, "/C.app");
    m.activated(3);
    m.activated(1);
    _ = try m.stepSwitch(false, 1);
    try t.expectEqual(3, m.switcher.session.items.len);
    try t.expect(!m.processDown(3));
    try t.expectEqual(@as(?usize, 2), m.finishSwitch(true));
    _ = try m.stepSwitch(false, 1);
    try t.expect(m.processDown(1)); // removing a preceding item must keep B selected
    try t.expectEqualStrings("/B.app", m.switcher.session.items[m.switcher.selected]);
    try t.expect(m.processDown(2));
    try t.expectEqualStrings("/C.app", m.switcher.session.items[m.switcher.selected]);
    try t.expect(m.processDown(4));
    try t.expectEqual(@as(?usize, null), m.finishSwitch(true));
    try t.expect(!try m.stepSwitch(false, 0));
}
