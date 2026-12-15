// One borderless, nonactivating, opaque black panel covering a whole display
// (including the menu bar) just above status items and below the Cmd-Tab HUD.
// It shows the live window aspect-fitted for a drag selection, then only the
// selected region aspect-fitted to the display. Mouse input never reaches the
// browser, which stays key and keeps its keyboard and playback controls.
// The view hosts its own layer tree: one clip layer and the single display
// layer positioned by a transform, never an enlarged bitmap.
#import <AppKit/AppKit.h>
#import <AVFoundation/AVFoundation.h>
#import <Carbon/Carbon.h>
#import <QuartzCore/QuartzCore.h>
#include "video.h"

#if !__has_feature(objc_arc)
#error "video_panel.m must be compiled with -fobjc-arc"
#endif

static NSString *const kInstructions = @"Drag around the video \u2022 Esc to exit";
static const CGFloat kHintFont = 15;
static const CGFloat kHintPad = 10;
static const CGFloat kHintMargin = 48;

static CGRect ZDCGRect(ZDVideoRect r) { return CGRectMake(r.x, r.y, r.width, r.height); }

static ZDVideoRect ZDVideoRectFromCG(CGRect r) { return (ZDVideoRect){ r.origin.x, r.origin.y, r.size.width, r.size.height }; }

@interface ZDVideoPanel : NSPanel
@property (nonatomic) BOOL acceptsKey; // only when Escape could not be reserved
@end

@implementation ZDVideoPanel
- (BOOL)canBecomeKeyWindow { return self.acceptsKey; }
- (BOOL)canBecomeMainWindow { return NO; }
- (void)cancelOperation:(id)sender { zdVideoExit(); }
@end

@interface ZDVideoView : NSView
- (instancetype)initWithFrame:(NSRect)frame display:(AVSampleBufferDisplayLayer *)display sample:(CGSize)sample scale:(CGFloat)scale;
@end

@implementation ZDVideoView {
    CALayer *_clip, *_outline;
    CATextLayer *_hint;
    AVSampleBufferDisplayLayer *_display;
    CGSize _sample;
    ZDVideoRect _preview;
    NSPoint _anchor;
    BOOL _dragging, _presenting;
}

- (instancetype)initWithFrame:(NSRect)frame display:(AVSampleBufferDisplayLayer *)display sample:(CGSize)sample scale:(CGFloat)scale {
    if (!(self = [super initWithFrame:frame])) return nil;
    _display = display;
    _sample = sample;

    // Layer-hosting: set the layer before wantsLayer. Unflipped, like the view.
    CALayer *root = [CALayer layer];
    root.backgroundColor = CGColorGetConstantColor(kCGColorBlack);
    root.actions = @{ @"sublayers": [NSNull null] };
    self.layer = root;
    self.wantsLayer = YES;

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _clip = [CALayer layer];
    _clip.masksToBounds = YES;
    _clip.anchorPoint = CGPointZero;
    display.anchorPoint = CGPointZero;
    display.position = CGPointZero;
    display.bounds = CGRectMake(0, 0, sample.width, sample.height);
    display.videoGravity = AVLayerVideoGravityResize;
    [_clip addSublayer:display];
    [root addSublayer:_clip];

    _outline = [CALayer layer];
    _outline.borderColor = CGColorGetConstantColor(kCGColorWhite);
    _outline.borderWidth = 2;
    _outline.hidden = YES;
    [root addSublayer:_outline];

    NSFont *font = [NSFont systemFontOfSize:kHintFont weight:NSFontWeightMedium];
    NSDictionary *attributes = @{ NSFontAttributeName: font, NSForegroundColorAttributeName: NSColor.whiteColor };
    NSAttributedString *text = [[NSAttributedString alloc] initWithString:kInstructions attributes:attributes];
    NSSize textSize = text.size;
    _hint = [CATextLayer layer];
    _hint.string = text;
    _hint.alignmentMode = kCAAlignmentCenter;
    _hint.contentsScale = scale;
    _hint.backgroundColor = [NSColor colorWithWhite:0 alpha:0.7].CGColor;
    _hint.cornerRadius = 8;
    CGFloat width = ceil(textSize.width) + 2 * kHintPad, height = ceil(textSize.height) + kHintPad;
    _hint.frame = CGRectMake(round((NSWidth(frame) - width) / 2), NSHeight(frame) - kHintMargin - height, width, height);
    [root addSublayer:_hint];
    [CATransaction commit];

    [self addTrackingArea:[[NSTrackingArea alloc] initWithRect:NSZeroRect
        options:NSTrackingActiveAlways | NSTrackingInVisibleRect | NSTrackingMouseMoved | NSTrackingMouseEnteredAndExited
          owner:self userInfo:nil]];
    _preview = [self applyCrop:(ZDVideoRect){ 0, 0, 1, 1 }];
    return self;
}

