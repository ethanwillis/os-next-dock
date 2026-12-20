// Native Cocoa surface for zig-dock: one nonactivating panel holding one
// custom strip view. Hidden panels never intercept clicks on other windows.
// Model access goes through dock.h; borrowed C paths are copied into the
// snapshot immediately, so gestures and menus key on path identity, never on
// indices or C pointers that a mutation could invalidate.
#import <AppKit/AppKit.h>
#include <math.h>
#include <string.h>
#include "dock.h"
#include "desktops.h"
#include "position.h"
#import "bar_visibility.h"

#if !__has_feature(objc_arc)
#error "bar.m must be compiled with -fobjc-arc"
#endif

// Private pasteboard type for internal drags. Nothing else is placed on the
// pasteboard, so no file (or file move/delete operation) is ever exported.
static NSPasteboardType const ZDItemType = @"local.zigdock.item";

// Strip-space x follows the pin order; y points inward from the display edge.
static const CGFloat kMaxIcon = 48;
static const CGFloat kSlotPad = 10;
static const CGFloat kPadH = 8;         // strip padding at both ends
static const CGFloat kDividerW = 15;
static const CGFloat kDotArea = 10;     // space for dots against the display edge
static const CGFloat kTopPad = 6;
static const CGFloat kScreenMargin = 8;
static const CGFloat kArmMargin = 36;   // drag this far from the bar to unpin
static const CGFloat kDragThreshold = 4;
static const CGFloat kRadius = 12;
static const CGFloat kAutoScrollStep = 12;
static const unsigned short kEscapeKeyCode = 53;
static NSString *const kEmptyHint = @"Drop apps here";

static BOOL ZDVertical(DockEdge edge) {
    return edge == DockEdgeLeft || edge == DockEdgeRight;
}

static NSRect ZDStripIcon(const DockGeometry *strip, CGFloat start) {
    return NSMakeRect(round(start + (strip->pitch - strip->icon) / 2),
                      kDotArea, strip->icon, strip->icon);
}

static NSString *ZDPathFromC(const char *path) {
    if (!path) return @"";
    return [NSFileManager.defaultManager stringWithFileSystemRepresentation:path length:strlen(path)] ?: @"";
}

// Renders one bitmap at exactly the drawn size; the workspace icon (with all
// of its large representations) is released before returning.
static NSImage *ZDRenderIcon(NSString *path, CGFloat points, CGFloat scale) {
    NSInteger px = (NSInteger)ceil(points * scale);
    if (px <= 0) return nil;
    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL
                                                                    pixelsWide:px
                                                                    pixelsHigh:px
                                                                 bitsPerSample:8
                                                               samplesPerPixel:4
                                                                      hasAlpha:YES
                                                                      isPlanar:NO
                                                                colorSpaceName:NSDeviceRGBColorSpace
                                                                   bytesPerRow:0
                                                                  bitsPerPixel:0];
    if (!rep) return nil;
    BOOL drawn = NO;
    @autoreleasepool {
        NSGraphicsContext *ctx = [NSGraphicsContext graphicsContextWithBitmapImageRep:rep];
        if (ctx) {
            NSImage *source = [NSWorkspace.sharedWorkspace iconForFile:path];
            NSRect r = NSMakeRect(0, 0, px, px);
            [NSGraphicsContext saveGraphicsState];
            NSGraphicsContext.currentContext = ctx;
            ctx.imageInterpolation = NSImageInterpolationHigh;
            NSRectFillUsingOperation(r, NSCompositingOperationClear);
            [source drawInRect:r fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1 respectFlipped:NO hints:nil];
            [ctx flushGraphics];
            [NSGraphicsContext restoreGraphicsState];
            drawn = YES;
        }
    }
    if (!drawn) return nil;
    rep.size = NSMakeSize(points, points);
    NSImage *image = [[NSImage alloc] initWithSize:rep.size];
    [image addRepresentation:rep];
    return image;
}

@class ZDBarView;

@interface ZDBarView : NSView <NSDraggingSource, NSViewToolTipOwner, NSMenuDelegate, ZDBarInteraction>
@property (nonatomic) DockEdge dockEdge;
@property (nonatomic, strong) ZDBarVisibility *visibility;
@property (nonatomic) BOOL settingsTracking;
- (void)reloadModel;
- (void)refit;
- (void)openPath:(NSString *)path;
- (NSRect)screenRectForPath:(NSString *)path;
- (void)showMenuForPath:(NSString *)path;
@end

// Accessibility proxy per app; identity is the path, geometry is live.
@interface ZDAXItem : NSAccessibilityElement <NSAccessibilityButton>
@property (nonatomic, copy) NSString *path;
@property (nonatomic, copy) NSString *label;
@property (nonatomic, copy) NSString *help;
@property (nonatomic, weak) ZDBarView *bar;
@end

