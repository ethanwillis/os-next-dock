// AppKit fullscreen responder for a GUI login. No AppKit in this process:
// creating a window here would make us a client of our own service.
#import "fullscreen_notice.h"
#import <ApplicationServices/ApplicationServices.h>
#include <dlfcn.h>
#include <xpc/xpc.h>

static const char service[] = "com.apple.dock.fullscreen";
static const char control[] = "local.zigdock.fullscreen.control";
static const double enterDuration = 0.22;
static const double exitDuration = 0.50; // Sonoma's default snapshot and custom-window transition
static xpc_connection_t listener;
static int connection;
static unsigned liveTiles;
static NSCountedSet<NSString *> *presentations;
static BOOL draining;

// Sonoma's private ABI. Resolve it only in the optional helper, never in the launcher.
static CGError (*windowOwner)(int, CGWindowID, int *);
static CGError (*connectionPID)(int, pid_t *);
static uint64_t (*currentSpace)(int, CFStringRef);
static uint64_t (*createSpace)(int, uint64_t, CFDictionaryRef);
static int (*spaceType)(int, uint64_t);
static void (*destroySpace)(int, uint64_t);
static void (*setLevel)(int, uint64_t, int);
static void (*setShape)(int, uint64_t, CFTypeRef);
static void (*showSpaces)(int, CFArrayRef);
static void (*hideSpaces)(int, CFArrayRef);
static CFTypeRef (*createRegion)(CGRect);
static void (*releaseRegion)(CFTypeRef);

static BOOL loadWindowServer(void) {
    if (NSProcessInfo.processInfo.operatingSystemVersion.majorVersion != 14) return NO;
    void *sky = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/Versions/A/SkyLight", RTLD_LAZY | RTLD_LOCAL);
    if (!sky) return NO;
    int (*mainConnection)(void) = dlsym(sky, "SLSMainConnectionID");
    windowOwner = dlsym(sky, "SLSGetWindowOwner");
    connectionPID = dlsym(sky, "SLSConnectionGetPID");
    currentSpace = dlsym(sky, "SLSManagedDisplayGetCurrentSpace");
    createSpace = dlsym(sky, "SLSSpaceCreate");
    spaceType = dlsym(sky, "SLSSpaceGetType");
    destroySpace = dlsym(sky, "SLSSpaceDestroy");
    setLevel = dlsym(sky, "SLSSpaceSetAbsoluteLevel");
    setShape = dlsym(sky, "SLSSpaceSetShape");
    showSpaces = dlsym(sky, "SLSShowSpaces");
    hideSpaces = dlsym(sky, "SLSHideSpaces");
    createRegion = dlsym(RTLD_DEFAULT, "CGRegionCreateWithRect");
    releaseRegion = dlsym(RTLD_DEFAULT, "CGRegionRelease");
    if (!mainConnection || !windowOwner || !connectionPID || !currentSpace || !createSpace || !spaceType || !destroySpace ||
        !setLevel || !setShape || !showSpaces || !hideSpaces || !createRegion || !releaseRegion) return NO;
    connection = mainConnection();
    return connection != 0;
}

// The tile is an unmanaged, process-owned overlay. Never use a desktop as a
// tile: AppKit writes tile properties and resize acknowledgements to this ID.
@interface ZDTile : NSObject
@property (nonatomic, readonly) uint64_t desktop, identifier;
@property (nonatomic, readonly) CGWindowID window;
- (instancetype)initForDisplay:(const char *)name window:(CGWindowID)window owner:(pid_t)pid;
- (void)provideSnapshotBoundsTo:(xpc_connection_t)client participants:(xpc_object_t)windows;
- (void)endPresentation;
- (void)retire;
@end

@implementation ZDTile {
    CGRect _bounds;
    NSString *_presentation;
    int _token;
}

