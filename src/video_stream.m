// ZigDock Video: a short-lived accessory launched by ZigDock with a stdin pipe.
// It asks the system picker for exactly one window, mirrors that window with
// one ScreenCaptureKit stream into one AVSampleBufferDisplayLayer, and exits on
// the first stop request: EOF on stdin (parent stop or death), Escape, a click
// while presenting, picker cancel, or any source/stream/renderer failure.
// Nothing is written to disk, no shareable-content inventory is taken, no
// audio is captured and no broader permission is ever requested.
#import <AppKit/AppKit.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#include <errno.h>
#include <math.h>
#include <stdatomic.h>
#include <unistd.h>
#include "video.h"

#if !__has_feature(objc_arc)
#error "video_stream.m must be compiled with -fobjc-arc"
#endif

typedef NS_ENUM(NSInteger, ZDVideoState) {
    ZDVideoPicking,
    ZDVideoStarting,
    ZDVideoSelecting,
    ZDVideoPresenting,
    ZDVideoStopping,
};

static const int64_t kFirstFrameDeadline = 5 * NSEC_PER_SEC;
static const int64_t kStopGrace = 2 * NSEC_PER_SEC; // never linger on a stuck teardown
static const CGFloat kContentTolerance = 0.5;

static void ZDVideoFirstFrame(CGSize sample);
static void ZDVideoSourceEnded(NSString *why);

#pragma mark Sample output (sample queue)

@interface ZDVideoOutput : NSObject <SCStreamOutput>
- (instancetype)initWithRenderer:(AVSampleBufferVideoRenderer *)renderer;
- (void)cancel; // any thread; no further frames or main-thread reports
@end

@implementation ZDVideoOutput {
    AVSampleBufferVideoRenderer *_renderer; // immutable after init
    atomic_bool _done;
    // Sample queue only.
    bool _started, _tracking;
    CGSize _content;
}

- (instancetype)initWithRenderer:(AVSampleBufferVideoRenderer *)renderer {
    if ((self = [super init])) _renderer = renderer;
    return self;
}

- (void)cancel {
    atomic_store(&_done, true);
}

- (void)end:(NSString *)why {
    if (atomic_exchange(&_done, true)) return;
    dispatch_async(dispatch_get_main_queue(), ^{ ZDVideoSourceEnded(why); });
}

- (void)stream:(SCStream *)stream didOutputSampleBuffer:(CMSampleBufferRef)sample ofType:(SCStreamOutputType)type {
    if (type != SCStreamOutputTypeScreen || atomic_load(&_done) || !CMSampleBufferIsValid(sample)) return;
    CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sample, true);
    if (!attachments || CFArrayGetCount(attachments) < 1) return;
    CFMutableDictionaryRef info = (CFMutableDictionaryRef)CFArrayGetValueAtIndex(attachments, 0);
    CFTypeRef statusValue = CFDictionaryGetValue(info, (__bridge CFStringRef)SCStreamFrameInfoStatus);
    NSInteger status;
    if (!statusValue || CFGetTypeID(statusValue) != CFNumberGetTypeID() ||
        !CFNumberGetValue((CFNumberRef)statusValue, kCFNumberNSIntegerType, &status)) return;
    switch ((SCFrameStatus)status) {
        case SCFrameStatusIdle: return; // unchanged content; the layer keeps the last frame
        case SCFrameStatusComplete: case SCFrameStatusStarted: break;
        case SCFrameStatusBlank: [self end:@"the selected window went blank"]; return;
        case SCFrameStatusSuspended: [self end:@"the selected window stopped updating"]; return;
        case SCFrameStatusStopped: [self end:@"the selected window's stream stopped"]; return;
        default: return;
    }
    CVImageBufferRef image = CMSampleBufferGetImageBuffer(sample);
    if (!image) return;
    if (_renderer.status == AVQueuedSampleBufferRenderingStatusFailed) {
        [self end:[NSString stringWithFormat:@"video renderer failed: %@", _renderer.error.localizedDescription ?: @"unknown error"]];
        return;
    }

    // A resized source would be miscropped; a moved one is fine.
    CFTypeRef rectValue = CFDictionaryGetValue(info, (__bridge CFStringRef)SCStreamFrameInfoContentRect);
    CGRect content;
    if (rectValue && CFGetTypeID(rectValue) == CFDictionaryGetTypeID() &&
        CGRectMakeWithDictionaryRepresentation((CFDictionaryRef)rectValue, &content)) {
        if (!_tracking) {
            _tracking = true;
            _content = content.size;
        } else if (fabs(content.size.width - _content.width) > kContentTolerance ||
                   fabs(content.size.height - _content.height) > kContentTolerance) {
            [self end:@"the selected window changed size"];
            return;
        }
    }
    if (!_renderer.readyForMoreMediaData) return; // drop rather than queue
    if (!_started) {
        size_t width = CVPixelBufferGetWidth(image), height = CVPixelBufferGetHeight(image);
        if (!width || !height) return;
        _started = true;
        CGSize size = CGSizeMake(width, height);
        dispatch_async(dispatch_get_main_queue(), ^{ ZDVideoFirstFrame(size); }); // geometry only, never the image
    }
    CFDictionarySetValue(info, kCMSampleAttachmentKey_DisplayImmediately, kCFBooleanTrue);
    [_renderer enqueueSampleBuffer:sample];
}

