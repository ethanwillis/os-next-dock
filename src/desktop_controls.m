#import "desktops.h"
#import <Carbon/Carbon.h>

// These registrations have a separate lifetime from both Cmd-Tab backends.
// ID n switches; 10+n sends the focused window. ANSI digits aren't consecutive.
enum { ZDDesktopSignature = 'ZDws', ZDVideo = 20 };
static const UInt32 digits[] = { kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4,
    kVK_ANSI_5, kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9 };
static EventHandlerRef handler;
static EventHotKeyRef keys[ZDVideo + 1];
static bool held[ZDVideo + 1];

static void runAction(UInt32 action) {
    // Never wait on a foreign window or a menu's tracking loop in a hotkey callback.
    dispatch_async(dispatch_get_main_queue(), ^{
        if (action == ZDVideo) zdVideoToggle();
        else zdDesktopRequest(action % 10, action > 10);
    });
}

static OSStatus desktopKey(EventHandlerCallRef next, EventRef event, void *context) {
    EventHotKeyID key;
    if (GetEventParameter(event, kEventParamDirectObject, typeEventHotKeyID, NULL,
            sizeof key, NULL, &key) != noErr || key.signature != ZDDesktopSignature ||
        key.id > ZDVideo || !keys[key.id]) return eventNotHandledErr;
    bool down = GetEventKind(event) == kEventHotKeyPressed;
    if (down && !held[key.id]) runAction(key.id);
    held[key.id] = down;
    return noErr;
}

static void bindDesktopKey(UInt32 action, UInt32 code, UInt32 extra, bool enabled) {
    if (!enabled) {
        if (keys[action]) UnregisterEventHotKey(keys[action]);
        keys[action] = NULL;
        held[action] = false;
    } else if (!keys[action]) {
        EventHotKeyID key = { ZDDesktopSignature, action };
        OSStatus err = RegisterEventHotKey(code, controlKey | optionKey | extra, key,
            GetApplicationEventTarget(), kEventHotKeyExclusive, &keys[action]);
        if (err) NSLog(@"ZigDock: shortcut %u unavailable (OSStatus %d); use the Dock menu", (unsigned)action, (int)err);
    }
}

void zdDesktopKeys(bool desktops, bool video) {
    if (!handler && (desktops || video)) {
        const EventTypeSpec events[] = {
            { kEventClassKeyboard, kEventHotKeyPressed }, { kEventClassKeyboard, kEventHotKeyReleased }
        };
        OSStatus err = InstallApplicationEventHandler(desktopKey, 2, events, NULL, &handler);
        if (err) { NSLog(@"ZigDock: desktop shortcut handler unavailable (OSStatus %d)", (int)err); return; }
    }
    for (UInt32 i = 0; i < 9; i++) {
        bindDesktopKey(i + 1, digits[i], 0, desktops);
        bindDesktopKey(i + 11, digits[i], shiftKey, desktops);
    }
    bindDesktopKey(ZDVideo, kVK_ANSI_F, cmdKey, video);
    if (!desktops && !video && handler) { RemoveEventHandler(handler); handler = NULL; }
}

@interface ZDDesktopControls : NSObject
@end
static ZDDesktopControls *target;
static NSMenuItem *group, *enable, *switchTo, *moveTo, *gather, *recover, *video, *notice;

@implementation ZDDesktopControls
- (void)perform:(NSMenuItem *)sender { runAction((UInt32)sender.tag); }
- (void)toggle:(id)sender { dispatch_async(dispatch_get_main_queue(), ^{ zdDesktopToggle(); }); }
- (void)gather:(id)sender { dispatch_async(dispatch_get_main_queue(), ^{ zdDesktopGather(false); }); }
- (void)recover:(id)sender {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSAlert *alert = [NSAlert new];
        alert.messageText = @"Bring windows stranded in a screen corner to the primary display?";
        alert.informativeText = @"This gathers workspaces on 1 and centers windows left in the parking corner after an unexpected quit.";
        [alert addButtonWithTitle:@"Cancel"];
        [alert addButtonWithTitle:@"Recover Windows"];
        if ([alert runModal] == NSAlertSecondButtonReturn) zdDesktopGather(true);
    });
}
@end