@implementation ZDAXItem
- (BOOL)isAccessibilityElement { return YES; }
- (NSAccessibilityRole)accessibilityRole { return NSAccessibilityButtonRole; }
- (NSString *)accessibilityLabel { return self.label; }
- (NSString *)accessibilityHelp { return self.help; }
- (id)accessibilityParent { return self.bar; }
- (NSRect)accessibilityFrame { return [self.bar screenRectForPath:self.path]; }
- (BOOL)accessibilityPerformPress {
    [self.bar openPath:self.path];
    return YES;
}
- (BOOL)accessibilityPerformShowMenu {
    [self.bar showMenuForPath:self.path];
    return YES;
}
@end

@interface ZDPanel : NSPanel
@end

@implementation ZDPanel
- (BOOL)canBecomeKeyWindow { return NO; }
- (BOOL)canBecomeMainWindow { return NO; }
@end

@implementation ZDBarView {
    // Model snapshot (owned copies).
    NSArray<NSString *> *_paths;
    NSIndexSet *_running;
    NSUInteger _pinned;

    // Bounded caches: one small entry per current model path.
    NSMutableDictionary<NSString *, NSImage *> *_icons;
    NSMutableDictionary<NSString *, NSString *> *_names;
    NSArray<ZDAXItem *> *_axChildren;

    DockGeometry _strip;
    CGFloat _height; // depth perpendicular to the edge; _strip.width is the length

    // Click gesture.
    NSString *_pressPath;
    NSPoint _pressPoint;
    BOOL _pressInside;
    BOOL _contextMenuOpen;

    // Internal drag (source side).
    NSString *_dragPath;
    NSImage *_dragImage;
    BOOL _dragArmed;
    BOOL _dropHandled;

    // Drop (destination side).
    NSInteger _hoverGap; // pre-removal pin gap, -1 outside a valid drop
    NSArray<NSString *> *_extPaths;
}

- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) {
        _paths = @[];
        _running = [NSIndexSet indexSet];
        _icons = [NSMutableDictionary dictionary];
        _names = [NSMutableDictionary dictionary];
        _hoverGap = -1;
        [self registerForDraggedTypes:@[NSPasteboardTypeFileURL, ZDItemType]];
    }
    return self;
}

- (BOOL)isOpaque { return NO; }
- (BOOL)acceptsFirstMouse:(NSEvent *)event { return YES; }
- (BOOL)mouseDownCanMoveWindow { return NO; }

- (BOOL)usingBar {
    return _pressPath || _dragPath || _hoverGap >= 0 || _contextMenuOpen || _settingsTracking;
}

#pragma mark Model

- (void)reloadModel {
    size_t count = dock_count();
    size_t pinned = dock_pinned_count();
    if (pinned > count) pinned = count;
    NSMutableArray<NSString *> *paths = [NSMutableArray arrayWithCapacity:count];
    NSMutableIndexSet *running = [NSMutableIndexSet indexSet];
    for (size_t i = 0; i < count; i++) {
        [paths addObject:ZDPathFromC(dock_path_at(i))];
        if (dock_running_at(i)) [running addIndex:i];
    }
    _paths = paths;
    _running = running;
    _pinned = pinned;
    _axChildren = nil;

    NSSet<NSString *> *live = [NSSet setWithArray:paths];
    for (NSString *key in _icons.allKeys)
        if (![live containsObject:key]) [_icons removeObjectForKey:key];
    for (NSString *key in _names.allKeys)
        if (![live containsObject:key]) [_names removeObjectForKey:key];
    if (_pressPath && ![live containsObject:_pressPath]) _pressPath = nil;
    [self refit];
}

- (BOOL)isPinned:(NSString *)path {
    NSUInteger idx = path ? [_paths indexOfObject:path] : NSNotFound;
    return idx < _pinned;
}

// Only current model paths are cached, so outside callers (the switcher)
// cannot grow these caches beyond the bar's own snapshot.
- (NSString *)nameForPath:(NSString *)path {
    NSString *name = _names[path];
    if (name) return name;
    name = [NSFileManager.defaultManager displayNameAtPath:path];
    if ([name.pathExtension caseInsensitiveCompare:@"app"] == NSOrderedSame)
        name = name.stringByDeletingPathExtension;
    if (!name.length) name = path.lastPathComponent.stringByDeletingPathExtension;
    if (!name.length) name = @"Application";
    if ([_paths containsObject:path]) _names[path] = name;
    return name;
}

- (NSString *)statusForIndex:(NSUInteger)idx {
    BOOL running = [_running containsIndex:idx];
    if (idx >= _pinned) return @"Running, not kept in Dock — drag before the divider to keep it";
    return running ? @"Running, kept in Dock" : @"Kept in Dock";
}

// Name plus enough of the location to tell same-named copies apart.
- (NSString *)titleForIndex:(NSUInteger)idx {
    NSString *path = _paths[idx];
    NSString *name = [self nameForPath:path];
    for (NSUInteger i = 0; i < _paths.count; i++) {
        if (i != idx && [[self nameForPath:_paths[i]] isEqualToString:name]) {
            NSString *dir = path.stringByDeletingLastPathComponent.stringByAbbreviatingWithTildeInPath;
            return [NSString stringWithFormat:@"%@ — %@", name, dir];
        }
    }
    return name;
}

