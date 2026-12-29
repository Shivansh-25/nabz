// The menu bar item, and closing the window into it. Main thread only. Changes nothing outside this process.
//
// The window is hidden, not closed: ui 0.0.26 keeps every closed window with its frames, about 62 MB each time.
#import <AppKit/AppKit.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <malloc/malloc.h>
#import <objc/runtime.h>

#include "pulse.h"

static NSWindow *shown;       // Pulse's one window
static CAMetalLayer *canvas;  // what it draws into
static CGSize full;           // the canvas size to go back to
static BOOL closed, opening;
static uint32_t chosen;       // pid picked in the menu
static NSStatusItem *item;
static NSString *last_text;
static BOOL quits;            // what closing means
static BOOL (*close_as_ui)(id, SEL, NSWindow *);

static CAMetalLayer *find_canvas(NSView *view) {
    if ([view.layer isKindOfClass:CAMetalLayer.class]) return (CAMetalLayer *)view.layer;
    for (NSView *child in view.subviews) {
        CAMetalLayer *found = find_canvas(child);
        if (found) return found;
    }
    return nil;
}

static void open_again(void) {
    if (!closed) {
        if (shown.miniaturized) [shown deminiaturize:nil];
        [shown makeKeyAndOrderFront:nil];
        [NSApp activateIgnoringOtherApps:YES];
        return;
    }
    if (opening) return;
    // Pulse draws one full frame first, then calls pulse_show_window, so no empty window flashes up.
    canvas.drawableSize = full;
    opening = YES;
}

static void fill_menu(void);

@interface PulseMenu : NSObject <NSMenuDelegate>
@end
@implementation PulseMenu
- (void)open:(NSMenuItem *)sender { chosen = (uint32_t)sender.tag; open_again(); }
// Built when somebody looks, so the icons cost nothing until then.
- (void)menuNeedsUpdate:(NSMenu *)menu { (void)menu; fill_menu(); }
@end
static PulseMenu *target;

// Memory pressure as macOS judges it, in the colours Activity Monitor uses. Grey until it is known.
static NSImage *dot_of(uint32_t pressure) {
    NSColor *colour = pressure == 4 ? NSColor.systemRedColor : pressure == 2 ? NSColor.systemYellowColor : pressure == 1 ? NSColor.systemGreenColor : NSColor.systemGrayColor;
    return [NSImage imageWithSize:NSMakeSize(8, 8) flipped:NO drawingHandler:^BOOL(NSRect r) {
        [colour set];
        [[NSBezierPath bezierPathWithOvalInRect:NSInsetRect(r, 0.5, 0.5)] fill];
        return YES;
    }];
}

static void show_pressure(uint32_t pressure) {
    static uint32_t last = UINT32_MAX;
    if (pressure == last) return;
    last = pressure;
    NSString *words = pressure == 4 ? @"Memory pressure is critical" : pressure == 2 ? @"Memory pressure is high" : pressure == 1 ? @"Memory pressure is normal" : @"Memory pressure is not known yet";
    item.button.image = dot_of(pressure);
    // Said in words too, for anyone who cannot tell the colours apart.
    item.button.image.accessibilityDescription = words;
    item.button.toolTip = [@"Pulse. " stringByAppendingString:words];
}

// The hidden layer holds on to the frame it last showed, so it is shown a single dot instead. Twice,
// since there are two frames.
static void free_frames(void) {
    canvas.drawableSize = CGSizeMake(1, 1);
    static id<MTLCommandQueue> queue;
    if (!queue) queue = [canvas.device newCommandQueue];
    for (int i = 0; i < 2; i++) {
        @autoreleasepool {
            id<CAMetalDrawable> dot = [canvas nextDrawable];
            if (!dot) return;
            MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
            pass.colorAttachments[0].texture = dot.texture;
            pass.colorAttachments[0].loadAction = MTLLoadActionClear;
            id<MTLCommandBuffer> work = [queue commandBuffer];
            [[work renderCommandEncoderWithDescriptor:pass] endEncoding];
            [work presentDrawable:dot];
            [work commit];
        }
    }
}

