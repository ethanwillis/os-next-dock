// Cmd-Tab HUD: one nonactivating panel holding one custom view,
// alive only while a switch session exists. HUD drawing is deferred to the
// next main run loop pass so the shortcut handler never waits on drawing.
// Only a changed app list needs new path
// strings; cycling the selection reuses the same snapshot and bar icon cache.
#import <AppKit/AppKit.h>
#include <math.h>
#include <string.h>
#include "dock.h"

#if !__has_feature(objc_arc)
#error "switcher_panel.m must be compiled with -fobjc-arc"
#endif

static NSString *const kSwitcherTitle = @"ZigDock App Switcher";
static const CGFloat kIcon = 48;          // the bar's largest cached icon size
static const CGFloat kCell = 72;
static const CGFloat kPad = 14;
static const CGFloat kNameH = 20;
static const CGFloat kMinWidth = 240;     // room for a readable name
static const CGFloat kScreenMargin = 40;
static const CGFloat kRadius = 16;

static NSString *ZDSwitchPathFromC(const char *path) {
    if (!path) return @"";
    return [NSFileManager.defaultManager stringWithFileSystemRepresentation:path length:strlen(path)] ?: @"";
}

@interface ZDSwitcherPanel : NSPanel
@end

@implementation ZDSwitcherPanel
- (BOOL)canBecomeKeyWindow { return NO; }
- (BOOL)canBecomeMainWindow { return NO; }
@end

@interface ZDSwitcherView : NSView
// Returns the HUD size; the visible row always contains the selection.
- (NSSize)showPaths:(NSArray<NSString *> *)paths selected:(NSUInteger)selected maxWidth:(CGFloat)maxWidth;
- (void)updateHover;
@end

@implementation ZDSwitcherView {
    NSArray<NSString *> *_paths; // owned copies, never borrowed C pointers
    NSUInteger _selected, _first, _visible;
    NSPoint _lastPointer; // screen coordinates, so moving the HUD is not pointer input
    NSDictionary *_captionAttributes;
}

- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) {
        [self addTrackingArea:[[NSTrackingArea alloc] initWithRect:NSZeroRect
            options:NSTrackingActiveAlways | NSTrackingInVisibleRect | NSTrackingMouseMoved | NSTrackingMouseEnteredAndExited
              owner:self userInfo:nil]];
    }
    return self;
}

- (BOOL)isOpaque { return NO; }

- (NSSize)showPaths:(NSArray<NSString *> *)paths selected:(NSUInteger)selected maxWidth:(CGFloat)maxWidth {
    if (paths) {
        _paths = paths;
        _lastPointer = NSEvent.mouseLocation; // don't select just because a row appeared under the pointer
    }
    NSUInteger count = _paths.count;
    NSUInteger fit = (NSUInteger)MAX(floor((maxWidth - 2 * kPad) / kCell), 1);
    _selected = selected;
    _visible = MIN(count, fit);
    // Scroll only as far as needed to keep the selection in view.
    if (selected < _first) _first = selected;
    else if (selected >= _first + _visible) _first = selected + 1 - _visible;
    _first = MIN(_first, count - _visible);
    CGFloat width = MIN(MAX(2 * kPad + _visible * kCell, kMinWidth), MAX(maxWidth, 2 * kPad + kCell));
    self.needsDisplay = YES;
    return NSMakeSize(round(width), kPad + kNameH + kCell + kPad);
}

- (NSRect)iconRow {
    CGFloat width = _visible * kCell;
    return NSMakeRect(round((NSWidth(self.bounds) - width) / 2), kPad + kNameH, width, kCell);
}

- (void)updateHover {
    // Sample the current position, not a queued NSEvent that may predate the
    // last Tab. A stationary pointer must not undo a newer keyboard selection.
    NSPoint screen = NSEvent.mouseLocation;
    if (NSEqualPoints(screen, _lastPointer)) return;
    _lastPointer = screen;
    NSPoint p = [self convertPoint:[self.window convertPointFromScreen:screen] fromView:nil];
    NSRect row = [self iconRow];
    if (p.x < NSMinX(row) || p.x >= NSMaxX(row) || p.y < NSMinY(row) || p.y >= NSMaxY(row)) return;
    dock_switch_select(_first + (NSUInteger)((p.x - NSMinX(row)) / kCell));
}

- (void)mouseEntered:(NSEvent *)event { dock_switch_sync_pointer(); }
- (void)mouseMoved:(NSEvent *)event { dock_switch_sync_pointer(); }
- (void)mouseExited:(NSEvent *)event { dock_switch_sync_pointer(); }