- (NSImage *)iconForPath:(NSString *)path {
    NSImage *image = _icons[path];
    if (image) return image;
    CGFloat scale = self.window.backingScaleFactor;
    if (scale <= 0) scale = 2;
    image = ZDRenderIcon(path, _strip.icon, scale);
    if (image && [_paths containsObject:path]) _icons[path] = image;
    return image;
}

- (void)openPath:(NSString *)path {
    if (!path.length) return;
    dock_open(path.fileSystemRepresentation);
    [_visibility dismiss];
}

#pragma mark Layout

- (NSRect)targetVisibleFrame {
    NSScreen *screen = NSScreen.screens.firstObject ?: self.window.screen;
    return screen ? screen.visibleFrame : NSMakeRect(0, 0, 1024, 768);
}

// Only coordinates change: bitmaps, text, tooltips and accessibility frames
// stay upright. On either side the first pin is at the top of the column.
- (NSRect)viewRect:(NSRect)r {
    switch (_dockEdge) {
        case DockEdgeBottom: return r;
        case DockEdgeTop:    return NSMakeRect(NSMinX(r), _height - NSMaxY(r), NSWidth(r), NSHeight(r));
        case DockEdgeLeft:   return NSMakeRect(NSMinY(r), _strip.width - NSMaxX(r), NSHeight(r), NSWidth(r));
        case DockEdgeRight:  return NSMakeRect(_height - NSMaxY(r), _strip.width - NSMaxX(r), NSHeight(r), NSWidth(r));
    }
}

- (CGFloat)along:(NSPoint)p {
    return ZDVertical(_dockEdge) ? _strip.width - p.y : p.x;
}

- (void)refit {
    NSRect visible = [self targetVisibleFrame];
    BOOL vertical = ZDVertical(_dockEdge);
    CGFloat available = (vertical ? NSHeight(visible) : NSWidth(visible)) - 2 * kScreenMargin;
    DockGeometry next = dock_measure(_paths.count, _pinned, available, _strip.scroll);
    if (next.icon != _strip.icon) [_icons removeAllObjects];
    _strip = next;
    _height = kDotArea + _strip.icon + kTopPad;
    NSRect frame;
    if (vertical) {
        CGFloat x = _dockEdge == DockEdgeLeft ? NSMinX(visible) : NSMaxX(visible) - _height;
        frame = NSMakeRect(x, round(NSMidY(visible) - _strip.width / 2), _height, _strip.width);
    } else {
        CGFloat y = _dockEdge == DockEdgeBottom ? NSMinY(visible) : NSMaxY(visible) - _height;
        frame = NSMakeRect(round(NSMidX(visible) - _strip.width / 2), y, _strip.width, _height);
    }
    if (self.window && !NSEqualRects(self.window.frame, frame)) {
        [self.window setFrame:frame display:NO];
        [self.window invalidateShadow];
    }
    // A presentation can temporarily hide a persistent panel. Its new edge
    // still applies to ordinary windows when the presentation ends.
    if (!_visibility.autoHides) zdDesktopBarChanged(false);
    [self updateToolTips];
    self.needsDisplay = YES;
}

- (NSRect)viewportRect {
    return [self viewRect:NSMakeRect(_strip.edge, 0, _strip.width - 2 * _strip.edge, _height)];
}

- (NSRect)placeholderRect {
    return [self viewRect:NSMakeRect(kPadH + _strip.edge - _strip.scroll + 3, kDotArea - 2,
                                     _strip.pin_end - kPadH - 6, _strip.icon + 4)];
}

- (NSRect)slotRect:(NSUInteger)i {
    return [self viewRect:NSMakeRect(dock_item_x(&_strip, i), 0, _strip.pitch, _height)];
}

- (NSRect)iconRect:(NSUInteger)i {
    return [self viewRect:ZDStripIcon(&_strip, dock_item_x(&_strip, i))];
}

- (void)scrollBy:(CGFloat)delta {
    CGFloat next = MIN(MAX(_strip.scroll + delta, 0), _strip.max_scroll);
    if (next == _strip.scroll) return;
    _strip.scroll = next;
    [self updateToolTips];
    self.needsDisplay = YES;
}

- (NSString *)pathAtPoint:(NSPoint)p {
    if (!NSPointInRect(p, self.bounds)) return nil;
    size_t i = dock_hit(&_strip, [self along:p]);
    return i == SIZE_MAX ? nil : _paths[i];
}

- (NSRect)screenRectForPath:(NSString *)path {
    NSUInteger idx = [_paths indexOfObject:path];
    if (idx == NSNotFound || !self.window) return NSZeroRect;
    return [self.window convertRectToScreen:[self convertRect:[self iconRect:idx] toView:nil]];
}

- (BOOL)pointIsPastPins:(NSPoint)p {
    return [self along:p] - _strip.edge + _strip.scroll > _strip.pin_end + kDividerW / 2;
}

- (void)setHoverGap:(NSInteger)gap {
    if (gap == _hoverGap) return;
    BOOL changedTarget = (gap < 0) != (_hoverGap < 0);
    _hoverGap = gap;
    if (changedTarget) [_visibility interactionChanged];
    self.needsDisplay = YES;
}

