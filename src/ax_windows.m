#import "ax_windows.h"
#import <ApplicationServices/ApplicationServices.h>
#include <math.h>

// Cross-app AX messages are synchronous; an unanswered app costs at most this
// per message, on the desktop queue only.
static const float ZDAXTimeout = 0.1f;

enum { ZDAXReady, ZDAXHidden, ZDAXGone, ZDAXUnavailable };

static CFStringRef const ZDAppNotes[] = {
    kAXWindowCreatedNotification, kAXUIElementDestroyedNotification, kAXFocusedWindowChangedNotification,
    kAXWindowMiniaturizedNotification, kAXWindowDeminiaturizedNotification,
    kAXApplicationHiddenNotification, kAXApplicationShownNotification,
    kAXWindowMovedNotification, kAXWindowResizedNotification,
};
enum { ZDNoteCount = sizeof ZDAppNotes / sizeof *ZDAppNotes, ZDBaseCount = ZDNoteCount - 2 };

enum { ZDRole, ZDSubrole, ZDPosition, ZDSize, ZDMinimized, ZDModal, ZDFullScreen, ZDAttributeCount };

static CFArrayRef windowAttributes(void) {
    static CFArrayRef attributes;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const void *names[ZDAttributeCount] = {
            kAXRoleAttribute, kAXSubroleAttribute, kAXPositionAttribute, kAXSizeAttribute,
            kAXMinimizedAttribute, kAXModalAttribute, CFSTR("AXFullScreen"),
        };
        attributes = CFArrayCreate(NULL, names, ZDAttributeCount, &kCFTypeArrayCallBacks);
    });
    return attributes;
}

// Per-attribute failures arrive as AXValues of kAXValueAXErrorType.
static AXError valueError(CFTypeRef value) {
    if (!value) return kAXErrorNoValue;
    if (CFGetTypeID(value) != AXValueGetTypeID() || AXValueGetType((AXValueRef)value) != kAXValueAXErrorType)
        return kAXErrorSuccess;
    AXError error = kAXErrorFailure;
    AXValueGetValue((AXValueRef)value, kAXValueAXErrorType, &error);
    return error;
}

static bool boolValue(CFTypeRef value, bool *out) {
    if (!value) return false;
    CFTypeID type = CFGetTypeID(value);
    if (type == CFBooleanGetTypeID()) { *out = CFBooleanGetValue(value); return true; }
    int number;
    if (type == CFNumberGetTypeID() && CFNumberGetValue(value, kCFNumberIntType, &number)) {
        *out = number != 0;
        return true;
    }
    return false;
}

static bool stringIs(CFTypeRef value, CFStringRef expected) {
    return value && CFGetTypeID(value) == CFStringGetTypeID() && CFEqual(value, expected);
}

static bool axValue(CFTypeRef value, AXValueType type, void *out) {
    return value && CFGetTypeID(value) == AXValueGetTypeID() && AXValueGetType((AXValueRef)value) == type
        && AXValueGetValue((AXValueRef)value, type, out);
}

static AXError copyElement(AXUIElementRef owner, CFStringRef attribute, AXUIElementRef *out) {
    CFTypeRef value = NULL;
    AXError error = AXUIElementCopyAttributeValue(owner, attribute, &value);
    if (error == kAXErrorSuccess && (!value || CFGetTypeID(value) != AXUIElementGetTypeID())) error = kAXErrorNoValue;
    if (error != kAXErrorSuccess) {
        if (value) CFRelease(value);
        return error;
    }
    *out = (AXUIElementRef)value;
    return kAXErrorSuccess;
}

static AXError readBool(AXUIElementRef element, CFStringRef attribute, bool *out) {
    CFTypeRef value = NULL;
    AXError error = AXUIElementCopyAttributeValue(element, attribute, &value);
    if (error == kAXErrorSuccess && !boolValue(value, out)) error = kAXErrorNoValue;
    if (value) CFRelease(value);
    return error;
}

