//! Geometry in points. No per-icon layout allocation. A drag adds only an
//! insertion marker: the window and the hit targets do not move under the mouse.
const std = @import("std");

pub const Geometry = extern struct {
    count: usize,
    pins: usize,
    icon: f64,
    pitch: f64,
    width: f64,
    pin_end: f64, // content coordinate; divider starts here
    edge: f64,
    scroll: f64,
    max_scroll: f64,
};

const pad = 8;
const divider: f64 = 15;
const edge_zone = 18;
const not_found = std.math.maxInt(usize);

fn f(n: usize) f64 {
    return @floatFromInt(n);
}

pub export fn dock_measure(count: usize, pins: usize, available: f64, scroll: f64) Geometry {
    const pin_slots = if (count == 0) @as(usize, 3) else @max(1, pins);
    const slots = pin_slots + count - pins;
    const separator: f64 = if (count > pins) divider else 0;
    const avail = @max(1, available);
    const icon = std.math.clamp(@floor((avail - 2 * pad - separator) / f(slots)) - 10, 28, 48);
    const pitch = icon + 10;
    const full = 2 * pad + f(slots) * pitch + separator;
    const width = @min(avail, full);
    const edge: f64 = if (full > width) @min(edge_zone, width / 4) else 0;
    const max_scroll = full - width + 2 * edge;
    return .{ .count = count, .pins = pins, .icon = icon, .pitch = pitch, .width = width, .pin_end = pad + f(pin_slots) * pitch, .edge = edge, .scroll = std.math.clamp(scroll, 0, max_scroll), .max_scroll = max_scroll };
}

pub export fn dock_item_x(s: *const Geometry, index: usize) f64 {
    const x = if (index < s.pins) pad + f(index) * s.pitch else s.pin_end + divider + f(index - s.pins) * s.pitch;
    return x + s.edge - s.scroll;
}

/// Returns SIZE_MAX in the padding, placeholder, divider or scrolling controls.
pub export fn dock_hit(s: *const Geometry, view_x: f64) usize {
    if (view_x < s.edge or view_x >= s.width - s.edge) return not_found;
    const x = view_x - s.edge + s.scroll;
    if (x < pad) return not_found;
    if (x < s.pin_end) return if (s.pins == 0) not_found else @intFromFloat((x - pad) / s.pitch);
    if (x < s.pin_end + divider) return not_found;
    const i = s.pins + @as(usize, @intFromFloat((x - s.pin_end - divider) / s.pitch));
    return if (i < s.count) i else not_found;
}

pub export fn dock_gap(s: *const Geometry, view_x: f64) usize {
    const gap = @floor((view_x - s.edge + s.scroll - pad) / s.pitch + 0.5);
    return @intFromFloat(std.math.clamp(gap, 0, f(s.pins)));
}

test "divider and empty pin target are not icons; last overflowing item remains reachable" {
    const t = std.testing;
    var s = dock_measure(5, 0, 800, 0);
    try t.expectEqual(not_found, dock_hit(&s, pad + s.pitch / 2));
    try t.expectEqual(not_found, dock_hit(&s, s.pin_end + divider / 2.0));
    try t.expectEqual(0, dock_hit(&s, dock_item_x(&s, 0) + s.pitch / 2));
    s = dock_measure(60, 55, 640, 10000);
    try t.expectEqual(59, dock_hit(&s, dock_item_x(&s, 59) + s.pitch / 2));
    try t.expectEqual(s.pins, dock_gap(&s, s.width - s.edge));
    try t.expectEqual(not_found, dock_hit(&s, s.width - 1));
}
