//! Allocation-free geometry for the video viewer. Rectangles are unflipped:
//! y grows upward from the bottom edge, matching AppKit views and Core
//! Animation layers on macOS. Crops are normalized to the full captured sample.
const std = @import("std");

pub const Rect = extern struct { x: f64, y: f64, width: f64, height: f64 };
pub const Size = extern struct { width: u32, height: u32 };
/// A `masksToBounds` clip layer at `clip`; inside it the sample-sized display
/// layer (zero anchor, zero position) gets `scale` then `offset`.
pub const Layout = extern struct { clip: Rect, scale_x: f64, scale_y: f64, offset_x: f64, offset_y: f64 };

/// Selections narrower or shorter than this many points are ignored.
pub const min_selection = 8;
const max_width = 1920;
const max_height = 1080;
const zero_rect: Rect = .{ .x = 0, .y = 0, .width = 0, .height = 0 };
const zero_size: Size = .{ .width = 0, .height = 0 };
const zero_layout: Layout = .{ .clip = zero_rect, .scale_x = 0, .scale_y = 0, .offset_x = 0, .offset_y = 0 };

fn positive(v: f64) bool {
    return std.math.isFinite(v) and v > 0;
}

fn valid(r: Rect) bool {
    return std.math.isFinite(r.x) and std.math.isFinite(r.y) and positive(r.width) and positive(r.height);
}

/// Aspect-fits `width`×`height` into `bounds`, centered. Zero rect when invalid.
pub export fn zd_video_fit(width: f64, height: f64, bounds: Rect) Rect {
    if (!positive(width) or !positive(height) or !valid(bounds)) return zero_rect;
    // Keep the limiting side exact instead of multiplying by a rounded ratio.
    var w = bounds.width;
    var h = bounds.height;
    if (bounds.width * height <= bounds.height * width) h = height * bounds.width / width else w = width * bounds.height / height;
    return .{ .x = bounds.x + (bounds.width - w) / 2, .y = bounds.y + (bounds.height - h) / 2, .width = w, .height = h };
}

/// A drag between two points, in either direction, clamped to `preview`
/// (where the full sample is shown). Returns the selection normalized to the
/// full sample, or the zero rect for an invalid preview or a tiny selection.
pub export fn zd_video_crop(preview: Rect, x0: f64, y0: f64, x1: f64, y1: f64) Rect {
    if (!valid(preview)) return zero_rect;
    for ([_]f64{ x0, y0, x1, y1 }) |v| if (!std.math.isFinite(v)) return zero_rect;
    const right_edge = preview.x + preview.width;
    const top_edge = preview.y + preview.height;
    const left = std.math.clamp(@min(x0, x1), preview.x, right_edge);
    const right = std.math.clamp(@max(x0, x1), preview.x, right_edge);
    const bottom = std.math.clamp(@min(y0, y1), preview.y, top_edge);
    const top = std.math.clamp(@max(y0, y1), preview.y, top_edge);
    if (right - left < min_selection or top - bottom < min_selection) return zero_rect;
    return .{
        .x = (left - preview.x) / preview.width,
        .y = (bottom - preview.y) / preview.height,
        .width = (right - left) / preview.width,
        .height = (top - bottom) / preview.height,
    };
}

fn evenFloor(v: f64) u32 {
    const n: u32 = @intFromFloat(@floor(v));
    return n & ~@as(u32, 1);
}

/// Stream dimensions for content `width`×`height` points at `scale` pixels per
/// point: uniformly downscaled to fit 1920×1080, never upscaled, each side
/// rounded down to an even pixel count. Zero size when invalid or degenerate.
pub export fn zd_video_size(width: f64, height: f64, scale: f64) Size {
    if (!positive(width) or !positive(height) or !positive(scale)) return zero_size;
    var w = width * scale;
    var h = height * scale;
    if (!positive(w) or !positive(h)) return zero_size;
    if (w > max_width or h > max_height) {
        if (w * max_height >= h * max_width) {
            h = h * max_width / w;
            w = max_width;
        } else {
            w = w * max_height / h;
            h = max_height;
        }
    }
    const size: Size = .{ .width = evenFloor(w), .height = evenFloor(h) };
    return if (size.width == 0 or size.height == 0) zero_size else size;
}

/// Places the normalized `crop` of a `sample_width`×`sample_height` sample
/// aspect-fitted in `bounds`. The full crop (0,0,1,1) is the preview.
pub export fn zd_video_layout(crop: Rect, sample_width: f64, sample_height: f64, bounds: Rect) Layout {
    if (!valid(crop) or !positive(sample_width) or !positive(sample_height)) return zero_layout;
    const slack = 1e-9;
    if (crop.x < 0 or crop.y < 0 or crop.x + crop.width > 1 + slack or crop.y + crop.height > 1 + slack) return zero_layout;
    const crop_width = crop.width * sample_width;
    const crop_height = crop.height * sample_height;
    const clip = zd_video_fit(crop_width, crop_height, bounds);
    if (!valid(clip)) return zero_layout;
    const scale_x = clip.width / crop_width;
    const scale_y = clip.height / crop_height;
    return .{
        .clip = clip,
        .scale_x = scale_x,
        .scale_y = scale_y,
        .offset_x = -crop.x * sample_width * scale_x,
        .offset_y = -crop.y * sample_height * scale_y,
    };
}

