#import <AppKit/AppKit.h>
#import "position.h"
#import "desktops.h"

// Index is the DockEdge value.
static NSString *const kEdgeTitles[] = {@"Bottom", @"Top", @"Left", @"Right"};
enum { kEdgeCount = sizeof kEdgeTitles / sizeof *kEdgeTitles };

@interface ZDPositionMenu : NSObject <NSMenuDelegate>
- (void)openSettings;
@end

// Process-lifetime objects: a released status item leaves the menu bar, and
// menu items do not retain their target.
static NSStatusItem *gItem;
static ZDPositionMenu *gTarget;
static NSMenu *gMenu;
static NSMenuItem *gVisibilityItem, *gAutoHideItem, *gFitAccessItem;
// Checkmarks go through this list, never through tags: separators, the header
// and the auto-hide items all carry tag 0, which is DockEdgeBottom.
static NSMenuItem *gEdgeItems[kEdgeCount];
static DockEdge gEdge;

// The click's meaning depends on the mode, so the hints do too.
static void describeButton(void) {
    NSStatusBarButton *button = gItem.button;
    if (dockBarAutoHides()) {
        button.toolTip = @"ZigDock — Click to show or hide the Dock. Right-click or Control-click for Dock settings.";
        button.accessibilityHelp = @"Shows or hides the Dock. Dock Settings includes position, auto-hide, workspaces and fullscreen video.";
    } else {
        button.toolTip = @"ZigDock — Click for Dock settings.";
        button.accessibilityHelp = @"Opens Dock settings, workspaces and fullscreen video.";
    }
}

// Right-click, Control-click or Option-click. Modifiers are read live so a
// stale event cannot change the meaning of an accessibility or keyboard press;
// a right-button event only counts while it is the click being handled.
static BOOL wantsSettings(void) {
    if (NSEvent.modifierFlags & (NSEventModifierFlagControl | NSEventModifierFlagOption)) return YES;
    NSEvent *event = NSApp.currentEvent;
    return event.type == NSEventTypeRightMouseUp && event.window == gItem.button.window &&
           NSProcessInfo.processInfo.systemUptime - event.timestamp < 1.0;
}

@implementation ZDPositionMenu

- (void)press:(id)sender {
    if (!dockBarAutoHides() || wantsSettings())
        [self openSettings];
    else
        dockBarToggleVisibility();
}

// The menu is attached only while open: with a permanent menu the status item
// would swallow the primary click.
- (void)openSettings {
    gItem.menu = gMenu;
    [gItem.button performClick:nil];
}

- (void)menuWillOpen:(NSMenu *)menu {
    dockBarSettingsTracking(true);
}

- (void)menuDidClose:(NSMenu *)menu {
    gItem.menu = nil;
    dockBarSettingsTracking(false);
}

// The bar can hide itself (launch, outside click, pointer exit) without telling
// the menu, so state is read from the bar each time the menu opens.
- (void)menuNeedsUpdate:(NSMenu *)menu {
    zdUpdateDesktopMenu();
    BOOL autoHides = dockBarAutoHides();
    BOOL visible = dockBarIsVisible();
    gVisibilityItem.hidden = !autoHides;
    gVisibilityItem.title = visible ? @"Hide Dock" : @"Show Dock";
    gVisibilityItem.tag = !visible; // what choosing it asks for
    gAutoHideItem.state = autoHides ? NSControlStateValueOn : NSControlStateValueOff;
    gFitAccessItem.hidden = autoHides;
    if (!autoHides) {
        ZDFittingState state = zdDesktopFitting();
        gFitAccessItem.enabled = state == ZDFitNeedsAccess;
        gFitAccessItem.title = state == ZDFitEnabled ? @"Window Fitting: On" :
                               state == ZDFitAnotherInstance ? @"Window Fitting: Close Other ZigDock" :
                               @"Allow Window Fitting…";
    }
    for (NSInteger edge = 0; edge < kEdgeCount; edge++)
        gEdgeItems[edge].state = edge == (NSInteger)gEdge ? NSControlStateValueOn : NSControlStateValueOff;
}