- (void)screenParametersChanged:(NSNotification *)note {
    [self refit];
}

- (void)viewDidChangeBackingProperties {
    [super viewDidChangeBackingProperties];
    [_icons removeAllObjects];
    self.needsDisplay = YES;
}

- (void)viewDidChangeEffectiveAppearance {
    [super viewDidChangeEffectiveAppearance];
    self.needsDisplay = YES;
}

#pragma mark Drawing

- (void)drawDashedRect:(NSRect)r color:(NSColor *)color fill:(NSColor *)fill {
    NSBezierPath *path = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(r, 1, 1) xRadius:9 yRadius:9];
    if (fill) {
        [fill setFill];
        [path fill];
    }
    CGFloat dash[] = {4, 3};
    [path setLineDash:dash count:2 phase:0];
    path.lineWidth = 1.5;
    [color setStroke];
    [path stroke];
}

- (void)drawChevronAt:(CGFloat)along direction:(CGFloat)direction enabled:(BOOL)enabled {
    CGFloat mid = _height / 2, tip = direction * 3;
    NSBezierPath *path = [NSBezierPath bezierPath];
    [path moveToPoint:[self viewRect:NSMakeRect(along - tip, mid + 6, 0, 0)].origin];
    [path lineToPoint:[self viewRect:NSMakeRect(along + tip, mid, 0, 0)].origin];
    [path lineToPoint:[self viewRect:NSMakeRect(along - tip, mid - 6, 0, 0)].origin];
    path.lineWidth = 2;
    path.lineCapStyle = NSLineCapStyleRound;
    path.lineJoinStyle = NSLineJoinStyleRound;
    [(enabled ? NSColor.labelColor : NSColor.quaternaryLabelColor) setStroke];
    [path stroke];
}

- (void)drawRect:(NSRect)dirty {
    NSRect bounds = self.bounds;
    NSBezierPath *bg = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(bounds, 0.5, 0.5) xRadius:kRadius yRadius:kRadius];
    [[NSColor.windowBackgroundColor colorWithAlphaComponent:0.88] setFill];
    [bg fill];
    [NSColor.separatorColor setStroke];
    bg.lineWidth = 1;
    [bg stroke];

    NSRect viewport = [self viewportRect];
    [NSGraphicsContext saveGraphicsState];
    NSRectClip(viewport);
    NSRect visible = NSIntersectionRect(viewport, dirty);
    for (NSUInteger i = 0; i < _paths.count; i++) {
        CGFloat start = dock_item_x(&_strip, i);
        if (!NSIntersectsRect([self viewRect:NSMakeRect(start, 0, _strip.pitch, _height)], visible)) continue;
        NSRect logical = ZDStripIcon(&_strip, start);
        NSRect iconRect = [self viewRect:logical];
        NSString *path = _paths[i];
        BOOL dim = [_dragPath isEqualToString:path] || (_pressInside && [_pressPath isEqualToString:path]);
        [[self iconForPath:path] drawInRect:iconRect fromRect:NSZeroRect operation:NSCompositingOperationSourceOver
                                 fraction:(dim ? 0.45 : 1) respectFlipped:YES hints:nil];
        if ([_running containsIndex:i]) {
            [NSColor.labelColor setFill];
            NSRect dot = [self viewRect:NSMakeRect(round(NSMidX(logical)) - 2, 3, 4, 4)];
            [[NSBezierPath bezierPathWithOvalInRect:dot] fill];
        }
    }
    if (!_pinned) {
        NSRect r = [self placeholderRect];
        [self drawDashedRect:r color:(_hoverGap >= 0 ? NSColor.controlAccentColor : NSColor.secondaryLabelColor) fill:nil];
        BOOL empty = _paths.count == 0;
        NSString *text = empty ? (ZDVertical(_dockEdge) ? @"Drop apps" : kEmptyHint) : @"+";
        NSDictionary *attrs = @{
            NSFontAttributeName: [NSFont systemFontOfSize:empty ? 11 : round(_strip.icon * 0.5)],
            NSForegroundColorAttributeName: NSColor.secondaryLabelColor
        };
        NSSize size = [text sizeWithAttributes:attrs];
        [text drawAtPoint:NSMakePoint(round(NSMidX(r) - size.width / 2), round(NSMidY(r) - size.height / 2)) withAttributes:attrs];
    }
    CGFloat offset = _strip.edge - _strip.scroll;
    if (_paths.count > _pinned) {
        [NSColor.secondaryLabelColor setFill];
        NSRectFill([self viewRect:NSMakeRect(round(_strip.pin_end + kDividerW / 2 + offset), kDotArea - 2, 1, _strip.icon + 4)]);
    }
    if (_hoverGap >= 0 && _pinned) {
        [NSColor.controlAccentColor setFill];
        NSRectFill([self viewRect:NSMakeRect(round(kPadH + MIN((NSUInteger)_hoverGap, _pinned) * _strip.pitch + offset) - 1, kDotArea - 2, 2, _strip.icon + 4)]);
    }
    [NSGraphicsContext restoreGraphicsState];

    if (_strip.edge > 0) {
        [self drawChevronAt:_strip.edge / 2 direction:-1 enabled:_strip.scroll > 0.5];
        [self drawChevronAt:_strip.width - _strip.edge / 2 direction:1 enabled:_strip.scroll < _strip.max_scroll - 0.5];
    }
}

