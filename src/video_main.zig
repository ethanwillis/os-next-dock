//! ZigDock Video: a short-lived accessory that shows one user-picked window
//! region on a display, then exits. Zig owns only the allocation-free
//! geometry; the native side owns the picker, the stream and the panel.
comptime {
    _ = @import("VideoGeometry.zig");
}

extern fn zd_video_run() void;

pub fn main() void {
    zd_video_run();
}