// Borderless display-sized windows (games, players) are excluded like native
// fullscreen ones. CG display bounds share AX's top-left global coordinates.
static bool fillsDisplay(CGPoint origin, CGSize size) {
    CGDirectDisplayID displays[16];
    uint32_t count = 0;
    if (CGGetActiveDisplayList(16, displays, &count) != kCGErrorSuccess) return false;
    for (uint32_t i = 0; i < count; i++) {
        CGRect bounds = CGDisplayBounds(displays[i]);
        if (fabs(origin.x - bounds.origin.x) <= 1 && fabs(origin.y - bounds.origin.y) <= 1
            && fabs(size.width - bounds.size.width) <= 1 && fabs(size.height - bounds.size.height) <= 1)
            return true;
    }
    return false;
}

// One batched read. Only standard nonmodal windows with a finite positive
// frame and a readable minimized state are usable; a missing value never reads
// as a visible movable window.
static uint32_t readWindow(AXUIElementRef window, bool appHidden, ZDRect *frame, bool *minimizedOut) {
    CFArrayRef values = NULL;
    AXError error = AXUIElementCopyMultipleAttributeValues(window, windowAttributes(), 0, &values);
    uint32_t result = error == kAXErrorInvalidUIElement ? ZDAXGone : ZDAXUnavailable;
    CFTypeRef value[ZDAttributeCount];
    CGPoint origin;
    CGSize size;
    bool minimized = false, modal = false, fullScreen = false;
    if (error != kAXErrorSuccess || !values || CFArrayGetCount(values) != ZDAttributeCount) goto done;
    CFArrayGetValues(values, CFRangeMake(0, ZDAttributeCount), value);
    for (unsigned i = 0; i < ZDAttributeCount; i++)
        if (valueError(value[i]) == kAXErrorInvalidUIElement) { result = ZDAXGone; goto done; }
    if (!stringIs(value[ZDRole], kAXWindowRole) || !stringIs(value[ZDSubrole], kAXStandardWindowSubrole)) goto done;
    if (!axValue(value[ZDPosition], kAXValueCGPointType, &origin) || !axValue(value[ZDSize], kAXValueCGSizeType, &size))
        goto done;
    if (!boolValue(value[ZDMinimized], &minimized)) goto done;
    if ((boolValue(value[ZDModal], &modal) && modal) || (boolValue(value[ZDFullScreen], &fullScreen) && fullScreen))
        goto done;
    if (!isfinite(origin.x) || !isfinite(origin.y) || !isfinite(size.width) || !isfinite(size.height)
        || size.width <= 0 || size.height <= 0 || fillsDisplay(origin, size)) goto done;
    if (frame) *frame = (ZDRect){ origin.x, origin.y, size.width, size.height };
    if (minimizedOut) *minimizedOut = minimized;
    result = minimized || appHidden ? ZDAXHidden : ZDAXReady;
done:
    if (values) CFRelease(values);
    return result;
}

@class ZDAXRegistry;

// One tracked instance. queue and registry are immutable after creation and
// are the only fields read off the desktop queue (by the main-thread AX
// callback); everything else is queue-only.
@interface ZDAXApp : NSObject {
@public
    NSRunningApplication *app;
    dispatch_queue_t queue;
    __weak ZDAXRegistry *registry;
    AXUIElementRef element;
    AXObserverRef observer;
    CFMutableSetRef windows; // canonical retained window elements (kCFTypeSetCallBacks)
    uint32_t settled;        // app-level notifications registered or permanently unsupported
    BOOL unsupported, hidden, retired, reconcilePending;
    NSMutableSet *changedWindows;
    dispatch_source_t geometryTimer;
}
@end

@implementation ZDAXApp
- (void)dealloc {
    if (windows) CFRelease(windows);
    if (observer) CFRelease(observer);
    if (element) CFRelease(element);
}
@end

static BOOL live(ZDAXApp *record) {
    return record && !record->retired && !record->app.terminated
        && record->app.activationPolicy == NSApplicationActivationPolicyRegular;
}

static BOOL needsRefresh(ZDAXApp *record, BOOL fitting) {
    unsigned count = fitting ? ZDNoteCount : ZDBaseCount;
    return !record->observer || record->settled != (1u << count) - 1 || record->unsupported;
}

// Queue-only; set by attach:, cleared by invalidate. zd_ax_* resolve through it.
static ZDAXRegistry *gRegistry;