@end

#pragma mark Controller (main thread)

@interface ZDVideoController : NSObject <NSApplicationDelegate, SCContentSharingPickerObserver, SCStreamDelegate>
- (void)firstFrame:(CGSize)sample;
- (void)stopWithFailure:(NSString *)failure;
- (void)parentGone;
- (void)presenting;
@end

static ZDVideoController *gController;

@implementation ZDVideoController {
    ZDVideoState _state;
    BOOL _observing, _exited, _parentGone;
    SCContentSharingPickerConfiguration *_pickerConfig;
    SCStream *_stream;
    ZDVideoOutput *_output;
    AVSampleBufferDisplayLayer *_display;
    dispatch_queue_t _samples;
    dispatch_source_t _deadline;
}

- (void)applicationDidFinishLaunching:(NSNotification *)note {
    [self watchParent];
    SCContentSharingPickerConfiguration *config = [SCContentSharingPickerConfiguration new];
    config.allowedPickerModes = SCContentSharingPickerModeSingleWindow;
    config.excludedBundleIDs = @[ @"local.zigdock.bar", @"local.zigdock.video" ];
    config.allowsChangingSelectedContent = NO;
    _pickerConfig = config;
    SCContentSharingPicker *picker = SCContentSharingPicker.sharedPicker;
    picker.defaultConfiguration = config;
    picker.maximumStreamCount = @1;
    [picker addObserver:self];
    _observing = YES;
    picker.active = YES;
    [picker presentPickerUsingContentStyle:SCShareableContentStyleWindow];
}

- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender {
    [self stopWithFailure:nil]; // the stop path exits the process itself
    return NSTerminateCancel;
}

// The parent holds the pipe's writer; EOF means stop or parent death. No polling.
- (void)watchParent {
    NSFileHandle.fileHandleWithStandardInput.readabilityHandler = ^(NSFileHandle *handle) {
        char buffer[64];
        ssize_t n = read(handle.fileDescriptor, buffer, sizeof buffer);
        if (n > 0 || (n < 0 && (errno == EINTR || errno == EAGAIN))) return; // stray input is ignored
        handle.readabilityHandler = nil;
        // Common modes also reach a modal failure alert.
        CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, ^{ [gController parentGone]; });
        CFRunLoopWakeUp(CFRunLoopGetMain());
    };
}

- (void)parentGone {
    _parentGone = YES;
    if (_exited) exit(0); // already torn down, possibly showing an error
    [self stopWithFailure:nil];
}

