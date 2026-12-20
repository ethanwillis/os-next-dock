// A presentation on another display or in a background app must not hide the bar.
// Darwin notify holds the current count as well as delivering changes, so starting
// the bar or switching apps mid-presentation doesn't require polling the helper.
#pragma once
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#include <notify.h>
#include <unistd.h>

static inline NSString *zdPresentationName(pid_t pid, CGDirectDisplayID display) {
    return [NSString stringWithFormat:@"user.uid.%u.local.zigdock.fullscreen.%d.%u", getuid(), pid, display];
}