static void axCallback(AXObserverRef observer, AXUIElementRef element, CFStringRef notification, void *refcon);

@implementation ZDAXRegistry {
    dispatch_queue_t _queue;
    void (^_focus)(NSRunningApplication *, uintptr_t);
    NSMutableArray<ZDAXApp *> *_records;  // owns records
    CFMutableDictionaryRef _apps;    // instance address -> record, never dereferenced as a key
    CFMutableDictionaryRef _windows; // window address -> owning record, never dereferenced as a key
    BOOL _invalid, _fitting;
}

- (instancetype)initWithQueue:(dispatch_queue_t)queue focus:(void (^)(NSRunningApplication *, uintptr_t))focus {
    if (!(self = [super init])) return nil;
    _queue = queue;
    _focus = [focus copy];
    _records = [NSMutableArray new];
    _apps = CFDictionaryCreateMutable(NULL, 0, NULL, NULL);
    _windows = CFDictionaryCreateMutable(NULL, 0, NULL, NULL);
    return self;
}

- (void)dealloc {
    if (_apps) CFRelease(_apps);
    if (_windows) CFRelease(_windows);
}

- (ZDAXApp *)recordFor:(NSRunningApplication *)app {
    return app ? (__bridge ZDAXApp *)CFDictionaryGetValue(_apps, (__bridge const void *)app) : nil;
}

// Token lookup by address only: a stale token is simply absent.
- (ZDAXApp *)ownerOf:(uintptr_t)window {
    ZDAXApp *record = window ? (__bridge ZDAXApp *)CFDictionaryGetValue(_windows, (const void *)window) : nil;
    return record && !record->retired ? record : nil;
}

#pragma mark Registration

// Some toolkits post AXResized instead of AXWindowResized. Subscribe to
// the generic event only on windows, never on every control in the app.
- (void)watchWindow:(AXUIElementRef)window in:(ZDAXApp *)record {
    if (!record->observer) return;
    void *context = (__bridge void *)record;
    AXObserverAddNotification(record->observer, window, kAXUIElementDestroyedNotification, context);
    if (_fitting) AXObserverAddNotification(record->observer, window, kAXResizedNotification, context);
}

- (void)attach:(NSRunningApplication *)app {
    dispatch_assert_queue(_queue);
    if (_invalid || !app || [self recordFor:app] || app.terminated
        || app.activationPolicy != NSApplicationActivationPolicyRegular) return;
    pid_t pid = app.processIdentifier; // used only to address the process now
    if (pid <= 0) return;
    AXUIElementRef element = AXUIElementCreateApplication(pid);
    if (!element) return;
    gRegistry = self;
    ZDAXApp *record = [ZDAXApp new];
    record->app = app;
    record->queue = _queue;
    record->registry = self;
    record->element = element;
    record->windows = CFSetCreateMutable(NULL, 0, &kCFTypeSetCallBacks);
    record->hidden = app.hidden;
    AXUIElementSetMessagingTimeout(element, ZDAXTimeout);
    [_records addObject:record];
    CFDictionarySetValue(_apps, (__bridge const void *)app, (__bridge const void *)record);
    [self registerNotifications:record];
    [self reconcile:record];
}

// Retries only unsettled notifications. An unanswered app stops the attempt at
// the first timeout instead of paying for each remaining registration.
- (void)registerNotifications:(ZDAXApp *)record {
    void *refcon = (__bridge void *)record;
    if (!record->observer) {
        AXObserverRef observer = NULL;
        if (AXObserverCreate(record->app.processIdentifier, axCallback, &observer) != kAXErrorSuccess || !observer)
            return;
        record->observer = observer;
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), kCFRunLoopCommonModes);
        for (id window in (__bridge NSSet *)record->windows)
            [self watchWindow:(__bridge AXUIElementRef)window in:record];
    }
    unsigned count = _fitting ? ZDNoteCount : ZDBaseCount;
    for (unsigned i = 0; i < count; i++) {
        if (record->settled & (1u << i)) continue;
        AXError error = AXObserverAddNotification(record->observer, record->element, ZDAppNotes[i], refcon);
        if (error == kAXErrorSuccess || error == kAXErrorNotificationAlreadyRegistered) {
            record->settled |= 1u << i;
        } else if (error == kAXErrorNotificationUnsupported) {
            record->settled |= 1u << i;
            record->unsupported = YES;
        } else {
            break;
        }
    }
}