#pragma mark Picker

- (void)contentSharingPicker:(SCContentSharingPicker *)picker didCancelForStream:(SCStream *)stream {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_state == ZDVideoPicking) [self stopWithFailure:nil]; // cancel is silent
    });
}

- (void)contentSharingPickerStartDidFailWithError:(NSError *)error {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_state == ZDVideoPicking)
            [self stopWithFailure:error.localizedDescription ?: @"The window picker could not start."];
    });
}

- (void)contentSharingPicker:(SCContentSharingPicker *)picker didUpdateWithFilter:(SCContentFilter *)filter forStream:(SCStream *)stream {
    dispatch_async(dispatch_get_main_queue(), ^{ [self picked:filter stream:stream]; });
}

// Exactly one fresh single-window selection starts the stream; later updates are ignored.
- (void)picked:(SCContentFilter *)filter stream:(SCStream *)stream {
    if (_state != ZDVideoPicking) return;
    if (stream || !filter || filter.style != SCShareableContentStyleWindow) {
        [self stopWithFailure:@"The picker did not return a single window."];
        return;
    }
    _state = ZDVideoStarting;
    CGRect rect = filter.contentRect;
    ZDVideoSize size = zd_video_size(rect.size.width, rect.size.height, filter.pointPixelScale);
    if (!size.width || !size.height) {
        [self stopWithFailure:@"The selected window has no usable size."];
        return;
    }
    SCStreamConfiguration *config = [SCStreamConfiguration new];
    config.width = size.width;
    config.height = size.height;
    config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    config.queueDepth = 3;
    config.minimumFrameInterval = CMTimeMake(1, 60);
    config.capturesAudio = NO;
    config.showsCursor = NO;
    config.ignoreShadowsSingleWindow = YES;
    config.scalesToFit = YES;
    config.preservesAspectRatio = YES;

    _display = [AVSampleBufferDisplayLayer new];
    _display.videoGravity = AVLayerVideoGravityResize;
    _output = [[ZDVideoOutput alloc] initWithRenderer:_display.sampleBufferRenderer];
    _stream = [[SCStream alloc] initWithFilter:filter configuration:config delegate:self];
    [SCContentSharingPicker.sharedPicker setConfiguration:_pickerConfig forStream:_stream];
    _samples = dispatch_queue_create("local.zigdock.video.samples", DISPATCH_QUEUE_SERIAL);
    NSError *error = nil;
    if (![_stream addStreamOutput:_output type:SCStreamOutputTypeScreen sampleHandlerQueue:_samples error:&error]) {
        [self stopWithFailure:error.localizedDescription ?: @"The window stream could not be configured."];
        return;
    }
    SCStream *started = _stream;
    [started startCaptureWithCompletionHandler:^(NSError *startError) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self stream:started startedWithError:startError]; });
    }];
}

- (void)stream:(SCStream *)stream startedWithError:(NSError *)error {
    if (stream != _stream || _state != ZDVideoStarting) return; // stale or already past the first frame
    if (error) {
        [self stopWithFailure:error.localizedDescription ?: @"The window stream could not start."];
        return;
    }
    __weak ZDVideoController *weakSelf = self;
    _deadline = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(_deadline, dispatch_time(DISPATCH_TIME_NOW, kFirstFrameDeadline), DISPATCH_TIME_FOREVER, NSEC_PER_SEC / 10);
    dispatch_source_set_event_handler(_deadline, ^{
        [weakSelf stopWithFailure:@"The selected window sent no picture within 5 seconds."];
    });
    dispatch_activate(_deadline);
}

- (void)cancelDeadline {
    if (!_deadline) return;
    dispatch_source_cancel(_deadline);
    _deadline = nil;
}

- (void)firstFrame:(CGSize)sample {
    if (_state != ZDVideoStarting) return;
    [self cancelDeadline];
    _state = ZDVideoSelecting;
    if (!zdVideoPanelOpen(_display, sample)) [self stopWithFailure:nil]; // no screen: cancel
}