#pragma mark Tooltips and accessibility

- (void)updateToolTips {
    [self removeAllToolTips];
    NSRect viewport = [self viewportRect];
    if (!_pinned) [self addToolTipRect:NSIntersectionRect([self placeholderRect], viewport) owner:self userData:NULL];
    for (NSUInteger i = 0; i < _paths.count; i++) {
        NSRect r = NSIntersectionRect([self slotRect:i], viewport);
        if (!NSIsEmptyRect(r)) [self addToolTipRect:r owner:self userData:NULL];
    }
}

- (NSString *)view:(NSView *)view stringForToolTip:(NSToolTipTag)tag point:(NSPoint)point userData:(void *)data {
    size_t i = dock_hit(&_strip, [self along:point]);
    if (i != SIZE_MAX) return [NSString stringWithFormat:@"%@\n%@", [self titleForIndex:i], [self statusForIndex:i]];
    return !_pinned && NSPointInRect(point, [self placeholderRect]) ? @"Drop applications here to pin them" : @"";
}

- (BOOL)isAccessibilityElement { return YES; }
- (NSAccessibilityRole)accessibilityRole { return NSAccessibilityListRole; }
- (NSString *)accessibilityLabel { return @"Zig Dock"; }

- (NSArray *)accessibilityChildren {
    if (!_axChildren) {
        NSMutableArray<ZDAXItem *> *items = [NSMutableArray arrayWithCapacity:_paths.count];
        for (NSUInteger i = 0; i < _paths.count; i++) {
            if (!_paths[i].length) continue;
            ZDAXItem *item = [ZDAXItem new];
            item.path = _paths[i];
            item.label = [self titleForIndex:i];
            item.help = [self statusForIndex:i];
            item.bar = self;
            [items addObject:item];
        }
        _axChildren = items;
    }
    return _axChildren;
}

#pragma mark Mouse

- (void)mouseDown:(NSEvent *)event {
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    if (event.modifierFlags & NSEventModifierFlagControl) {
        NSMenu *menu = [self menuForEvent:event];
        if (menu) [NSMenu popUpContextMenu:menu withEvent:event forView:self];
        return;
    }
    CGFloat along = [self along:p];
    if (_strip.edge > 0 && (along < _strip.edge || along >= _strip.width - _strip.edge)) {
        CGFloat page = MAX(_strip.width - 2 * _strip.edge - _strip.pitch, _strip.pitch);
        [self scrollBy:along < _strip.edge ? -page : page];
        return;
    }
    _pressPath = [self pathAtPoint:p];
    _pressPoint = p;
    _pressInside = _pressPath != nil;
    if (_pressPath) {
        [_visibility interactionChanged];
        self.needsDisplay = YES;
    }
}

- (void)mouseDragged:(NSEvent *)event {
    if (!_pressPath || _dragPath) return;
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    if (hypot(p.x - _pressPoint.x, p.y - _pressPoint.y) >= kDragThreshold) {
        [self beginItemDrag:_pressPath event:event];
        return;
    }
    BOOL inside = [[self pathAtPoint:p] isEqualToString:_pressPath];
    if (inside != _pressInside) {
        _pressInside = inside;
        self.needsDisplay = YES;
    }
}

- (void)mouseUp:(NSEvent *)event {
    NSString *path = _pressPath;
    if (!path) {
        [_visibility interactionChanged];
        return;
    }
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    BOOL inside = [[self pathAtPoint:p] isEqualToString:path];
    _pressPath = nil;
    _pressInside = NO;
    self.needsDisplay = YES;
    if (inside) [self openPath:path];
    else [_visibility interactionChanged];
}

- (void)scrollWheel:(NSEvent *)event {
    if (_strip.edge <= 0) {
        [super scrollWheel:event];
        return;
    }
    CGFloat dx = event.scrollingDeltaX, dy = event.scrollingDeltaY;
    CGFloat delta = fabs(dx) >= fabs(dy) ? dx : dy;
    if (!event.hasPreciseScrollingDeltas) delta *= 8;
    [self scrollBy:-delta];
}

#pragma mark Context menu

- (NSMenuItem *)addItem:(NSString *)title action:(SEL)action path:(NSString *)path to:(NSMenu *)menu {
    NSMenuItem *item = [menu addItemWithTitle:title action:action keyEquivalent:@""];
    item.target = self;
    item.representedObject = path;
    return item;
}