- (void)setBar:(ZDBarLayout)bar {
    dispatch_assert_queue(_queue);
    BOOL enabled = bar.strip.width > 0;
    if (_fitting != enabled) {
        _fitting = enabled;
        for (ZDAXApp *record in _records) {
            if (!live(record)) continue;
            if (record->observer) for (id window in (__bridge NSSet *)record->windows) {
                AXUIElementRef element = (__bridge AXUIElementRef)window;
                if (enabled) AXObserverAddNotification(record->observer, element, kAXResizedNotification, (__bridge void *)record);
                else AXObserverRemoveNotification(record->observer, element, kAXResizedNotification);
            }
            if (enabled) [self registerNotifications:record];
            else for (unsigned i = ZDBaseCount; i < ZDNoteCount; i++) {
                if (!(record->settled & (1u << i))) continue;
                AXObserverRemoveNotification(record->observer, record->element, ZDAppNotes[i]);
                record->settled &= ~(1u << i);
            }
        }
    }
    zd_ws_bar(enabled ? &bar : NULL);
}

- (void)detach:(NSRunningApplication *)app {
    dispatch_assert_queue(_queue);
    ZDAXApp *record = [self recordFor:app];
    if (record) [self retire:record];
}

- (void)retire:(ZDAXApp *)record {
    record->retired = YES;
    if (record->geometryTimer) dispatch_source_cancel(record->geometryTimer);
    NSArray *windows = [(__bridge NSSet *)record->windows allObjects];
    for (id window in windows) {
        zd_ws_forget((uintptr_t)(__bridge void *)window);
        CFDictionaryRemoveValue(_windows, (__bridge const void *)window);
    }
    if (record->observer && !record->app.terminated) {
        bool answered = true;
        for (unsigned i = 0; i < ZDNoteCount; i++) {
            if (!(record->settled & (1u << i))) continue;
            if (AXObserverRemoveNotification(record->observer, record->element, ZDAppNotes[i]) == kAXErrorCannotComplete) {
                answered = false;
                break;
            }
        }
        if (answered) for (id window in windows) {
            AXObserverRemoveNotification(record->observer, (__bridge AXUIElementRef)window, kAXUIElementDestroyedNotification);
            if (_fitting) AXObserverRemoveNotification(record->observer, (__bridge AXUIElementRef)window, kAXResizedNotification);
        }
    }
    CFSetRemoveAllValues(record->windows);
    CFDictionaryRemoveValue(_apps, (__bridge const void *)record->app);
    [_records removeObjectIdenticalTo:record];
    if (record->observer) {
        // Remove the source on the thread that runs its callbacks, so none is
        // mid-flight with this refcon. The block keeps the record, observer and
        // app alive until then; queued callbacks see `retired` and do nothing.
        ZDAXApp *held = record;
        dispatch_async(dispatch_get_main_queue(), ^{
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(held->observer), kCFRunLoopCommonModes);
        });
    }
}

- (void)invalidate {
    dispatch_assert_queue(_queue);
    _invalid = YES;
    for (ZDAXApp *record in [_records copy]) [self retire:record];
    if (gRegistry == self) gRegistry = nil;
    _focus = nil;
}

#pragma mark Windows

// Returns the canonical token for element, admitting it when eligible. A
// refused admission (ineligible, unanswered, or Zig declined) retains nothing.
- (uintptr_t)admit:(AXUIElementRef)element into:(ZDAXApp *)record {
    const void *known = CFSetGetValue(record->windows, element);
    if (known) return (uintptr_t)known;
    if (!live(record)) return 0;
    AXUIElementSetMessagingTimeout(element, ZDAXTimeout);
    bool minimized = false;
    ZDRect frame;
    if (readWindow(element, record->hidden, &frame, &minimized) >= ZDAXGone) return 0;
    Boolean settable = false;
    if (AXUIElementIsAttributeSettable(element, kAXPositionAttribute, &settable) != kAXErrorSuccess || !settable)
        return 0;
    CFSetAddValue(record->windows, element);
    CFDictionarySetValue(_windows, element, (__bridge const void *)record);
    uintptr_t token = (uintptr_t)element;
    if (!zd_ws_observe((uintptr_t)(__bridge void *)record->app, token, record->hidden, minimized)) {
        CFDictionaryRemoveValue(_windows, element);
        CFSetRemoveValue(record->windows, element);
        return 0;
    }
    [self watchWindow:element in:record];
    if (_fitting && !record->hidden && !minimized) zd_ws_fit(token, &frame);
    return token;
}