- (void)presenting {
    if (_state == ZDVideoSelecting) _state = ZDVideoPresenting;
}

#pragma mark Stream delegate (any queue)

- (void)stream:(SCStream *)stream didStopWithError:(NSError *)error {
    BOOL user = [error.domain isEqualToString:SCStreamErrorDomain] && error.code == SCStreamErrorUserStopped;
    NSString *why = user ? nil : (error.localizedDescription ?: @"The window stream stopped.");
    dispatch_async(dispatch_get_main_queue(), ^{
        if (stream == self->_stream) [self stopWithFailure:why];
    });
}

- (void)userDidStopStream:(SCStream *)stream {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (stream == self->_stream) [self stopWithFailure:nil];
    });
}

#pragma mark Single stop path

// Idempotent. Failures before anything is shown get an alert; afterwards a
// failure only dismisses (and is logged) so stale content never lingers.
- (void)stopWithFailure:(NSString *)failure {
    if (_state == ZDVideoStopping) return;
    if (failure) NSLog(@"ZigDock Video: %@", failure);
    NSString *alert = _state < ZDVideoSelecting ? failure : nil;
    _state = ZDVideoStopping;
    zdVideoPanelClose();
    [self cancelDeadline];
    SCContentSharingPicker *picker = SCContentSharingPicker.sharedPicker;
    if (_observing) [picker removeObserver:self];
    _observing = NO;
    picker.active = NO;
    [_output cancel];

    AVSampleBufferVideoRenderer *renderer = _display.sampleBufferRenderer;
    void (^flush)(void) = ^{
        if (!renderer) { [self exitWithAlert:alert]; return; }
        [renderer flushWithRemovalOfDisplayedImage:YES completionHandler:^{
            dispatch_async(dispatch_get_main_queue(), ^{ [self exitWithAlert:alert]; });
        }];
    };
    SCStream *stream = _stream;
    if (stream) {
        [stream removeStreamOutput:_output type:SCStreamOutputTypeScreen error:NULL];
        [stream stopCaptureWithCompletionHandler:^(NSError *error) {
            dispatch_async(dispatch_get_main_queue(), flush);
        }];
    } else {
        flush();
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, kStopGrace), dispatch_get_main_queue(), ^{
        [self exitWithAlert:alert];
    });
}

- (void)exitWithAlert:(NSString *)alert {
    if (_exited) return;
    _exited = YES;
    _stream = nil;
    _output = nil;
    _display = nil;
    _samples = nil;
    _pickerConfig = nil;
    if (!alert || _parentGone) exit(0);
    // Outside the main dispatch queue so parent EOF can still abort the modal.
    [self performSelector:@selector(showFailure:) withObject:alert afterDelay:0 inModes:@[ NSRunLoopCommonModes ]];
}

- (void)showFailure:(NSString *)reason {
    NSAlert *alert = [NSAlert new];
    alert.alertStyle = NSAlertStyleWarning;
    alert.messageText = @"Video view unavailable";
    alert.informativeText = reason;
    [alert addButtonWithTitle:@"OK"];
    [NSApp activate];
    [alert runModal];
    exit(1);
}

@end

static void ZDVideoFirstFrame(CGSize sample) {
    [gController firstFrame:sample];
}

static void ZDVideoSourceEnded(NSString *why) {
    [gController stopWithFailure:why];
}

void zdVideoPresenting(void) {
    [gController presenting];
}

void zdVideoExit(void) {
    [gController stopWithFailure:nil];
}

void zd_video_run(void) {
    @autoreleasepool {
        NSApplication *application = NSApplication.sharedApplication;
        [application setActivationPolicy:NSApplicationActivationPolicyAccessory];
        gController = [ZDVideoController new];
        application.delegate = gController;
        [application run];
    }
    exit(0);
}
