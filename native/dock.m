// The Dock icon of the unbundled binary, and whether anyone can see the window. Changes nothing outside this process.
#import <AppKit/AppKit.h>
#import <QuartzCore/CAMetalLayer.h>

#include "pulse.h"

static void set_icon(void) {
    // The .app already has a multi-resolution icon. The bare binary has no resources.
    if ([NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleIconFile"]) return;

    static const unsigned char svg[] = {
        #embed "../packaging/Pulse.svg"
    };
    @autoreleasepool {
        NSData *data = [NSData dataWithBytes:svg length:sizeof(svg)];
        NSImage *icon = [[NSImage alloc] initWithData:data];
        if (icon) NSApp.applicationIconImage = icon;
    }
}

void pulse_set_dock_icon(void) {
    if (NSApp) {
        set_icon();
    } else {
        // Called before the application exists: run once the main loop is up.
        dispatch_async(dispatch_get_main_queue(), ^{ set_icon(); });
    }
}

static void lean_view(NSView *view) {
    if ([view.layer isKindOfClass:CAMetalLayer.class]) ((CAMetalLayer *)view.layer).maximumDrawableCount = 2;
    for (NSView *child in view.subviews) lean_view(child);
}

// A third frame only helps a window that is always late. At 60 frames a second Pulse is not.
void pulse_lean_window(void) {
    if (!NSThread.isMainThread || !NSApp) return;
    for (NSWindow *window in NSApp.windows) lean_view(window.contentView);
}

// Main thread only. Answers "visible" whenever it cannot tell, so drawing never stops by mistake.
uint32_t pulse_window_visible(void) {
    if (!NSThread.isMainThread || !NSApp) return 1;
    @autoreleasepool {
        BOOL any = NO;
        for (NSWindow *window in NSApp.windows) {
            if (window.level != NSNormalWindowLevel) continue;
            any = YES;
            if (!NSApp.isHidden && window.isVisible && !window.isMiniaturized
                && (window.occlusionState & NSWindowOcclusionStateVisible)) return 1;
        }
        return any ? 0 : 1;
    }
}