- (instancetype)initForDisplay:(const char *)name window:(CGWindowID)window owner:(pid_t)pid {
    if (!(self = [super init])) return nil;
    CGDirectDisplayID display;
    if (!strcmp(name, "Main")) {
        display = CGMainDisplayID();
    } else {
        if (strlen(name) != 36) return nil;
        NSString *text = [NSString stringWithCString:name encoding:NSASCIIStringEncoding];
        if (!text || ![[NSUUID alloc] initWithUUIDString:text]) return nil;
        CFUUIDRef ref = CFUUIDCreateFromString(NULL, (__bridge CFStringRef)text);
        if (!ref) return nil;
        display = CGDisplayGetDisplayIDFromUUID(ref);
        CFRelease(ref);
    }
    if (!display || !CGDisplayIsActive(display)) return nil;
    CFUUIDRef uuid = CGDisplayCreateUUIDFromDisplayID(display);
    if (!uuid) return nil;
    CFStringRef key = CFUUIDCreateString(NULL, uuid);
    CFRelease(uuid);
    _desktop = currentSpace(connection, key);
    CFRelease(key);
    if (!_desktop || spaceType(connection, _desktop) != 0) return nil;
    _bounds = CGDisplayBounds(display);
    if (CGRectIsEmpty(_bounds)) return nil;
    CFTypeRef shape = createRegion(_bounds);
    if (!shape) return nil;
    uint64_t tile = createSpace(connection, 1, NULL);
    if (!tile || tile == _desktop) {
        releaseRegion(shape);
        return nil;
    }
    _identifier = tile;
    _window = window;
    ++liveTiles;
    if (spaceType(connection, tile) != 3) { releaseRegion(shape); return nil; }
    setLevel(connection, tile, 0);
    setShape(connection, tile, shape);
    releaseRegion(shape);
    showSpaces(connection, (__bridge CFArrayRef)@[@(tile)]);
    // An empty restoration tile is not a visible window.
    if (window) {
        NSString *key = zdPresentationName(pid, display);
        if (notify_register_check(key.UTF8String, &_token) == NOTIFY_STATUS_OK) {
            _presentation = key;
            [presentations addObject:key];
            notify_set_state(_token, [presentations countForObject:key]);
            notify_post(key.UTF8String);
        }
    }
    return self;
}

// SkyLight reports a null tile rect for an unmanaged Space, even after
// setShape. AppKit needs the real rect *before* it captures the exit snapshot.
// Only its snapshot transition has a separate display-sized overlay. Custom
// transitions (e.g. WebKit) own their layout and must not be resized here.
- (void)provideSnapshotBoundsTo:(xpc_connection_t)client participants:(xpc_object_t)windows {
    pid_t pid = xpc_connection_get_pid(client);
    size_t count = xpc_array_get_count(windows);
    for (size_t i = 0; i < count; ++i) {
        uint64_t wid = xpc_array_get_uint64(windows, i);
        if (!wid || wid == _window || wid > UINT32_MAX) continue;
        NSArray *info = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionIncludingWindow, (CGWindowID)wid));
        NSDictionary *overlay = info.firstObject;
        CGRect frame;
        if ([overlay[(id)kCGWindowOwnerPID] intValue] != pid || ![overlay[(id)kCGWindowIsOnscreen] boolValue] ||
            !CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)overlay[(id)kCGWindowBounds], &frame) ||
            !CGRectEqualToRect(frame, _bounds)) continue;

        // Dock -> AppKit message 7 supplies geometry. The unmanaged tile has
        // no managed parent; don't request relocation or a second crossfade.
        xpc_object_t update = xpc_dictionary_create(NULL, NULL, 0);
        xpc_dictionary_set_uint64(update, "message", 7);
        xpc_dictionary_set_uint64(update, "subspid", _identifier);
        xpc_dictionary_set_uint64(update, "parentspid", 0);
        xpc_dictionary_set_double(update, "x", frame.origin.x);
        xpc_dictionary_set_double(update, "y", frame.origin.y);
        xpc_dictionary_set_double(update, "w", frame.size.width);
        xpc_dictionary_set_double(update, "h", frame.size.height);
        xpc_connection_send_message(client, update);
        return;
    }
}