- (void)forget:(AXUIElementRef)window from:(ZDAXApp *)record {
    zd_ws_forget((uintptr_t)window);
    CFDictionaryRemoveValue(_windows, window);
    CFSetRemoveValue(record->windows, window); // releases the canonical element last
}

// One batched frame read replaces the minimized-only query while fitting.
- (BOOL)updateWindow:(AXUIElementRef)window in:(ZDAXApp *)record {
    bool minimized;
    ZDRect frame;
    if (_fitting && !record->hidden) {
        uint32_t state = readWindow(window, false, &frame, &minimized);
        if (state >= ZDAXGone) return state != ZDAXGone;
    } else {
        AXError error = readBool(window, kAXMinimizedAttribute, &minimized);
        if (error != kAXErrorSuccess) return error != kAXErrorInvalidUIElement;
    }
    zd_ws_observe((uintptr_t)(__bridge void *)record->app, (uintptr_t)window, record->hidden, minimized);
    if (_fitting && !record->hidden && !minimized) zd_ws_fit((uintptr_t)window, &frame);
    return YES;
}

// Full snapshot: admit new eligible windows, update availability of known ones
// and prune vanished ones. A failed list read keeps the last state.
- (void)reconcile:(ZDAXApp *)record {
    if (!live(record)) return;
    bool hidden;
    record->hidden = readBool(record->element, kAXHiddenAttribute, &hidden) == kAXErrorSuccess ? hidden : record->app.hidden;
    CFTypeRef list = NULL;
    AXError error = AXUIElementCopyAttributeValue(record->element, kAXWindowsAttribute, &list);
    if (error != kAXErrorSuccess || !list || CFGetTypeID(list) != CFArrayGetTypeID()) {
        if (list) CFRelease(list);
        return;
    }
    CFIndex count = CFArrayGetCount(list);
    CFMutableSetRef present = CFSetCreateMutable(NULL, count, &kCFTypeSetCallBacks);
    for (CFIndex i = 0; i < count; i++) {
        AXUIElementRef element = CFArrayGetValueAtIndex(list, i);
        if (!element || CFGetTypeID(element) != AXUIElementGetTypeID()) continue;
        AXUIElementRef known = (AXUIElementRef)CFSetGetValue(record->windows, element);
        if (!known) {
            [self admit:element into:record];
            CFSetAddValue(present, element);
            continue;
        }
        if ([self updateWindow:known in:record]) CFSetAddValue(present, element);
    }
    CFRelease(list);
    // A hidden app or an ordered-out window can temporarily disappear from
    // AXWindows. Never throw away a saved origin unless the element is gone.
    NSMutableArray *gone = nil;
    for (id window in (__bridge NSSet *)record->windows) {
        if (CFSetContainsValue(present, (__bridge const void *)window)) continue;
        CFTypeRef role = NULL;
        error = AXUIElementCopyAttributeValue((__bridge AXUIElementRef)window, kAXRoleAttribute, &role);
        if (role) CFRelease(role);
        if (error != kAXErrorInvalidUIElement) continue;
        if (!gone) gone = [NSMutableArray new];
        [gone addObject:window];
    }
    CFRelease(present);
    for (id window in gone) [self forget:(__bridge AXUIElementRef)window from:record];
}

// Removal and admission never run inside a bridge call; coalesce per app.
- (void)scheduleReconcile:(ZDAXApp *)record {
    if (record->reconcilePending || record->retired) return;
    record->reconcilePending = YES;
    dispatch_async(_queue, ^{
        @autoreleasepool {
            record->reconcilePending = NO;
            if (!self->_invalid) [self reconcile:record];
        }
    });
}