- (void)drawRect:(NSRect)dirty {
    NSRect bounds = self.bounds;
    NSBezierPath *bg = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(bounds, 0.5, 0.5) xRadius:kRadius yRadius:kRadius];
    [[NSColor.windowBackgroundColor colorWithAlphaComponent:0.94] setFill];
    [bg fill];
    [NSColor.separatorColor setStroke];
    bg.lineWidth = 1;
    [bg stroke];

    NSRect row = [self iconRow];
    for (NSUInteger i = 0; i < _visible; i++) {
        NSUInteger idx = _first + i;
        NSRect cell = NSMakeRect(NSMinX(row) + i * kCell, NSMinY(row), kCell, kCell);
        if (idx == _selected) {
            NSBezierPath *hl = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(cell, 3, 3) xRadius:12 yRadius:12];
            [[NSColor.controlAccentColor colorWithAlphaComponent:0.3] setFill];
            [hl fill];
            hl.lineWidth = 2;
            [NSColor.controlAccentColor setStroke];
            [hl stroke];
        }
        NSRect iconRect = NSMakeRect(round(NSMidX(cell) - kIcon / 2), round(NSMidY(cell) - kIcon / 2), kIcon, kIcon);
        [dockBarIcon(_paths[idx]) drawInRect:iconRect fromRect:NSZeroRect operation:NSCompositingOperationSourceOver
                                    fraction:1 respectFlipped:YES hints:nil];
    }

    if (_selected >= _paths.count) return;
    NSString *path = _paths[_selected];
    NSString *name = dockBarName(path) ?: path.lastPathComponent.stringByDeletingPathExtension;
    if (!_captionAttributes) {
        NSMutableParagraphStyle *style = [NSMutableParagraphStyle new];
        style.alignment = NSTextAlignmentCenter;
        style.lineBreakMode = NSLineBreakByTruncatingTail;
        _captionAttributes = @{ NSFontAttributeName: [NSFont systemFontOfSize:13 weight:NSFontWeightMedium],
                                NSForegroundColorAttributeName: NSColor.labelColor,
                                NSParagraphStyleAttributeName: style };
    }
    [name drawInRect:NSMakeRect(kPad, kPad, NSWidth(bounds) - 2 * kPad, kNameH) withAttributes:_captionAttributes];
}

@end

#pragma mark C entry point

static ZDSwitcherPanel *gSwitcher;
static ZDSwitcherView *gSwitcherView;
static BOOL gSwitcherPending;
static BOOL gListChanged;

static ZDSwitcherPanel *ZDMakeSwitcher(void) {
    NSRect frame = NSMakeRect(0, 0, kMinWidth, kPad + kNameH + kCell + kPad);
    ZDSwitcherPanel *panel = [[ZDSwitcherPanel alloc] initWithContentRect:frame
                                                                styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                                                  backing:NSBackingStoreBuffered
                                                                    defer:YES];
    // Above ordinary and floating app windows, on every Space and over full screen apps.
    panel.level = NSPopUpMenuWindowLevel;
    panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                               NSWindowCollectionBehaviorFullScreenAuxiliary |
                               NSWindowCollectionBehaviorStationary |
                               NSWindowCollectionBehaviorIgnoresCycle;
    panel.acceptsMouseMovedEvents = YES;
    panel.hidesOnDeactivate = NO;
    panel.releasedWhenClosed = NO;
    panel.movable = NO;
    panel.opaque = NO;
    panel.backgroundColor = NSColor.clearColor;
    panel.hasShadow = YES;
    panel.animationBehavior = NSWindowAnimationBehaviorNone;
    panel.title = kSwitcherTitle;
    gSwitcherView = [[ZDSwitcherView alloc] initWithFrame:frame];
    panel.contentView = gSwitcherView;
    return panel;
}

static void ZDSwitcherUpdate(void) {
    gSwitcherPending = NO;
    BOOL rebuild = gListChanged || !gSwitcher;
    gListChanged = NO;
    size_t count = dock_switch_count();
    if (!count) {
        [gSwitcher orderOut:nil];
        gSwitcher = nil;
        gSwitcherView = nil;
        return;
    }
    NSMutableArray<NSString *> *paths = nil;
    if (rebuild) {
        paths = [NSMutableArray arrayWithCapacity:count];
        for (size_t i = 0; i < count; i++) [paths addObject:ZDSwitchPathFromC(dock_switch_path_at(i))];
    }
    size_t selected = MIN(dock_switch_index(), count - 1);

    // The session stays on the display that was active when it began.
    NSScreen *screen = gSwitcher.screen ?: NSScreen.mainScreen ?: NSScreen.screens.firstObject;
    NSRect visible = screen ? screen.visibleFrame : NSMakeRect(0, 0, 1024, 768);
    if (!gSwitcher) gSwitcher = ZDMakeSwitcher();
    NSSize size = [gSwitcherView showPaths:paths selected:selected maxWidth:NSWidth(visible) - 2 * kScreenMargin];
    NSRect frame = NSMakeRect(round(NSMidX(visible) - size.width / 2), round(NSMidY(visible) - size.height / 2),
                              size.width, size.height);
    if (!NSEqualRects(frame, gSwitcher.frame)) [gSwitcher setFrame:frame display:NO];
    if (!gSwitcher.visible) [gSwitcher orderFrontRegardless];
}

void dock_switch_sync_pointer(void) {
    // A quit or a new chord can invalidate cell indices before AppKit redraws.
    if (!gListChanged && gSwitcher.visible) [gSwitcherView updateHover];
}

void dock_switch_present(bool list_changed) {
    if (list_changed) {
        dock_keys_switching(dock_switch_count() != 0); // synchronously, even for a quick tap or cancellation
        gListChanged = YES;
    }
    if (gSwitcherPending) return;
    gSwitcherPending = YES;
    dispatch_async(dispatch_get_main_queue(), ^{
        @autoreleasepool {
            ZDSwitcherUpdate();
        }
    });
}
