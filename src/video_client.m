#import "desktops.h"
#import "dock.h"

// Keep all media frameworks out of the login process. The other end of this
// pipe gets EOF even if the parent is killed without running its exit path.
static NSTask *viewer;
static NSFileHandle *stopWriter;

static NSURL *viewerURL(void) {
    return [NSBundle.mainBundle.bundleURL URLByAppendingPathComponent:
        @"Contents/Helpers/ZigDockVideo.app/Contents/MacOS/zig-dock-video"];
}

bool zdVideoAvailable(void) {
    if (@available(macOS 14.0, *)) return [NSFileManager.defaultManager isExecutableFileAtPath:viewerURL().path];
    return false;
}

bool zdVideoActive(void) { return viewer != nil; }

void zdVideoStop(void) {
    [stopWriter closeAndReturnError:NULL];
    stopWriter = nil;
}

void zdVideoToggle(void) {
    if (viewer) { zdVideoStop(); return; }
    if (zdDesktopBusy() || dock_switch_count() || !dockBarPrepareDesktopChange()) return;
    NSTask *task = [NSTask new];
    NSPipe *pipe = [NSPipe pipe];
    task.executableURL = viewerURL();
    task.standardInput = pipe;
    task.terminationHandler = ^(NSTask *ended) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (viewer != ended) return;
            zdVideoStop();
            viewer = nil;
        });
    };
    NSError *error = nil;
    if (![task launchAndReturnError:&error]) {
        NSLog(@"ZigDock: cannot open fullscreen video: %@", error.localizedDescription);
        NSBeep();
        return;
    }
    viewer = task;
    stopWriter = pipe.fileHandleForWriting;
}