- (NSMenu *)menuForPath:(NSString *)path {
    NSUInteger idx = path.length ? [_paths indexOfObject:path] : NSNotFound;
    if (idx == NSNotFound) return nil;
    NSString *title = [self titleForIndex:idx];
    NSMenu *menu = [[NSMenu alloc] initWithTitle:title];
    menu.delegate = self;
    menu.autoenablesItems = NO;
    [menu addItemWithTitle:title action:NULL keyEquivalent:@""].enabled = NO;
    [menu addItem:NSMenuItem.separatorItem];
    BOOL running = [_running containsIndex:idx];
    [self addItem:(running ? @"Show" : @"Open") action:@selector(openFromMenu:) path:path to:menu];
    [self addItem:@"Show in Finder" action:@selector(revealFromMenu:) path:path to:menu];
    [menu addItem:NSMenuItem.separatorItem];
    if (idx < _pinned)
        [self addItem:@"Remove from Dock" action:@selector(unpinFromMenu:) path:path to:menu];
    else
        [self addItem:@"Keep in Dock" action:@selector(pinFromMenu:) path:path to:menu];
    if (running) {
        // Hold the exact instance for this menu. A relaunch or a change in
        // the preferred instance must never redirect a destructive action.
        uintptr_t token = dock_preferred_token(path.fileSystemRepresentation);
        if (token) {
            [menu addItem:NSMenuItem.separatorItem];
            NSMenuItem *quit = [menu addItemWithTitle:@"Force Quit…" action:@selector(forceQuitFromMenu:) keyEquivalent:@""];
            quit.target = self;
            quit.representedObject = (__bridge NSRunningApplication *)(void *)token;
        }
    }
    return menu;
}

- (void)menuWillOpen:(NSMenu *)menu {
    _contextMenuOpen = YES;
    [_visibility interactionChanged];
}

- (void)menuDidClose:(NSMenu *)menu {
    _contextMenuOpen = NO;
    [_visibility interactionChanged];
}

- (NSMenu *)menuForEvent:(NSEvent *)event {
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    return [self menuForPath:[self pathAtPoint:p]];
}

- (void)showMenuForPath:(NSString *)path {
    NSMenu *menu = [self menuForPath:path];
    NSUInteger idx = [_paths indexOfObject:path];
    if (!menu || idx == NSNotFound) return;
    NSRect r = [self iconRect:idx];
    [menu popUpMenuPositioningItem:nil atLocation:NSMakePoint(NSMinX(r), NSMaxY(r)) inView:self];
}

- (void)openFromMenu:(NSMenuItem *)sender {
    [self openPath:sender.representedObject];
}

- (void)revealFromMenu:(NSMenuItem *)sender {
    NSString *path = sender.representedObject;
    if (!path.length) return;
    [NSWorkspace.sharedWorkspace activateFileViewerSelectingURLs:@[[NSURL fileURLWithPath:path]]];
    [_visibility dismiss];
}

- (void)forceQuitFromMenu:(NSMenuItem *)sender {
    NSRunningApplication *app = sender.representedObject;
    [_visibility dismiss];
    if (app.terminated || app.activationPolicy != NSApplicationActivationPolicyRegular) return;

    NSAlert *alert = [NSAlert new];
    alert.messageText = [NSString stringWithFormat:@"Force Quit “%@”?", sender.menu.title];
    alert.informativeText = @"You will lose any unsaved changes in this app.";
    alert.icon = app.icon;
    [alert addButtonWithTitle:@"Cancel"];
    [alert addButtonWithTitle:@"Force Quit"].hasDestructiveAction = YES;
    if ([alert runModal] != NSAlertSecondButtonReturn) return;
    if (!app.terminated && app.activationPolicy == NSApplicationActivationPolicyRegular && ![app forceTerminate])
        NSBeep();
}

- (void)pinFromMenu:(NSMenuItem *)sender {
    NSString *path = sender.representedObject;
    if (!path.length) return;
    if (!dock_pin(path.fileSystemRepresentation, dock_pinned_count())) NSBeep();
}

- (void)unpinFromMenu:(NSMenuItem *)sender {
    NSString *path = sender.representedObject;
    if (!path.length) return;
    if (!dock_unpin(path.fileSystemRepresentation)) NSBeep();
}

#pragma mark Drag source (internal reorder, pin, drag-away unpin)

- (void)beginItemDrag:(NSString *)path event:(NSEvent *)event {
    NSUInteger idx = [_paths indexOfObject:path];
    if (idx == NSNotFound) return;
    NSImage *image = [self iconForPath:path];
    NSPasteboardItem *pbItem = [NSPasteboardItem new];
    [pbItem setString:path forType:ZDItemType];
    NSDraggingItem *item = [[NSDraggingItem alloc] initWithPasteboardWriter:pbItem];
    [item setDraggingFrame:[self iconRect:idx] contents:image];

    _pressPath = nil;
    _pressInside = NO;
    _dragPath = path;
    _dragImage = image;
    _dragArmed = NO;
    _dropHandled = NO;
    NSDraggingSession *session = [self beginDraggingSessionWithItems:@[item] event:event source:self];
    session.animatesToStartingPositionsOnCancelOrFail = YES;
    self.needsDisplay = YES;
}

- (NSDragOperation)draggingSession:(NSDraggingSession *)session sourceOperationMaskForDraggingContext:(NSDraggingContext)context {
    return context == NSDraggingContextWithinApplication ? NSDragOperationMove : NSDragOperationNone;
}

