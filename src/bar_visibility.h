#pragma once
#import <AppKit/AppKit.h>

@protocol ZDBarInteraction <NSObject>
- (BOOL)usingBar;
@end

// Controls the existing nonactivating panel. Hidden means ordered out, not transparent.
@interface ZDBarVisibility : NSObject
@property (nonatomic) BOOL autoHides;
- (instancetype)initWithBar:(NSView<ZDBarInteraction> *)bar;
- (void)toggle;
- (void)dismiss; // after choosing an app; never hides an always-visible bar
- (void)interactionChanged;
@end
