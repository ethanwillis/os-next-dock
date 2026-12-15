#import "dock.h"
#import <ApplicationServices/ApplicationServices.h>
#import <Carbon/Carbon.h>

static bool step(bool reverse) {
    if (!dock_switch_count()) return dock_switch_step(reverse, dock_front_token());
    dock_switch_sync_pointer();
    return dock_switch_step(reverse, 0);
}

static void releaseCommand(void) {
    if (!dock_switch_count()) return;
    dock_switch_sync_pointer(); // the final mouse-moved event may still be queued
    dock_switch_end(true);
}

// The permission-free backend receives registered chords, not the keyboard
// stream. Modifier notifications distinguish releasing Tab from releasing Command.
enum { ZDKeySignature = 'ZDck', ZDForward = 1, ZDBackward, ZDCancel, ZDShiftCancel };
static EventHandlerRef appKeys, backgroundModifiers;
static EventHotKeyRef cycleKeys[2], cancelKeys[2];
static bool cancelArmed, commandHeld;

static OSStatus bindKey(UInt32 key, bool shift, UInt32 action, EventHotKeyRef *ref) {
    EventHotKeyID id = { ZDKeySignature, action };
    return RegisterEventHotKey(key, cmdKey | (shift ? shiftKey : 0), id,
                               GetApplicationEventTarget(), kEventHotKeyExclusive, ref);
}

static void unbindKey(EventHotKeyRef *ref) {
    if (*ref) UnregisterEventHotKey(*ref);
    *ref = NULL;
}

void dock_keys_switching(bool open) {
    if (!cycleKeys[0] || cancelArmed == open) return;
    cancelArmed = open;
    for (unsigned i = 0; i < 2; i++) {
        if (!open) { unbindKey(&cancelKeys[i]); continue; }
        OSStatus err = bindKey(kVK_Escape, i != 0, i ? ZDShiftCancel : ZDCancel, &cancelKeys[i]);
        if (err) NSLog(@"ZigDock: cannot register %@Escape to cancel this switch (OSStatus %d)",
                       i ? @"Cmd-Shift-" : @"Cmd-", (int)err);
    }
}

static OSStatus registeredKey(EventHandlerCallRef next, EventRef event, void *context) {
    if (GetEventKind(event) == kEventRawKeyModifiersChanged) {
        UInt32 mods;
        if (GetEventParameter(event, kEventParamKeyModifiers, typeUInt32, NULL, sizeof mods, NULL, &mods) == noErr) {
            commandHeld = (mods & cmdKey) != 0;
            if (!commandHeld) releaseCommand();
        }
        return eventNotHandledErr; // modifier transitions always reach the focused app
    }
    EventHotKeyID id;
    if (GetEventParameter(event, kEventParamDirectObject, typeEventHotKeyID, NULL,
        sizeof id, NULL, &id) != noErr || id.signature != ZDKeySignature) return eventNotHandledErr;
    switch (id.id) {
        case ZDForward: case ZDBackward:
            // The monitor and the hotkey target are separate event streams.
            // A fast Command-up can arrive *before* the Tab notification.
            if (step(id.id == ZDBackward) && !commandHeld && !(NSEvent.modifierFlags & NSEventModifierFlagCommand))
                releaseCommand();
            break;
        case ZDCancel: case ZDShiftCancel: dock_switch_end(false); break;
        default: return eventNotHandledErr;
    }
    return noErr;
}

static void stopHotKeys(void) {
    dock_keys_switching(false);
    for (unsigned i = 0; i < 2; i++) unbindKey(&cycleKeys[i]);
    if (backgroundModifiers) { RemoveEventHandler(backgroundModifiers); backgroundModifiers = NULL; }
    if (appKeys) { RemoveEventHandler(appKeys); appKeys = NULL; }
}

static OSStatus startHotKeys(void) {
    const EventTypeSpec events[] = {
        { kEventClassKeyboard, kEventRawKeyModifiersChanged },
        { kEventClassKeyboard, kEventHotKeyPressed },
    };
    // The monitor target receives modifiers only when ZigDock is inactive;
    // the application target covers modifiers while active and both hotkeys.
    commandHeld = (NSEvent.modifierFlags & NSEventModifierFlagCommand) != 0;
    OSStatus err = InstallApplicationEventHandler(registeredKey, 2, events, NULL, &appKeys);
    if (!err) err = InstallEventHandler(GetEventMonitorTarget(), registeredKey, 1, events, NULL, &backgroundModifiers);
    if (!err) err = bindKey(kVK_Tab, false, ZDForward, &cycleKeys[0]);
    if (!err) err = bindKey(kVK_Tab, true, ZDBackward, &cycleKeys[1]);
    if (err) stopHotKeys(); // never keep half the shortcut pair or report it ready
    return err;
}

