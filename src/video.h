#pragma once
#include <stdbool.h>
#include <stdint.h>

// ZigDock Video helper only; never linked into the launcher.

// Allocation-free geometry (src/VideoGeometry.zig). Unflipped points: y grows
// upward. Invalid input yields all-zero results.
typedef struct { double x, y, width, height; } ZDVideoRect;
typedef struct { uint32_t width, height; } ZDVideoSize;
// A masksToBounds clip layer at `clip`; inside it the display layer has
// sample-sized bounds, zero anchor and position, then scale and offset.
typedef struct {
    ZDVideoRect clip;
    double scale_x, scale_y, offset_x, offset_y;
} ZDVideoLayout;

ZDVideoRect zd_video_fit(double width, double height, ZDVideoRect bounds);
// Normalized full-sample selection for a drag over `preview` (where the full
// sample is shown); zero rect for selections under 8 points on either axis.
ZDVideoRect zd_video_crop(ZDVideoRect preview, double x0, double y0, double x1, double y1);
// Even pixel dimensions within 1920x1080 for content points × scale, no upscaling.
ZDVideoSize zd_video_size(double width, double height, double scale);
ZDVideoLayout zd_video_layout(ZDVideoRect crop, double sample_width, double sample_height, ZDVideoRect bounds);

// Runs the accessory until it exits the process. Closing stdin stops it.
void zd_video_run(void);

#ifdef __OBJC__
#import <AppKit/AppKit.h>
@class AVSampleBufferDisplayLayer;

// video_panel.m, main thread. Opens the full-display panel on the screen under
// the pointer (else main/first) showing the whole sample for selection; false
// when there is no screen. Close orders out at once and releases the panel,
// the display layer's place in it and the Escape reservation; idempotent.
bool zdVideoPanelOpen(AVSampleBufferDisplayLayer *display, CGSize sample);
void zdVideoPanelClose(void);

// video_stream.m, main thread, called by the panel.
void zdVideoPresenting(void); // a crop now fills the display
void zdVideoExit(void);       // Escape or a click while presenting
#endif