- (BOOL)isFlipped { return NO; }
- (BOOL)isOpaque { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)event { return YES; }
- (BOOL)acceptsFirstResponder { return YES; }

// Returns where the crop now sits; zero rect (and no change) when invalid.
- (ZDVideoRect)applyCrop:(ZDVideoRect)crop {
    ZDVideoLayout layout = zd_video_layout(crop, _sample.width, _sample.height, ZDVideoRectFromCG(self.bounds));
    if (layout.clip.width <= 0 || layout.clip.height <= 0) return (ZDVideoRect){ 0, 0, 0, 0 };
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _clip.frame = ZDCGRect(layout.clip);
    _display.affineTransform = CGAffineTransformMake(layout.scale_x, 0, 0, layout.scale_y, layout.offset_x, layout.offset_y);
    [CATransaction commit];
    return layout.clip;
}

- (NSPoint)clampedPoint:(NSEvent *)event {
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    p.x = MIN(MAX(p.x, _preview.x), _preview.x + _preview.width);
    p.y = MIN(MAX(p.y, _preview.y), _preview.y + _preview.height);
    return p;
}

- (void)outlineTo:(NSPoint)p {
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _outline.frame = CGRectMake(MIN(_anchor.x, p.x), MIN(_anchor.y, p.y), fabs(p.x - _anchor.x), fabs(p.y - _anchor.y));
    _outline.hidden = NO;
    [CATransaction commit];
}

- (void)mouseDown:(NSEvent *)event {
    if (_presenting) { zdVideoExit(); return; }
    _anchor = [self clampedPoint:event];
    _dragging = YES;
    [self outlineTo:_anchor];
}

- (void)mouseDragged:(NSEvent *)event {
    if (_dragging) [self outlineTo:[self clampedPoint:event]];
}

- (void)mouseUp:(NSEvent *)event {
    if (!_dragging) return;
    _dragging = NO;
    NSPoint end = [self clampedPoint:event];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _outline.hidden = YES;
    [CATransaction commit];
    ZDVideoRect crop = zd_video_crop(_preview, _anchor.x, _anchor.y, end.x, end.y);
    if (crop.width <= 0 || crop.height <= 0) return; // too small: keep selecting
    if ([self applyCrop:crop].width <= 0) return;
    _presenting = YES;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _hint.hidden = YES;
    [CATransaction commit];
    [NSCursor setHiddenUntilMouseMoves:YES];
    zdVideoPresenting();
}

- (void)mouseMoved:(NSEvent *)event {
    if (!_presenting) [NSCursor.crosshairCursor set];
}

- (void)mouseEntered:(NSEvent *)event {
    if (!_presenting) [NSCursor.crosshairCursor set];
}

- (void)keyDown:(NSEvent *)event {
    if (event.keyCode == kVK_Escape) zdVideoExit();
    else [super keyDown:event];
}

@end

#pragma mark Escape reservation

// Bare Escape is reserved only while the panel is visible, never during picking.
enum { ZDVideoKeySignature = 'ZDve', ZDVideoEscapeID = 1 };
static EventHandlerRef gEscapeHandler;
static EventHotKeyRef gEscapeKey;