- (void)allowWindowFitting:(id)sender {
    zdDesktopBarChanged(true);
}

// Explicit direction: the bar may have changed while the menu was open.
- (void)setVisibility:(NSMenuItem *)sender {
    bool show = sender.tag != 0;
    if (dockBarAutoHides() && dockBarIsVisible() != show) dockBarToggleVisibility();
}

- (void)toggleAutoHide:(NSMenuItem *)sender {
    bool enabled = !dockBarAutoHides();
    // An unsaved mode would silently revert at the next launch: keep the
    // current one instead.
    if (!dock_autohide_save(enabled)) {
        NSBeep();
        return;
    }
    dockBarSetAutoHide(enabled);
    describeButton();
}

// Status-item menus deliver actions without activating the app or needing
// Accessibility permission.
- (void)choose:(NSMenuItem *)sender {
    DockEdge edge = (DockEdge)sender.tag;
    if (edge == gEdge) return;
    // An unsaved choice would silently revert at the next launch: keep the
    // previous checkmark and layout instead.
    if (!dock_position_save(edge)) {
        NSBeep();
        return;
    }
    gEdge = edge;
    dockBarSetEdge(edge);
}

@end

static NSMenuItem *addItem(NSString *title, SEL action) {
    NSMenuItem *entry = [gMenu addItemWithTitle:title action:action keyEquivalent:@""];
    entry.target = gTarget;
    return entry;
}

DockEdge dockInstallPositionMenu(void) {
    if (gItem) return gEdge;
    gEdge = dock_position_load();
    gTarget = [ZDPositionMenu new];

    gMenu = [[NSMenu alloc] initWithTitle:@"Dock Settings"];
    gMenu.autoenablesItems = NO;
    gMenu.delegate = gTarget;
    gVisibilityItem = addItem(@"Show Dock", @selector(setVisibility:));
    gAutoHideItem = addItem(@"Automatically Hide Dock", @selector(toggleAutoHide:));
    gFitAccessItem = addItem(@"Allow Window Fitting…", @selector(allowWindowFitting:));
    [gMenu addItem:NSMenuItem.separatorItem];
    if (@available(macOS 14.0, *)) {
        [gMenu addItem:[NSMenuItem sectionHeaderWithTitle:@"Position on Screen"]];
    } else {
        [gMenu addItemWithTitle:@"Position on Screen" action:NULL keyEquivalent:@""].enabled = NO;
    }
    for (NSInteger edge = 0; edge < kEdgeCount; edge++) {
        gEdgeItems[edge] = addItem(kEdgeTitles[edge], @selector(choose:));
        gEdgeItems[edge].tag = edge;
    }

    zdInstallDesktopMenu(gMenu);
    gItem = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
    // Keeps a Command-dragged position across relaunches and rebuilds of the
    // same bundle identifier.
    gItem.autosaveName = @"ZigDock";
    NSStatusBarButton *button = gItem.button;
    NSImage *glyph = [NSImage imageWithSystemSymbolName:@"dock.rectangle" accessibilityDescription:@"ZigDock"];
    if (glyph) {
        glyph.template = YES; // follows light/dark and highlighted menu-bar tinting
        button.image = glyph;
    } else {
        button.title = @"ZigDock";
    }
    button.accessibilityLabel = @"ZigDock";
    button.target = gTarget;
    button.action = @selector(press:);
    [button sendActionOn:NSEventMaskLeftMouseUp | NSEventMaskRightMouseUp];
    // VoiceOver lists this under Actions (VO-Command-Space); AXPress stays the click.
    button.accessibilityCustomActions = @[[[NSAccessibilityCustomAction alloc] initWithName:@"Dock Settings"
                                                                                    handler:^BOOL {
                                                                                        [gTarget openSettings];
                                                                                        return YES;
                                                                                    }]];
    // The bar applies the saved mode after this returns, inside dock_ui_start.
    dispatch_async(dispatch_get_main_queue(), ^{
        describeButton();
    });
    return gEdge;
}