const t = std.testing;
const eps = 1e-9;

fn expectRect(expected: Rect, actual: Rect) !void {
    try t.expectApproxEqAbs(expected.x, actual.x, eps);
    try t.expectApproxEqAbs(expected.y, actual.y, eps);
    try t.expectApproxEqAbs(expected.width, actual.width, eps);
    try t.expectApproxEqAbs(expected.height, actual.height, eps);
}

/// Where a sample point lands inside the clip layer.
fn project(l: Layout, x: f64, y: f64) [2]f64 {
    return .{ x * l.scale_x + l.offset_x, y * l.scale_y + l.offset_y };
}

const square: Rect = .{ .x = 0, .y = 0, .width = 1000, .height = 1000 };
const wide_preview: Rect = .{ .x = 0, .y = 218.75, .width = 1000, .height = 562.5 };

test "fit letterboxes wide content, pillarboxes tall content and rejects degenerate input" {
    try expectRect(wide_preview, zd_video_fit(1920, 1080, square));
    try expectRect(.{ .x = 218.75, .y = 0, .width = 562.5, .height = 1000 }, zd_video_fit(1080, 1920, square));
    // Negative origins of secondary displays are preserved.
    try expectRect(.{ .x = -1000, .y = -500 + 218.75, .width = 1000, .height = 562.5 }, zd_video_fit(1920, 1080, .{ .x = -1000, .y = -500, .width = 1000, .height = 1000 }));
    try expectRect(zero_rect, zd_video_fit(0, 1080, square));
    try expectRect(zero_rect, zd_video_fit(1920, std.math.nan(f64), square));
    try expectRect(zero_rect, zd_video_fit(1920, 1080, .{ .x = 0, .y = 0, .width = 0, .height = 1000 }));
}

test "crop normalizes reversed and clipped drags to the full sample" {
    // Reverse drag (top-right to bottom-left) around the central half.
    try expectRect(.{ .x = 0.25, .y = 0.25, .width = 0.5, .height = 0.5 }, zd_video_crop(wide_preview, 750, 218.75 + 562.5 * 0.75, 250, 218.75 + 562.5 * 0.25));
    // Dragging out across the letterbox margins clamps to the live image.
    try expectRect(.{ .x = 0, .y = 0, .width = 1, .height = 1 }, zd_video_crop(wide_preview, -50, 0, 1200, 1000));
    try expectRect(.{ .x = 0.5, .y = 0, .width = 0.5, .height = 0.5 }, zd_video_crop(wide_preview, 2000, 100, 500, 500));
}

test "crop ignores tiny, zero, outside and invalid selections" {
    try expectRect(zero_rect, zd_video_crop(wide_preview, 100, 300, 107.9, 400)); // narrow
    try expectRect(zero_rect, zd_video_crop(wide_preview, 100, 300, 400, 307.9)); // short
    try expectRect(zero_rect, zd_video_crop(wide_preview, 400, 400, 400, 400)); // click
    try expectRect(zero_rect, zd_video_crop(wide_preview, 100, 0, 400, 200)); // only the bottom margin
    try expectRect(zero_rect, zd_video_crop(wide_preview, std.math.inf(f64), 300, 400, 400));
    try expectRect(zero_rect, zd_video_crop(zero_rect, 0, 0, 100, 100));
    // Exactly the minimum on both axes is a selection.
    try expectRect(.{ .x = 0.1, .y = 0, .width = 0.008, .height = 8.0 / 562.5 }, zd_video_crop(wide_preview, 100, 218.75, 108, 226.75));
}

test "stream size downscales uniformly to 1920x1080, never upscales and stays even" {
    try t.expectEqual(Size{ .width = 1920, .height = 960 }, zd_video_size(1000, 500, 2)); // Retina, width-limited
    try t.expectEqual(Size{ .width = 1728, .height = 1080 }, zd_video_size(1440, 900, 2)); // height-limited
    try t.expectEqual(Size{ .width = 1920, .height = 1080 }, zd_video_size(1920, 1080, 2));
    try t.expectEqual(Size{ .width = 800, .height = 600 }, zd_video_size(801, 601, 1)); // odd rounds down, no upscale
    try t.expectEqual(Size{ .width = 1280, .height = 720 }, zd_video_size(640, 360, 2));
    try t.expectEqual(zero_size, zd_video_size(1, 1, 1));
    try t.expectEqual(zero_size, zd_video_size(0, 100, 2));
    try t.expectEqual(zero_size, zd_video_size(100, 100, 0));
    try t.expectEqual(zero_size, zd_video_size(std.math.inf(f64), 100, 1));
    // Extreme aspect ratios keep their shape until a side would vanish.
    try t.expectEqual(Size{ .width = 1920, .height = 2 }, zd_video_size(10000, 12, 1));
    try t.expectEqual(zero_size, zd_video_size(10000, 5, 1));
}