static OSStatus ZDEscapePressed(EventHandlerCallRef next, EventRef event, void *context) {
    EventHotKeyID id;
    if (GetEventParameter(event, kEventParamDirectObject, typeEventHotKeyID, NULL, sizeof id, NULL, &id) != noErr ||
        id.signature != ZDVideoKeySignature || id.id != ZDVideoEscapeID) return eventNotHandledErr;
    // Leave the Carbon callback before its handler is removed.
    dispatch_async(dispatch_get_main_queue(), ^{ zdVideoExit(); });
    return noErr;
}

static void ZDReleaseEscape(void) {
    if (gEscapeKey) UnregisterEventHotKey(gEscapeKey);
    gEscapeKey = NULL;
    if (gEscapeHandler) RemoveEventHandler(gEscapeHandler);
    gEscapeHandler = NULL;
}

static bool ZDReserveEscape(void) {
    const EventTypeSpec pressed = { kEventClassKeyboard, kEventHotKeyPressed };
    EventHotKeyID id = { ZDVideoKeySignature, ZDVideoEscapeID };
    OSStatus err = InstallApplicationEventHandler(ZDEscapePressed, 1, &pressed, NULL, &gEscapeHandler);
    if (!err) err = RegisterEventHotKey(kVK_Escape, 0, id, GetApplicationEventTarget(), kEventHotKeyExclusive, &gEscapeKey);
    if (!err) return true;
    NSLog(@"ZigDock Video: cannot reserve Escape (OSStatus %d); handling it in the video panel instead", (int)err);
    ZDReleaseEscape();
    return false;
}

#pragma mark Panel lifetime

static ZDVideoPanel *gPanel;

static NSScreen *ZDPointerScreen(void) {
    NSPoint pointer = NSEvent.mouseLocation;
    for (NSScreen *screen in NSScreen.screens)
        if (NSPointInRect(pointer, screen.frame)) return screen;
    return NSScreen.mainScreen ?: NSScreen.screens.firstObject;
}

bool zdVideoPanelOpen(AVSampleBufferDisplayLayer *display, CGSize sample) {
    if (gPanel) return true;
    NSScreen *screen = ZDPointerScreen();
    if (!screen || sample.width <= 0 || sample.height <= 0) return false;
    NSRect frame = screen.frame;
    ZDVideoPanel *panel = [[ZDVideoPanel alloc] initWithContentRect:frame
                                                          styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                                            backing:NSBackingStoreBuffered
                                                              defer:NO];
    panel.level = CGWindowLevelForKey(kCGStatusWindowLevelKey) + 1;
    panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                               NSWindowCollectionBehaviorFullScreenAuxiliary |
                               NSWindowCollectionBehaviorStationary |
                               NSWindowCollectionBehaviorIgnoresCycle;
    panel.acceptsMouseMovedEvents = YES;
    panel.hidesOnDeactivate = NO;
    panel.releasedWhenClosed = NO;
    panel.movable = NO;
    panel.opaque = YES;
    panel.backgroundColor = NSColor.blackColor;
    panel.hasShadow = NO;
    panel.animationBehavior = NSWindowAnimationBehaviorNone;
    panel.title = @"ZigDock Video";
    ZDVideoView *view = [[ZDVideoView alloc] initWithFrame:NSMakeRect(0, 0, NSWidth(frame), NSHeight(frame))
                                                   display:display sample:sample scale:screen.backingScaleFactor];
    panel.contentView = view;
    [panel setFrame:frame display:NO];
    gPanel = panel;
    panel.acceptsKey = !ZDReserveEscape();
    [panel orderFrontRegardless];
    if (panel.acceptsKey) {
        [panel makeKeyWindow];
        [panel makeFirstResponder:view];
    }
    [NSCursor.crosshairCursor set];
    return true;
}

void zdVideoPanelClose(void) {
    ZDReleaseEscape();
    if (!gPanel) return;
    ZDVideoPanel *panel = gPanel;
    gPanel = nil;
    [panel orderOut:nil];
    panel.contentView = nil; // detaches the display layer before the renderer is flushed
    [NSCursor setHiddenUntilMouseMoves:NO];
    [NSCursor.arrowCursor set];
}