- (void)endPresentation {
    if (!_presentation) return;
    [presentations removeObject:_presentation];
    notify_set_state(_token, [presentations countForObject:_presentation]);
    notify_post(_presentation.UTF8String);
    notify_cancel(_token);
    _presentation = nil;
}

- (void)retire {
    if (!_identifier) return;
    [self endPresentation];
    hideSpaces(connection, (__bridge CFArrayRef)@[@(_identifier)]);
    destroySpace(connection, _identifier);
    _identifier = 0;
    --liveTiles;
}

- (void)dealloc { [self retire]; }
@end

static BOOL ownsWindow(pid_t pid, uint64_t wid) {
    // WebKit requests entry before ordering its new fullscreen window onto
    // the screen. CGWindowListCopyWindowInfo can still be empty at this point.
    int owner = 0;
    pid_t ownerPID = 0;
    return pid > 0 && wid && wid <= UINT32_MAX &&
        windowOwner(connection, (CGWindowID)wid, &owner) == kCGErrorSuccess &&
        connectionPID(owner, &ownerPID) == kCGErrorSuccess && ownerPID == pid;
}

// All state, including disconnect and delayed retirement, is on the main queue.
// Session IDs are scoped to a single XPC peer, not a global or reusable PID.
static void acceptPeer(xpc_connection_t peer) {
    __block NSMutableDictionary<NSNumber *, ZDTile *> *tiles;
    xpc_connection_set_target_queue(peer, dispatch_get_main_queue());
    xpc_connection_set_event_handler(peer, ^(xpc_object_t event) {
        @autoreleasepool {
            if (xpc_get_type(event) == XPC_TYPE_ERROR) { tiles = nil; return; }
            if (xpc_get_type(event) != XPC_TYPE_DICTIONARY) return;
            xpc_connection_t client = xpc_dictionary_get_remote_connection(event);
            if (!client || xpc_connection_get_euid(client) != getuid()) return;
            xpc_object_t reply = xpc_dictionary_create_reply(event);
            uint64_t op = xpc_dictionary_get_uint64(event, "message");
            if (!reply) {
                if (op != 7 && op != 14) return;
                NSNumber *key = @(xpc_dictionary_get_uint64(event, "subspid"));
                if (op == 7) { // AppKit -> Dock: closed or interrupted.
                    [tiles removeObjectForKey:key];
                    return;
                }
                // AppKit has bound the tile, but hasn't committed its overlay
                // yet. Sample just once, halfway through the entry animation.
                ZDTile *tile = tiles[key];
                xpc_object_t windows = xpc_dictionary_get_array(event, "dawindows");
                if (tile.window && windows && xpc_array_get_count(windows) > 1) {
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, enterDuration * NSEC_PER_SEC / 2), dispatch_get_main_queue(), ^{
                        @autoreleasepool {
                            if (tiles[key] == tile) [tile provideSnapshotBoundsTo:client participants:windows];
                        }
                    });
                }
                return;
            }
            uint64_t command = xpc_dictionary_get_uint64(event, control);
            if (command) {
                if (command == 2 && !liveTiles && !draining) {
                    draining = YES;
                    // Reopen if launchd refuses bootout or the control script dies.
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ draining = NO; });
                }
                xpc_dictionary_set_uint64(reply, control, 1);
                xpc_dictionary_set_uint64(reply, "active", liveTiles);
                xpc_dictionary_set_bool(reply, "draining", draining);
                xpc_connection_send_message(client, reply);
                return;
            }

            ZDTile *tile = nil;
            BOOL restoring = op == 2 && !xpc_dictionary_get_bool(event, "exitForClose");
            if (op == 2) { // Exit, including closing a fullscreen window.
                NSNumber *key = @(xpc_dictionary_get_uint64(event, "subspid"));
                tile = tiles[key];
                if (tile) {
                    [tiles removeObjectForKey:key];
                    if (!restoring) [tile endPresentation];
                    // The client still references its tile while the exit animates.
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{ [tile retire]; });
                }
            } else if (!draining && (op == 1 || op == 5) && tiles.count < 16 && liveTiles < 64) {
                // Enter has a window; create (restoration) precedes the window.
                uint64_t wid = xpc_dictionary_get_uint64(event, "wid");
                pid_t pid = xpc_connection_get_pid(client);
                BOOL allowed = op == 1 ? ownsWindow(pid, wid) : !wid;
                if (wid) for (NSNumber *key in tiles) if (tiles[key].window == wid) allowed = NO;
                const char *display = xpc_dictionary_get_string(event, "displayUUID");
                if (allowed && display) tile = [[ZDTile alloc] initForDisplay:display window:(CGWindowID)wid owner:pid];
                if (tile) {
                    if (!tiles) tiles = [NSMutableDictionary new];
                    tiles[@(tile.identifier)] = tile;
                    xpc_dictionary_set_uint64(reply, "subspid", tile.identifier);
                }
            }
            // Never report a successful entry with a zero tile. Sonoma asserts.
            xpc_dictionary_set_bool(reply, "success", tile != nil);
            if (tile) {
                xpc_dictionary_set_uint64(reply, "spid", tile.desktop);
                xpc_dictionary_set_double(reply, "duration", restoring ? exitDuration : enterDuration);
            }
            xpc_connection_send_message(client, reply);
            if (restoring && tile) {
                // Keep the persistent bar out of the snapshot and allow the
                // client to commit its final frame before revealing it.
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, exitDuration * NSEC_PER_SEC + 100 * NSEC_PER_MSEC),
                               dispatch_get_main_queue(), ^{ [tile endPresentation]; });
            }
        }
    });
    xpc_connection_activate(peer);
}