static NSMenuItem *item(NSMenu *menu, NSString *name, SEL action) {
    NSMenuItem *entry = [menu addItemWithTitle:name action:action keyEquivalent:@""];
    entry.target = target;
    return entry;
}

void zdInstallDesktopMenu(NSMenu *menu) {
    target = [ZDDesktopControls new];
    [menu addItem:NSMenuItem.separatorItem];
    group = item(menu, @"Workspaces", NULL);
    NSMenu *sub = [[NSMenu alloc] initWithTitle:group.title];
    sub.autoenablesItems = NO;
    group.submenu = sub;
    enable = item(sub, @"Enable Workspaces", @selector(toggle:));
    notice = item(sub, @"", NULL);
    notice.enabled = NO;
    switchTo = item(sub, @"Switch to Workspace", NULL);
    moveTo = item(sub, @"Move Focused Window to", NULL);
    [sub addItem:NSMenuItem.separatorItem];
    gather = item(sub, @"Gather Windows on 1", @selector(gather:));
    recover = item(sub, @"Recover Corner Windows…", @selector(recover:));
    video = item(menu, @"Fullscreen Video…", @selector(perform:));
    video.tag = ZDVideo;
}

static void destinations(NSMenuItem *parent, bool send, uint8_t active, bool available) {
    parent.enabled = available;
    if (!available) { parent.submenu = nil; return; }
    if (!parent.submenu) {
        NSMenu *sub = [[NSMenu alloc] initWithTitle:parent.title];
        sub.autoenablesItems = NO;
        for (int n = 1; n <= 9; n++) {
            int action = n + (send ? 10 : 0);
            NSString *name = [NSString stringWithFormat:@"Workspace %d%@", n, keys[action] ? @"" : @" (shortcut unavailable)"];
            NSMenuItem *entry = item(sub, name, @selector(perform:));
            entry.tag = action;
            if (keys[action]) {
                entry.keyEquivalent = [NSString stringWithFormat:@"%d", n];
                entry.keyEquivalentModifierMask = NSEventModifierFlagControl | NSEventModifierFlagOption |
                    (send ? NSEventModifierFlagShift : 0);
            }
        }
        parent.submenu = sub;
    }
    for (NSMenuItem *entry in parent.submenu.itemArray) {
        BOOL current = entry.tag % 10 == active;
        entry.state = !send && current ? NSControlStateValueOn : NSControlStateValueOff;
        entry.enabled = !send || !current;
    }
}

void zdUpdateDesktopMenu(void) {
    zdDesktopCheckAccess();
    uint8_t active = zdDesktopCurrent();
    bool idle = !zdDesktopBusy(), failed = zdDesktopNeedsRestore();
    group.title = active ? [NSString stringWithFormat:@"Workspaces — %u", active] : @"Workspaces";
    enable.state = active ? NSControlStateValueOn : NSControlStateValueOff;
    enable.enabled = idle && !failed;
    notice.hidden = !failed;
    if (failed) {
        group.title = @"Workspaces — Restore needed";
        notice.title = @"Could not restore all windows. Check Accessibility and choose Gather Windows on 1.";
    }
    destinations(switchTo, false, active, idle && active && !failed);
    destinations(moveTo, true, active, idle && active && !failed);
    gather.enabled = idle && (active || failed);
    recover.enabled = idle && active && !failed;
    bool available = zdVideoAvailable();
    video.enabled = zdVideoActive() || (available && idle);
    video.title = zdVideoActive() ? @"Exit Fullscreen Video" : !available ? @"Fullscreen Video (requires macOS 14 and viewer)" :
        keys[ZDVideo] ? @"Fullscreen Video…" : @"Fullscreen Video… (shortcut unavailable)";
    video.keyEquivalent = keys[ZDVideo] ? @"f" : @"";
    video.keyEquivalentModifierMask = NSEventModifierFlagControl | NSEventModifierFlagOption | NSEventModifierFlagCommand;
}