- (void)refresh:(NSRunningApplication *)app {
    dispatch_assert_queue(_queue);
    ZDAXApp *record = [self recordFor:app];
    if (_invalid || !live(record)) return;
    if (needsRefresh(record, _fitting)) [self registerNotifications:record];
    [self reconcile:record];
}

- (void)refreshUnsupported {
    dispatch_assert_queue(_queue);
    if (_invalid) return;
    for (ZDAXApp *record in _records) {
        if (!live(record) || !needsRefresh(record, _fitting)) continue;
        [self registerNotifications:record];
        [self reconcile:record];
    }
}

- (uintptr_t)focusedWindow:(NSRunningApplication *)app {
    dispatch_assert_queue(_queue);
    ZDAXApp *record = [self recordFor:app];
    if (_invalid || !live(record)) return 0;
    AXUIElementRef window = NULL;
    if (copyElement(record->element, kAXFocusedWindowAttribute, &window) != kAXErrorSuccess) return 0;
    uintptr_t token = [self admit:window into:record];
    CFRelease(window);
    return token;
}

- (BOOL)raise:(uintptr_t)window forApp:(NSRunningApplication *)app {
    dispatch_assert_queue(_queue);
    ZDAXApp *record = [self ownerOf:window];
    if (_invalid || !record || record != [self recordFor:app] || !live(record)) return NO;
    AXUIElementRef element = (AXUIElementRef)window;
    AXError error = AXUIElementPerformAction(element, kAXRaiseAction);
    if (error == kAXErrorInvalidUIElement) {
        [self scheduleReconcile:record];
        return NO;
    }
    Boolean settable = false;
    if (AXUIElementIsAttributeSettable(element, kAXMainAttribute, &settable) == kAXErrorSuccess && settable)
        AXUIElementSetAttributeValue(element, kAXMainAttribute, kCFBooleanTrue);
    return error == kAXErrorSuccess;
}

#pragma mark Notifications

// An animated zoom can emit dozens of intermediate sizes and overwrite
// an AX write mid-transition. Fit the settled frames once, on the same
// serial queue as edge changes, using the current bar rather than a snapshot.
- (void)fitChangedWindows:(ZDAXApp *)record {
    if (!record) return;
    if (_fitting && live(record) && !record->hidden) {
        for (id target in record->changedWindows) {
            AXUIElementRef element = (__bridge AXUIElementRef)target;
            AXUIElementRef known = (AXUIElementRef)CFSetGetValue(record->windows, element);
            if (!known) [self admit:element into:record];
            else if (![self updateWindow:known in:record]) [self forget:known from:record];
        }
    }
    [record->changedWindows removeAllObjects];
}

- (void)scheduleFit:(AXUIElementRef)element in:(ZDAXApp *)record {
    if (!_fitting || !live(record) || record->hidden) return;
    if (CFEqual(element, record->element)) { [self scheduleReconcile:record]; return; }
    if (!record->geometryTimer) {
        record->changedWindows = [NSMutableSet new];
        record->geometryTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _queue);
        __weak ZDAXApp *weakRecord = record;
        __weak ZDAXRegistry *weakSelf = self;
        dispatch_source_set_event_handler(record->geometryTimer, ^{
            @autoreleasepool { [weakSelf fitChangedWindows:weakRecord]; }
        });
        dispatch_activate(record->geometryTimer);
    }
    [record->changedWindows addObject:(__bridge id)element];
    dispatch_source_set_timer(record->geometryTimer, dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC),
                              DISPATCH_TIME_FOREVER, 5 * NSEC_PER_MSEC);
}