static void hide(void) {
    if (closed) return;
    closed = YES;
    opening = NO;
    [shown orderOut:nil];
    full = canvas.drawableSize;
    if (full.width < 2) { // nothing was drawn yet
        double scale = shown.backingScaleFactor;
        full = CGSizeMake(canvas.bounds.size.width * scale, canvas.bounds.size.height * scale);
    }
    free_frames();
    [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
    malloc_zone_pressure_relief(NULL, 0);
}

static BOOL should_close(id self, SEL cmd, NSWindow *window) {
    if (window != shown) return YES;
    if (quits && close_as_ui) return close_as_ui(self, cmd, window);
    if (window.styleMask & NSWindowStyleMaskFullScreen) {
        __block id once = [NSNotificationCenter.defaultCenter addObserverForName:NSWindowDidExitFullScreenNotification object:window queue:nil usingBlock:^(NSNotification *n) {
            [NSNotificationCenter.defaultCenter removeObserver:once];
            once = nil;
            hide();
        }];
        [window toggleFullScreen:nil];
    } else {
        hide();
    }
    return NO;
}

// The app was opened again from Finder, Spotlight or the Dock.
static BOOL should_reopen(id self, SEL cmd, NSApplication *app, BOOL visible) {
    if (!closed) return YES;
    open_again();
    return NO;
}

void pulse_keep_window(void) {
    if (!NSThread.isMainThread || !NSApp || shown) return;
    for (NSWindow *window in NSApp.windows) {
        CAMetalLayer *layer = window.contentView ? find_canvas(window.contentView) : nil;
        if (!layer || !window.delegate) continue;
        shown = window;
        canvas = layer;
        target = [PulseMenu new];
        // Stays for good: macOS keeps four windows each time an item is hidden or removed.
        item = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
        item.button.imagePosition = NSImageOnly;
        show_pressure(0);
        item.menu = [NSMenu new];
        item.menu.delegate = target;
        // Quit still goes through ui's own path. Only closing is answered here.
        close_as_ui = (BOOL (*)(id, SEL, NSWindow *))class_replaceMethod(object_getClass(window.delegate), @selector(windowShouldClose:), (IMP)should_close, "B@:@");
        if (NSApp.delegate) class_replaceMethod(object_getClass(NSApp.delegate), @selector(applicationShouldHandleReopen:hasVisibleWindows:), (IMP)should_reopen, "B@:@B");
        if (pulse_opened_at_login()) hide();
        return;
    }
}

uint32_t pulse_window_state(void) {
    if (!NSThread.isMainThread || !NSApp) return PULSE_ACTIVE;
    return (NSApp.isActive ? PULSE_ACTIVE : 0) | (closed ? PULSE_CLOSED : 0) | (opening ? PULSE_OPENING : 0);
}

void pulse_quit_on_close(uint32_t on) { quits = on != 0; }

void pulse_show_window(void) {
    if (!closed) return;
    closed = opening = NO;
    [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
    [shown makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
}

uint32_t pulse_chosen(void) { uint32_t pid = chosen; chosen = 0; return pid; }

uint32_t pulse_untouched_s(void) {
    double s = CGEventSourceSecondsSinceLastEventType(kCGEventSourceStateHIDSystemState, kCGAnyInputEventType);
    return s > 0 && s < 1e9 ? (uint32_t)s : 0;
}

void pulse_relax(void) { malloc_zone_pressure_relief(NULL, 0); }

// One vital in the menu: its name, its figure and a level. Looks only; nothing to click.
@interface PulseVital : NSView
@property(copy) NSString *name, *figure, *note;
@property double level;
@end
@implementation PulseVital
- (void)drawRect:(NSRect)dirty {
    (void)dirty;
    double w = self.bounds.size.width, left = 16, right = w - 16;
    NSDictionary *strong = @{ NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:13 weight:NSFontWeightSemibold], NSForegroundColorAttributeName: NSColor.labelColor };
    NSDictionary *soft = @{ NSFontAttributeName: [NSFont systemFontOfSize:11], NSForegroundColorAttributeName: NSColor.secondaryLabelColor };
    [self.name drawAtPoint:NSMakePoint(left, 14) withAttributes:strong];
    if (self.note.length) [self.note drawAtPoint:NSMakePoint(left + [self.name sizeWithAttributes:strong].width + 8, 15.5) withAttributes:soft];
    [self.figure drawAtPoint:NSMakePoint(right - [self.figure sizeWithAttributes:strong].width, 14) withAttributes:strong];
    NSRect track = NSMakeRect(left, 6, right - left, 4);
    [NSColor.quaternaryLabelColor set];
    [[NSBezierPath bezierPathWithRoundedRect:track xRadius:2 yRadius:2] fill];
    track.size.width *= self.level < 0 ? 0 : self.level > 1 ? 1 : self.level;
    if (track.size.width < 4) track.size.width = 4;
    [[NSColor colorWithSRGBRed:0.88 green:0.11 blue:0.20 alpha:1] set];
    [[NSBezierPath bezierPathWithRoundedRect:track xRadius:2 yRadius:2] fill];
}
- (BOOL)isAccessibilityElement { return YES; }
- (NSAccessibilityRole)accessibilityRole { return NSAccessibilityStaticTextRole; }
- (id)accessibilityValue { return [NSString stringWithFormat:@"%@ %@ %@", self.name, self.figure, self.note]; }
@end

enum { MENU_W = 270, FIGURE_X = 216, NAME_W = 146 };

static NSMenuItem *add(NSString *title, SEL action, NSInteger tag) {
    NSMenuItem *row = [item.menu addItemWithTitle:title action:action keyEquivalent:@""];
    row.tag = tag;
    row.target = target;
    return row;
}

static NSImage *icon_of(pid_t pid) {
    NSImage *icon = [[NSRunningApplication runningApplicationWithProcessIdentifier:pid].icon copy];
    if (!icon) icon = [NSImage imageWithSystemSymbolName:@"gearshape" accessibilityDescription:nil];
    icon.size = NSMakeSize(16, 16);
    return icon;
}

// Name on the left, figure in a column on the right. No colours, so macOS can turn it white when chosen.
static NSAttributedString *columns(NSString *name, NSString *figure) {
    NSMutableParagraphStyle *style = [NSMutableParagraphStyle new];
    style.tabStops = @[ [[NSTextTab alloc] initWithTextAlignment:NSTextAlignmentRight location:FIGURE_X options:@{}] ];
    NSDictionary *look = @{ NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:13 weight:NSFontWeightRegular], NSParagraphStyleAttributeName: style };
    NSString *fit = name;
    while (fit.length > 1 && [fit sizeWithAttributes:look].width > NAME_W) {
        NSRange last = [name rangeOfComposedCharacterSequenceAtIndex:fit.length - (fit == name ? 1 : 2)];
        fit = [[name substringToIndex:last.location] stringByAppendingString:@"…"];
    }
    return [[NSAttributedString alloc] initWithString:[NSString stringWithFormat:@"%@\t%@", fit, figure] attributes:look];
}

static void fill_menu(void) {
    @autoreleasepool {
        NSArray<NSString *> *lines = [last_text componentsSeparatedByString:@"\n"];
        [item.menu removeAllItems];
        for (NSUInteger i = 1; i < lines.count; i++) {
            NSArray<NSString *> *parts = [lines[i] componentsSeparatedByString:@"\t"];
            if (parts.count == 4) { // name, figure, level in thousandths, note
                if (i > 1) [item.menu addItem:NSMenuItem.separatorItem];
                PulseVital *vital = [[PulseVital alloc] initWithFrame:NSMakeRect(0, 0, MENU_W, 36)];
                vital.autoresizingMask = NSViewWidthSizable;
                vital.name = parts[0];
                vital.figure = parts[1];
                vital.level = parts[2].doubleValue / 1000;
                vital.note = parts[3];
                NSMenuItem *row = [NSMenuItem new];
                row.view = vital;
                [item.menu addItem:row];
            } else if (parts.count == 3) { // pid, name, figure
                NSMenuItem *row = add(parts[1], @selector(open:), parts[0].integerValue);
                row.attributedTitle = columns(parts[1], parts[2]);
                row.image = icon_of((pid_t)parts[0].intValue);
#if __MAC_OS_X_VERSION_MAX_ALLOWED >= 270000
                // macOS 27 hides menu pictures unless asked. These say which app it is.
                if (@available(macOS 27.0, *)) row.preferredImageVisibility = NSMenuItemImageVisibilityVisible;
#endif
                row.toolTip = [NSString stringWithFormat:@"Show %@ in Pulse", parts[1]];
            }
        }
        if (item.menu.numberOfItems) [item.menu addItem:NSMenuItem.separatorItem];
        add(@"Open Pulse", @selector(open:), 0);
        add(@"Settings…", @selector(open:), PULSE_SETTINGS);
        [item.menu addItem:NSMenuItem.separatorItem];
        add(@"Quit Pulse", @selector(terminate:), 0).target = NSApp;
    }
}

void pulse_menu(const uint8_t *text, size_t len, uint32_t pressure) {
    if (!item) return;
    @autoreleasepool {
        show_pressure(pressure);
        NSString *all = [[NSString alloc] initWithBytes:text length:len encoding:NSUTF8StringEncoding];
        if (!all || [all isEqualToString:last_text]) return;
        last_text = all;
        NSString *figures = [all componentsSeparatedByString:@"\n"][0];
        item.button.imagePosition = figures.length ? NSImageTrailing : NSImageOnly;
        item.button.attributedTitle = [[NSAttributedString alloc] initWithString:(figures.length ? [figures stringByAppendingString:@" "] : @"")
            attributes:@{ NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightRegular] }];
    }
}