// A session filter can consume the shortcut before it reaches Apple's Dock.
// Never read characters, retain events, or record keystrokes. Ordinary typing
// needs no key-code lookup. The main run loop owns the tap and the Zig model.
static CFMachPortRef tap;
static CFRunLoopSourceRef source;
static bool tabDown, escapeDown;

static CGEventRef shortcut(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *context) {
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        tabDown = escapeDown = false;
        dock_switch_end(false);
        // Recover a slow callback, but respect explicit disablement or revoked access.
        if (type == kCGEventTapDisabledByTimeout && AXIsProcessTrusted()) CGEventTapEnable(tap, true);
        if (!CGEventTapIsEnabled(tap)) dock_keys_status(false);
        return event;
    }
    CGEventFlags flags = CGEventGetFlags(event);
    bool command = (flags & kCGEventFlagMaskCommand) != 0;
    if (type == kCGEventFlagsChanged) {
        if (!command) releaseCommand();
        return event; // never swallow a modifier transition from the focused app
    }
    if (type == kCGEventKeyUp && !tabDown && !escapeDown) return event;
    if (!command && !tabDown && !escapeDown) return event;
    CGKeyCode key = (CGKeyCode)CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);
    if (key != kVK_Tab && key != kVK_Escape) return event;
    bool *consumed = key == kVK_Tab ? &tabDown : &escapeDown;
    if (type == kCGEventKeyUp) {
        bool eat = *consumed;
        *consumed = false;
        return eat ? NULL : event;
    }
    bool repeat = CGEventGetIntegerValueField(event, kCGKeyboardEventAutorepeat) != 0;
    if (!repeat) *consumed = false;
    if (command && !(flags & (kCGEventFlagMaskAlternate | kCGEventFlagMaskControl | kCGEventFlagMaskSecondaryFn))) {
        if (key == kVK_Tab) {
            if (step((flags & kCGEventFlagMaskShift) != 0)) *consumed = true;
        } else if (dock_switch_count()) {
            dock_switch_end(false);
            *consumed = true;
        }
    }
    // Also swallow the repeat/up belonging to a down we consumed, even when
    // Command was released first. No stray Tab is typed into the new app.
    return *consumed ? NULL : event;
}

static void stopTap(void) {
    if (source) {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), source, kCFRunLoopCommonModes);
        CFRelease(source);
        source = NULL;
    }
    if (tap) {
        CFMachPortInvalidate(tap);
        CFRelease(tap);
        tap = NULL;
    }
    tabDown = escapeDown = false;
}

void dock_keys_start(void) {
    // Preserve the existing authorized filter, including coexistence with
    // Apple's Dock. An untrusted login agent never requests this access.
    if (AXIsProcessTrusted()) {
        CGEventMask mask = CGEventMaskBit(kCGEventKeyDown) | CGEventMaskBit(kCGEventKeyUp) | CGEventMaskBit(kCGEventFlagsChanged);
        tap = CGEventTapCreate(kCGSessionEventTap, kCGHeadInsertEventTap, kCGEventTapOptionDefault, mask, shortcut, NULL);
        if (tap) source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0);
        if (source) {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, kCFRunLoopCommonModes);
            CGEventTapEnable(tap, true);
            if (CGEventTapIsEnabled(tap)) { dock_keys_status(true); return; }
        }
        stopTap();
    }
    OSStatus err = startHotKeys();
    if (err) NSLog(@"ZigDock: Cmd-Tab unavailable: system shortcut registration failed (OSStatus %d). Check for another shortcut owner. The launcher still works.", (int)err);
    else NSLog(@"ZigDock: Cmd-Tab ready using registered system shortcuts (no Accessibility access required).");
    dock_keys_status(err == noErr);
}

void dock_keys_stop(void) {
    stopHotKeys();
    stopTap();
    dock_switch_end(false);
    dock_keys_status(false);
}