- (BOOL)ignoreModifierKeysForDraggingSession:(NSDraggingSession *)session {
    return YES;
}

- (BOOL)isAwayFromBar:(NSPoint)screenPoint {
    NSRect zone = NSInsetRect(self.window.frame, -kArmMargin, -kArmMargin);
    return !NSPointInRect(screenPoint, zone);
}

- (void)draggingSession:(NSDraggingSession *)session movedToPoint:(NSPoint)screenPoint {
    BOOL armed = _dragPath && [self isPinned:_dragPath] && [self isAwayFromBar:screenPoint];
    if (armed == _dragArmed) return;
    _dragArmed = armed;
    // No slide-back once removal is armed; it would contradict the drop.
    session.animatesToStartingPositionsOnCancelOrFail = !armed;
    NSImage *base = _dragImage;
    if (!base) return;
    NSImage *image = base;
    if (armed) {
        image = [NSImage imageWithSize:base.size flipped:NO drawingHandler:^BOOL(NSRect r) {
            [base drawInRect:r fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:0.4];
            return YES;
        }];
    }
    [session enumerateDraggingItemsWithOptions:0 forView:self classes:@[NSPasteboardItem.class] searchOptions:@{} usingBlock:^(NSDraggingItem *item, NSInteger i, BOOL *stop) {
        [item setDraggingFrame:item.draggingFrame contents:image];
    }];
}

- (void)draggingSession:(NSDraggingSession *)session endedAtPoint:(NSPoint)screenPoint operation:(NSDragOperation)operation {
    NSString *path = _dragPath;
    BOOL remove = NO;
    if (path && !_dropHandled && operation == NSDragOperationNone && _dragArmed &&
        [self isPinned:path] && [self isAwayFromBar:screenPoint]) {
        // Esc cancels with the button still held; a real drop releases it.
        NSEvent *event = NSApp.currentEvent;
        BOOL escaped = event.type == NSEventTypeKeyDown && event.keyCode == kEscapeKeyCode;
        BOOL released = event.type == NSEventTypeLeftMouseUp || ([NSEvent pressedMouseButtons] & 1) == 0;
        remove = !escaped && released;
    }
    _dragPath = nil;
    _dragImage = nil;
    _dragArmed = NO;
    _dropHandled = NO;
    _hoverGap = -1;
    if (remove && !dock_unpin(path.fileSystemRepresentation)) NSBeep();
    [_visibility interactionChanged];
    self.needsDisplay = YES;
}

#pragma mark Drop destination (Finder apps and internal items)

- (BOOL)isInternalDrag:(id<NSDraggingInfo>)info {
    return info.draggingSource == self && _dragPath &&
           [info.draggingPasteboard availableTypeFromArray:@[ZDItemType]] != nil;
}

- (NSArray<NSString *> *)appPathsFromInfo:(id<NSDraggingInfo>)info {
    NSArray<NSURL *> *urls = [info.draggingPasteboard readObjectsForClasses:@[NSURL.class]
                                                                    options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
    NSMutableOrderedSet<NSString *> *paths = [NSMutableOrderedSet orderedSet];
    for (NSURL *url in urls) {
        NSString *path = dockCanonicalAppPath(url);
        if (path.length) [paths addObject:path];
    }
    return paths.array;
}

- (void)autoscrollAt:(NSPoint)p {
    if (_strip.edge <= 0) return;
    CGFloat along = [self along:p];
    if (along < 2 * _strip.edge) [self scrollBy:-kAutoScrollStep];
    else if (along > _strip.width - 2 * _strip.edge) [self scrollBy:kAutoScrollStep];
}

- (NSDragOperation)updateDrag:(id<NSDraggingInfo>)info {
    NSPoint p = [self convertPoint:info.draggingLocation fromView:nil];
    NSDragOperation op = NSDragOperationNone;
    if ([self isInternalDrag:info]) {
        // A running-only item dropped back among running items stays unpinned.
        BOOL runningOnly = !_dragPath || ![self isPinned:_dragPath];
        if (!(runningOnly && [self pointIsPastPins:p])) op = NSDragOperationMove;
    } else if (_extPaths.count) {
        NSDragOperation mask = info.draggingSourceOperationMask;
        if (mask & NSDragOperationLink) op = NSDragOperationLink;
        else if (mask & NSDragOperationCopy) op = NSDragOperationCopy;
        else if (mask & NSDragOperationGeneric) op = NSDragOperationGeneric;
    }
    if (op == NSDragOperationNone) {
        [self setHoverGap:-1];
        return op;
    }
    [self autoscrollAt:p];
    [self setHoverGap:(NSInteger)dock_gap(&_strip, [self along:p])];
    return op;
}

- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)info {
    _extPaths = [self isInternalDrag:info] ? nil : [self appPathsFromInfo:info];
    return [self updateDrag:info];
}

- (NSDragOperation)draggingUpdated:(id<NSDraggingInfo>)info {
    return [self updateDrag:info];
}