test "full crop layout is the preview" {
    const l = zd_video_layout(.{ .x = 0, .y = 0, .width = 1, .height = 1 }, 1920, 1080, square);
    try expectRect(wide_preview, l.clip);
    try t.expectApproxEqAbs(1000.0 / 1920.0, l.scale_x, eps);
    try t.expectApproxEqAbs(l.scale_x, l.scale_y, eps); // aspect preserved
    try t.expectApproxEqAbs(0, l.offset_x, eps);
    try t.expectApproxEqAbs(0, l.offset_y, eps);
}

test "layout maps exactly the crop corners onto the clip edges" {
    const cases = [_]Rect{
        .{ .x = 0.25, .y = 0.25, .width = 0.5, .height = 0.5 }, // central half
        .{ .x = 0, .y = 0, .width = 1, .height = 0.25 }, // bottom band
        .{ .x = 0, .y = 0.75, .width = 1, .height = 0.25 }, // top band
        .{ .x = 0.6, .y = 0.1, .width = 0.3, .height = 0.7 }, // off-center, tall
    };
    const sample_w = 1920;
    const sample_h = 1080;
    const display: Rect = .{ .x = 0, .y = 0, .width = 2560, .height = 1440 };
    for (cases) |crop| {
        const l = zd_video_layout(crop, sample_w, sample_h, display);
        try t.expect(l.clip.width > 0 and l.clip.height > 0);
        try t.expectApproxEqAbs(l.scale_x, l.scale_y, eps);
        const low = project(l, crop.x * sample_w, crop.y * sample_h);
        const high = project(l, (crop.x + crop.width) * sample_w, (crop.y + crop.height) * sample_h);
        try t.expectApproxEqAbs(0, low[0], 1e-6);
        try t.expectApproxEqAbs(0, low[1], 1e-6);
        try t.expectApproxEqAbs(l.clip.width, high[0], 1e-6);
        try t.expectApproxEqAbs(l.clip.height, high[1], 1e-6);
        // Fills one display axis; black bars only on the other.
        try t.expect(@abs(l.clip.width - display.width) < 1e-6 or @abs(l.clip.height - display.height) < 1e-6);
        try t.expect(l.clip.x >= -1e-6 and l.clip.y >= -1e-6);
        try t.expect(l.clip.x + l.clip.width <= display.width + 1e-6 and l.clip.y + l.clip.height <= display.height + 1e-6);
    }
    // Bottom band stays anchored at sample bottom; top band shifts it down.
    try t.expectApproxEqAbs(0, zd_video_layout(cases[1], sample_w, sample_h, display).offset_y, eps);
    try t.expect(zd_video_layout(cases[2], sample_w, sample_h, display).offset_y < 0);
}

test "crop then layout round-trips a preview drag" {
    const preview = zd_video_layout(.{ .x = 0, .y = 0, .width = 1, .height = 1 }, 1920, 1080, square).clip;
    const crop = zd_video_crop(preview, 100, 300, 600, 700);
    const l = zd_video_layout(crop, 1920, 1080, square);
    // The dragged preview region, mapped through the full-preview scale, becomes the clip.
    const scale = preview.width / 1920;
    const low = project(l, (100 - preview.x) / scale, (300 - preview.y) / scale);
    try t.expectApproxEqAbs(0, low[0], 1e-6);
    try t.expectApproxEqAbs(0, low[1], 1e-6);
    try t.expectApproxEqAbs(l.clip.width / l.clip.height, 500.0 / 400.0, 1e-9);
}

test "layout rejects invalid crops and samples" {
    const full: Rect = .{ .x = 0, .y = 0, .width = 1, .height = 1 };
    try t.expectEqual(zero_layout, zd_video_layout(zero_rect, 1920, 1080, square));
    try t.expectEqual(zero_layout, zd_video_layout(.{ .x = 0.5, .y = 0, .width = 0.6, .height = 1 }, 1920, 1080, square));
    try t.expectEqual(zero_layout, zd_video_layout(.{ .x = -0.1, .y = 0, .width = 0.5, .height = 0.5 }, 1920, 1080, square));
    try t.expectEqual(zero_layout, zd_video_layout(full, 0, 1080, square));
    try t.expectEqual(zero_layout, zd_video_layout(full, 1920, 1080, zero_rect));
}
