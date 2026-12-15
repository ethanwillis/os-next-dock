#import "dock.h"
#import "desktops.h"
#include <signal.h>

NSString *dockCanonicalAppPath(NSURL *url) {
    if (!url.isFileURL) return nil;
    NSURL *resolved = url.URLByResolvingSymlinksInPath.URLByStandardizingPath;
    if ([resolved.pathExtension caseInsensitiveCompare:@"app"] != NSOrderedSame) return nil;
    NSNumber *isApp = nil;
    if (![resolved getResourceValue:&isApp forKey:NSURLIsApplicationKey error:nil] || !isApp.boolValue) return nil;
    return resolved.path;
}

static void openApplication(NSURL *url) {
    // LaunchServices sends reopen to an existing instance (including hidden
    // apps), rather than just raising whichever window happens to be key.
    NSWorkspaceOpenConfiguration *config = [NSWorkspaceOpenConfiguration configuration];
    config.activates = YES;
    [NSWorkspace.sharedWorkspace openApplicationAtURL:url configuration:config
        completionHandler:^(NSRunningApplication *app, NSError *error) {
            if (error) {
                NSLog(@"ZigDock: opening %@: %@", url.path, error.localizedDescription);
                dispatch_async(dispatch_get_main_queue(), ^{ NSBeep(); });
            }
        }];
}

void dock_open(const char *path) {
    NSURL *url = [NSURL fileURLWithFileSystemRepresentation:path isDirectory:YES relativeToURL:nil];
    NSString *canonical = dockCanonicalAppPath(url);
    if (!canonical) {
        NSLog(@"ZigDock: application no longer available: %@", url.path);
        NSBeep();
        return;
    }
    zdVideoStop();
    uintptr_t token = zdDesktopCurrent() ? dock_preferred_token(canonical.fileSystemRepresentation) : 0;
    if (!token) { openApplication(url); return; }
    NSRunningApplication *app = (__bridge NSRunningApplication *)(void *)token;
    zdDesktopActivate(app, ^{ openApplication(url); });
}

static NSString *regularPath(NSRunningApplication *app) {
    return app.activationPolicy == NSApplicationActivationPolicyRegular && !app.terminated
        ? dockCanonicalAppPath(app.bundleURL) : nil;
}

static char workspaceContext, policyContext;

@interface DockWorkspace : NSObject <NSApplicationDelegate>
@end

@implementation DockWorkspace {
    // Keep the exact objects that received KVO registrations. Workspace may
    // supply an equal, but not identical, object in a removal notification.
    NSMutableSet<NSRunningApplication *> *_observed;
    dispatch_source_t _signals[2];
    BOOL _asleep, _inactive, _terminating;
}

- (void)watch:(NSRunningApplication *)app {
    if ([app isEqual:NSRunningApplication.currentApplication] || !app.bundleURL || [_observed containsObject:app]) return;
    [_observed addObject:app];
    [app addObserver:self forKeyPath:@"activationPolicy" options:NSKeyValueObservingOptionInitial context:&policyContext];
}

- (uintptr_t)tokenForApp:(NSRunningApplication *)app {
    return (uintptr_t)(__bridge void *)(app ? [_observed member:app] : nil);
}

- (void)replayDesktopApps {
    for (NSRunningApplication *app in _observed)
        if (regularPath(app)) zdDesktopApp(app, true);
    NSRunningApplication *front = NSWorkspace.sharedWorkspace.frontmostApplication;
    NSRunningApplication *original = front ? [_observed member:front] : nil;
    if (original) zdDesktopActivated(original);
}

- (void)appActivated:(NSNotification *)note {
    uintptr_t token = [self tokenForApp:note.userInfo[NSWorkspaceApplicationKey]];
    dock_process_activated(token);
    if (token) zdDesktopActivated((__bridge NSRunningApplication *)(void *)token);
}

- (void)sessionChanged:(NSNotification *)note {
    if ([note.name isEqual:NSWorkspaceScreensDidSleepNotification]) _asleep = YES;
    else if ([note.name isEqual:NSWorkspaceScreensDidWakeNotification]) _asleep = NO;
    else _inactive = [note.name isEqual:NSWorkspaceSessionDidResignActiveNotification];
    if (_asleep || _inactive) dock_switch_end(false);
    zdDesktopPause(_asleep || _inactive);
}

- (void)screensChanged:(NSNotification *)note {
    zdDesktopScreensChanged();
}