- (void)draggingExited:(id<NSDraggingInfo>)info {
    _extPaths = nil;
    [self setHoverGap:-1];
}

- (BOOL)wantsPeriodicDraggingUpdates { return _strip.max_scroll > 0; }

- (BOOL)prepareForDragOperation:(id<NSDraggingInfo>)info {
    return _hoverGap >= 0;
}

- (BOOL)performDragOperation:(id<NSDraggingInfo>)info {
    NSPoint p = [self convertPoint:info.draggingLocation fromView:nil];
    size_t gap = dock_gap(&_strip, [self along:p]);
    BOOL ok = NO;
    if ([self isInternalDrag:info]) {
        _dropHandled = YES;
        NSString *path = _dragPath;
        ok = dock_pin(path.fileSystemRepresentation, gap);
    } else {
        NSArray<NSString *> *paths = _extPaths ?: [self appPathsFromInfo:info];
        for (NSString *path in paths) {
            const char *fs = path.fileSystemRepresentation;
            if (!dock_pin(fs, gap)) continue;
            ok = YES;
            // Keep multi-app drops in order after the one just placed.
            size_t pinned = dock_pinned_count();
            for (size_t i = 0; i < pinned; i++) {
                const char *q = dock_path_at(i);
                if (q && strcmp(q, fs) == 0) {
                    gap = i + 1;
                    break;
                }
            }
        }
    }
    [self setHoverGap:-1];
    _extPaths = nil;
    return ok;
}

- (void)concludeDragOperation:(id<NSDraggingInfo>)info {
    _extPaths = nil;
    [self setHoverGap:-1];
}

- (void)draggingEnded:(id<NSDraggingInfo>)info {
    _extPaths = nil;
    [self setHoverGap:-1];
}

@end

#pragma mark C entry points

static ZDPanel *gPanel;
static ZDBarView *gBar;

void dock_ui_start(void) {
    if (gPanel) return;
    NSRect frame = NSMakeRect(0, 0, kMaxIcon + kSlotPad + 2 * kPadH, kDotArea + kMaxIcon + kTopPad);
    ZDPanel *panel = [[ZDPanel alloc] initWithContentRect:frame
                                                styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                                  backing:NSBackingStoreBuffered
                                                    defer:YES];
    // Just above Apple's Dock level, below the menu bar and pop-up menus.
    panel.level = CGWindowLevelForKey(kCGDockWindowLevelKey) + 1;
    panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                               NSWindowCollectionBehaviorStationary |
                               NSWindowCollectionBehaviorIgnoresCycle |
                               NSWindowCollectionBehaviorFullScreenNone;
    panel.hidesOnDeactivate = NO;
    panel.becomesKeyOnlyIfNeeded = YES;
    panel.worksWhenModal = YES;
    panel.releasedWhenClosed = NO;
    panel.movable = NO;
    panel.opaque = NO;
    panel.backgroundColor = NSColor.clearColor;
    panel.hasShadow = YES;
    panel.animationBehavior = NSWindowAnimationBehaviorNone;
    panel.title = @"Zig Dock";

    ZDBarView *bar = [[ZDBarView alloc] initWithFrame:frame];
    panel.contentView = bar;
    gPanel = panel;
    gBar = bar;
    bar.visibility = [[ZDBarVisibility alloc] initWithBar:bar];
    bar.dockEdge = dockInstallPositionMenu();

    [NSNotificationCenter.defaultCenter addObserver:bar
                                           selector:@selector(screenParametersChanged:)
                                               name:NSApplicationDidChangeScreenParametersNotification
                                             object:nil];
    [bar reloadModel];
    bar.visibility.autoHides = dock_autohide_load();
}

bool dockBarPrepareDesktopChange(void) {
    if ([gBar usingBar]) return false;
    [gBar.visibility dismiss];
    return true;
}

bool dockBarAutoHides(void) { return gBar.visibility.autoHides; }
bool dockBarIsVisible(void) { return gPanel.visible; }
void dockBarToggleVisibility(void) { [gBar.visibility toggle]; }
NSRect dockBarFrame(DockEdge *edge) {
    *edge = gBar.dockEdge;
    return gPanel.frame;
}

void dockBarSetAutoHide(bool enabled) {
    gBar.visibility.autoHides = enabled;
    zdDesktopBarChanged(!enabled);
}
void dockBarSettingsTracking(bool tracking) {
    gBar.settingsTracking = tracking;
    [gBar.visibility interactionChanged];
}

void dockBarSetEdge(DockEdge edge) {
    if (gBar.dockEdge == edge) return;
    gBar.dockEdge = edge;
    [gBar refit];
    NSAccessibilityPostNotification(gBar, NSAccessibilityLayoutChangedNotification);
}

void dock_ui_reload(void) {
    [gBar reloadModel]; // no-op before dock_ui_start
}

NSImage *dockBarIcon(NSString *path) {
    return path.length ? [gBar iconForPath:path] : nil; // nil before dock_ui_start
}

NSString *dockBarName(NSString *path) {
    return path.length ? [gBar nameForPath:path] : nil;
}