// Startup must test a round trip to the managed PID, not just a loaded label.
static int checkService(pid_t pid, BOOL stop) {
    dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0);
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    xpc_connection_t client = xpc_connection_create_mach_service(service, queue, 0);
    xpc_connection_set_event_handler(client, ^(xpc_object_t event) {
        // The pending reply handler also receives connection errors. Only
        // that handler can complete the check and publish its result.
        if (event == XPC_ERROR_CONNECTION_INTERRUPTED) fputs("fullscreen service interrupted\n", stderr);
    });
    xpc_connection_activate(client);
    xpc_object_t request = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_uint64(request, control, stop ? 2 : 1);
    __block int result = 1;
    xpc_connection_send_message_with_reply(client, request, queue, ^(xpc_object_t reply) {
        if (xpc_get_type(reply) == XPC_TYPE_DICTIONARY && xpc_connection_get_pid(client) == pid &&
            xpc_dictionary_get_uint64(reply, control) == 1) {
            uint64_t count = xpc_dictionary_get_uint64(reply, "active");
            BOOL closing = xpc_dictionary_get_bool(reply, "draining");
            printf("Fullscreen: %s (pid %d, %llu active or exiting)\n", closing ? "stopping" : "ready", pid, count);
            result = stop ? (count || !closing ? 75 : 0) : closing;
        }
        dispatch_semaphore_signal(done);
    });
    long timeout = dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC));
    xpc_connection_cancel(client);
    return timeout ? 1 : result;
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        if (geteuid() == 0) return 1;
        if (argc == 3 && (!strcmp(argv[1], "status") || !strcmp(argv[1], "drain"))) {
            int pid = atoi(argv[2]);
            return pid > 0 ? checkService(pid, !strcmp(argv[1], "drain")) : 1;
        }
        if (argc == 2 && !strcmp(argv[1], "supported")) return loadWindowServer() ? 0 : 1;
        if (argc != 1 || !loadWindowServer()) return 1;
        presentations = [NSCountedSet new];
        listener = xpc_connection_create_mach_service(service, dispatch_get_main_queue(), XPC_CONNECTION_MACH_SERVICE_LISTENER);
        xpc_connection_set_event_handler(listener, ^(xpc_object_t event) {
            if (xpc_get_type(event) == XPC_TYPE_CONNECTION) acceptPeer(event);
            else if (xpc_get_type(event) == XPC_TYPE_ERROR) exit(1);
        });
        xpc_connection_activate(listener);
    }
    dispatch_main();
}