- (void)unwatch:(NSRunningApplication *)app {
    NSRunningApplication *original = [_observed member:app];
    if (!original) return;
    [original removeObserver:self forKeyPath:@"activationPolicy" context:&policyContext];
    zdDesktopApp(original, false);
    dock_process_down((uintptr_t)(__bridge void *)original);
    [_observed removeObject:original];
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary *)change context:(void *)context {
    if (context == &policyContext) {
        NSRunningApplication *app = object;
        uintptr_t token = (uintptr_t)(__bridge void *)app;
        NSString *path = regularPath(app);
        zdDesktopApp(app, path != nil);
        if (path) {
            dock_process_up(token, path.fileSystemRepresentation);
            if (app.active) dock_process_activated(token);
        } else dock_process_down(token);
    } else if (context == &workspaceContext) {
        NSKeyValueChange kind = [change[NSKeyValueChangeKindKey] unsignedIntegerValue];
        if (kind == NSKeyValueChangeSetting) {
            NSArray *snapshot = NSWorkspace.sharedWorkspace.runningApplications;
            if (_observed.count) {
                NSSet *live = [NSSet setWithArray:snapshot];
                for (NSRunningApplication *app in _observed.allObjects) {
                    if (![live containsObject:app]) [self unwatch:app];
                }
            }
            for (NSRunningApplication *app in snapshot) [self watch:app];
        } else {
            if (kind != NSKeyValueChangeInsertion)
                for (NSRunningApplication *app in change[NSKeyValueChangeOldKey]) [self unwatch:app];
            if (kind != NSKeyValueChangeRemoval)
                for (NSRunningApplication *app in change[NSKeyValueChangeNewKey]) [self watch:app];
        }
    } else {
        [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
    }
}

- (void)applicationDidFinishLaunching:(NSNotification *)note {
    @autoreleasepool {
        _observed = [NSMutableSet new];
        [NSWorkspace.sharedWorkspace addObserver:self forKeyPath:@"runningApplications"
            options:NSKeyValueObservingOptionInitial | NSKeyValueObservingOptionOld | NSKeyValueObservingOptionNew
            context:&workspaceContext];
        NSNotificationCenter *events = NSWorkspace.sharedWorkspace.notificationCenter;
        [events addObserver:self selector:@selector(appActivated:) name:NSWorkspaceDidActivateApplicationNotification object:nil];
        for (NSNotificationName name in @[NSWorkspaceSessionDidResignActiveNotification, NSWorkspaceSessionDidBecomeActiveNotification,
                                          NSWorkspaceScreensDidSleepNotification, NSWorkspaceScreensDidWakeNotification])
            [events addObserver:self selector:@selector(sessionChanged:) name:name object:nil];
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(screensChanged:)
            name:NSApplicationDidChangeScreenParametersNotification object:nil];
        // Ctrl-C in a preview and launchd bootout both need orderly window restoration.
        const int signals[] = { SIGINT, SIGTERM };
        for (unsigned i = 0; i < 2; ++i) {
            signal(signals[i], SIG_IGN);
            _signals[i] = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, signals[i], 0, dispatch_get_main_queue());
            dispatch_source_set_event_handler(_signals[i], ^{ [NSApp terminate:nil]; });
            dispatch_activate(_signals[i]);
        }
        dock_ui_start();
        dock_keys_start();
        zdDesktopsStart();
    }
}

- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender {
    if (!_terminating) {
        _terminating = YES;
        zdDesktopsStop(^{ [sender replyToApplicationShouldTerminate:YES]; });
    }
    return NSTerminateLater;
}

- (void)applicationWillTerminate:(NSNotification *)note {
    for (unsigned i = 0; i < 2; ++i) dispatch_source_cancel(_signals[i]);
    dock_keys_stop();
}

- (void)dealloc {
    if (!_observed) return;
    [NSWorkspace.sharedWorkspace.notificationCenter removeObserver:self];
    [NSWorkspace.sharedWorkspace removeObserver:self forKeyPath:@"runningApplications" context:&workspaceContext];
    for (NSRunningApplication *app in _observed)
        [app removeObserver:self forKeyPath:@"activationPolicy" context:&policyContext];
}
@end

void dockReplayDesktopApps(void) {
    [(DockWorkspace *)NSApp.delegate replayDesktopApps];
}

uintptr_t dock_front_token(void) {
    return [(DockWorkspace *)NSApp.delegate tokenForApp:NSWorkspace.sharedWorkspace.frontmostApplication];
}

void dock_activate_token(uintptr_t instance) {
    // Model supplies an instance still retained by _observed. Hold it across
    // the next run-loop turn, after the Command release has been forwarded.
    NSRunningApplication *target = (__bridge NSRunningApplication *)(void *)instance;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (target.terminated || target.activationPolicy != NSApplicationActivationPolicyRegular) return;
        zdVideoStop();
        zdDesktopActivate(target, ^{
            if (target.hidden) [target unhide];
            if (![target activateWithOptions:zdDesktopCurrent() ? 0 : NSApplicationActivateAllWindows]) NSBeep();
        });
    });
}

void dock_run(void) {
    @autoreleasepool {
        NSApplication *application = NSApplication.sharedApplication;
        [application setActivationPolicy:NSApplicationActivationPolicyAccessory];
        __attribute__((objc_precise_lifetime)) DockWorkspace *workspace = [DockWorkspace new];
        application.delegate = workspace;
        [application run];
    }
}