- (void)notification:(NSString *)name element:(AXUIElementRef)element record:(ZDAXApp *)record {
    if (_invalid || record->retired) return;
    if ([name isEqualToString:(__bridge NSString *)kAXUIElementDestroyedNotification]) {
        // Equality only: the destroyed element must not be queried.
        [record->changedWindows removeObject:(__bridge id)element];
        AXUIElementRef known = (AXUIElementRef)CFSetGetValue(record->windows, element);
        if (known) [self forget:known from:record];
        return;
    }
    if ([name isEqualToString:(__bridge NSString *)kAXWindowMovedNotification] ||
        [name isEqualToString:(__bridge NSString *)kAXWindowResizedNotification] ||
        [name isEqualToString:(__bridge NSString *)kAXResizedNotification]) {
        [self scheduleFit:element in:record];
        return;
    }
    if ([name isEqualToString:(__bridge NSString *)kAXFocusedWindowChangedNotification]) {
        [self focusChanged:element record:record];
        return;
    }
    if ([name isEqualToString:(__bridge NSString *)kAXApplicationHiddenNotification]) record->hidden = YES;
    else if ([name isEqualToString:(__bridge NSString *)kAXApplicationShownNotification]) record->hidden = NO;
    [self scheduleReconcile:record]; // created, (de)miniaturized, hidden, shown
}

// Delayed and superseded notifications are dropped unless element is still
// the focused window of the active instance right now.
- (void)focusChanged:(AXUIElementRef)element record:(ZDAXApp *)record {
    if (!live(record) || !record->app.active) return;
    AXUIElementRef current = NULL;
    if (copyElement(record->element, kAXFocusedWindowAttribute, &current) != kAXErrorSuccess) return;
    uintptr_t token = CFEqual(current, element) ? [self admit:current into:record] : 0;
    CFRelease(current);
    if (token && _focus && !record->retired) _focus(record->app, token);
}

#pragma mark Bridge operations (queue only)

uint32_t zd_ax_read(uintptr_t app, uintptr_t window, ZDRect *frame) {
    ZDAXRegistry *registry = gRegistry;
    if (!registry || registry->_invalid) return ZDAXGone;
    dispatch_assert_queue(registry->_queue);
    ZDAXApp *record = [registry ownerOf:window];
    if (!record || (uintptr_t)(__bridge void *)record->app != app || record->app.terminated) return ZDAXGone;
    uint32_t result = readWindow((AXUIElementRef)window, record->hidden, frame, NULL);
    if (result == ZDAXGone) [registry scheduleReconcile:record];
    return result;
}

static bool writeWindow(uintptr_t window, CFStringRef attribute, AXValueType type, const void *data) {
    ZDAXRegistry *registry = gRegistry;
    if (!registry || registry->_invalid) return false;
    dispatch_assert_queue(registry->_queue);
    ZDAXApp *record = [registry ownerOf:window];
    if (!record || record->app.terminated) return false;
    AXUIElementRef element = (AXUIElementRef)window;
    if (type == kAXValueCGSizeType) {
        Boolean settable = false;
        if (AXUIElementIsAttributeSettable(element, attribute, &settable) != kAXErrorSuccess || !settable)
            return false;
    }
    AXValueRef value = AXValueCreate(type, data);
    if (!value) return false;
    AXError error = AXUIElementSetAttributeValue(element, attribute, value);
    CFRelease(value);
    if (error == kAXErrorInvalidUIElement) [registry scheduleReconcile:record];
    return error == kAXErrorSuccess;
}

bool zd_ax_place(uintptr_t window, double x, double y) {
    CGPoint point = CGPointMake(x, y);
    return isfinite(x) && isfinite(y) && writeWindow(window, kAXPositionAttribute, kAXValueCGPointType, &point);
}

bool zd_ax_resize(uintptr_t window, double width, double height) {
    CGSize size = CGSizeMake(width, height);
    return width > 0 && height > 0 && isfinite(width) && isfinite(height)
        && writeWindow(window, kAXSizeAttribute, kAXValueCGSizeType, &size);
}

@end

// Main run loop. Only immutable record fields are read here; the element is
// retained by the block and every decision is made on the desktop queue.
static void axCallback(AXObserverRef observer, AXUIElementRef element, CFStringRef notification, void *refcon) {
    ZDAXApp *record = (__bridge ZDAXApp *)refcon;
    ZDAXRegistry *registry = record->registry;
    if (!registry || !element || !notification) return;
    id target = (__bridge id)element;
    NSString *name = (__bridge NSString *)notification;
    dispatch_async(record->queue, ^{
        @autoreleasepool {
            [registry notification:name element:(__bridge AXUIElementRef)target record:record];
        }
    });
}
