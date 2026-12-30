// The menu bar item, and closing the window into it. Main thread only. Changes nothing outside this process.
//
// The window is hidden, not closed: ui 0.0.26 keeps every closed window with its frames, about 62 MB each time.
#import <AppKit/AppKit.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <dlfcn.h>
#import <malloc/malloc.h>
#import <objc/runtime.h>

#include "nabz.h"

static NSWindow *shown;       // Nabz's one window
static CAMetalLayer *canvas;  // what it draws into
static CGSize full;           // the canvas size to go back to
static BOOL closed, opening, looking; // looking: the menu is open
static uint32_t chosen;       // pid picked in the menu
static NSStatusItem *item;
static NSString *last_text;
static uint32_t last_dot = 1;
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
    // Nabz draws one full frame first, then calls nabz_show_window, so no empty window flashes up.
    canvas.drawableSize = full;
    opening = YES;
}

static void fill_menu(void);

@interface NabzMenu : NSObject <NSMenuDelegate>
@end
@implementation NabzMenu
- (void)open:(NSMenuItem *)sender { chosen = (uint32_t)sender.tag; if (chosen != NABZ_RESTART) open_again(); } // a restart wants no window
- (void)menuWillOpen:(NSMenu *)menu { (void)menu; looking = YES; }
- (void)menuDidClose:(NSMenu *)menu { (void)menu; looking = NO; }
// Built when somebody looks, so the icons cost nothing until then.
- (void)menuNeedsUpdate:(NSMenu *)menu { (void)menu; fill_menu(); }
@end
static NabzMenu *target;

// ---- the pressure dot -------------------------------------------------------------------------------
//
// A round dot for memory pressure exactly as macOS reports it: green, orange or red. Grey until it is known.

static NSColor *rgb(uint32_t c, double alpha) {
    return [NSColor colorWithSRGBRed:(c >> 16) / 255.0 green:(c >> 8 & 255) / 255.0 blue:(c & 255) / 255.0 alpha:alpha];
}

static NSImage *dot_of(uint32_t pressure) {
    NSImage *image = [NSImage imageWithSize:NSMakeSize(12, 18) flipped:NO drawingHandler:^BOOL(NSRect r) {
        (void)r;
        // macOS's own colours, which follow the menu bar they are drawn on.
        NSColor *colour = pressure == 4 ? NSColor.systemRedColor : pressure == 2 ? NSColor.systemOrangeColor : pressure == 1 ? NSColor.systemGreenColor : NSColor.tertiaryLabelColor;
        [colour set];
        [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(2, 5, 8, 8)] fill];
        return YES;
    }];
    image.cacheMode = NSImageCacheNever; // the same image is drawn on light and on dark menu bars
    return image;
}

static NSString *pressure_words(uint32_t pressure) {
    return pressure == 4 ? @"Memory pressure is critical" : pressure == 2 ? @"Memory pressure is high" : pressure == 1 ? @"Memory pressure is normal" : @"Memory pressure is not known yet";
}

// The picture is only made anew when the pressure or the choice changes. Said in words too, for anyone who cannot tell
// the colours apart, and also with the dot turned off.
static void show_pressure(uint32_t pressure, BOOL dot) {
    static uint32_t last = UINT32_MAX;
    uint32_t key = pressure * 2 + (dot ? 1 : 0);
    if (key == last) return;
    last = key;
    NSString *words = pressure_words(pressure);
    item.button.image = dot ? dot_of(pressure) : nil;
    item.button.image.accessibilityDescription = words;
    item.button.toolTip = [@"Nabz. " stringByAppendingString:words];
    item.button.accessibilityHelp = words;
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

void nabz_keep_window(void) {
    if (!NSThread.isMainThread || !NSApp || shown) return;
    for (NSWindow *window in NSApp.windows) {
        CAMetalLayer *layer = window.contentView ? find_canvas(window.contentView) : nil;
        if (!layer || !window.delegate) continue;
        shown = window;
        canvas = layer;
        target = [NabzMenu new];
        // Stays for good: macOS keeps four windows each time an item is hidden or removed.
        item = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
        item.button.imagePosition = NSImageOnly;
        show_pressure(0, YES);
        item.menu = [NSMenu new];
        item.menu.delegate = target;
        // Quit still goes through ui's own path. Only closing is answered here.
        close_as_ui = (BOOL (*)(id, SEL, NSWindow *))class_replaceMethod(object_getClass(window.delegate), @selector(windowShouldClose:), (IMP)should_close, "B@:@");
        if (NSApp.delegate) class_replaceMethod(object_getClass(NSApp.delegate), @selector(applicationShouldHandleReopen:hasVisibleWindows:), (IMP)should_reopen, "B@:@B");
        // After an update that happened with the window closed, it stays closed.
        if (nabz_opened_at_login() || nabz_update_relaunch() == NABZ_RELAUNCH_CLOSED) hide();
        return;
    }
}

uint32_t nabz_window_state(void) {
    if (!NSThread.isMainThread || !NSApp) return NABZ_ACTIVE;
    return (NSApp.isActive ? NABZ_ACTIVE : 0) | (closed ? NABZ_CLOSED : 0) | (opening ? NABZ_OPENING : 0) | (looking ? NABZ_MENU_OPEN : 0)
        | (NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion ? NABZ_REDUCE_MOTION : 0);
}

void nabz_quit_on_close(uint32_t on) { quits = on != 0; }

void nabz_show_window(void) {
    if (!closed) return;
    closed = opening = NO;
    [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
    [shown makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
}

uint32_t nabz_chosen(void) { uint32_t pid = chosen; chosen = 0; return pid; }

uint32_t nabz_untouched_s(void) {
    double s = CGEventSourceSecondsSinceLastEventType(kCGEventSourceStateHIDSystemState, kCGAnyInputEventType);
    return s > 0 && s < 1e9 ? (uint32_t)s : 0;
}

void nabz_relax(void) { malloc_zone_pressure_relief(NULL, 0); }

uint32_t nabz_version(uint8_t *out, size_t cap) {
    @autoreleasepool {
        id version = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
        if (![version isKindOfClass:NSString.class]) return 0;
        const char *s = [version UTF8String];
        size_t n = strlen(s);
        if (!n || n >= cap) return 0;
        memcpy(out, s, n);
        return (uint32_t)n;
    }
}

enum { MENU_W = 270, FIGURE_X = 216, NAME_W = 146, STATUS_W = 238 };

static void draw_right(NSString *s, double right, double y, NSDictionary *look) {
    [s drawAtPoint:NSMakePoint(right - [s sizeWithAttributes:look].width, y) withAttributes:look];
}

static void rounded(NSRect r, double radius, NSColor *colour) {
    [colour set];
    [[NSBezierPath bezierPathWithRoundedRect:r xRadius:radius yRadius:radius] fill];
}

static NSString *const PART[4] = { @"App", @"Wired", @"Compressed", @"Cached" };

// One vital in the menu: its name, its figure and a level. Memory shows what it is made of instead of
// one level. Looks only; nothing to click.
@interface NabzVital : NSView
@property(copy) NSString *name, *figure, *note;
@property(copy) NSArray<NSString *> *parts; // the "parts" line, split; nil for CPU
@property double level;
@end
@implementation NabzVital
- (BOOL)isFlipped { return YES; }
- (NSDictionary *)strong { return @{ NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:13 weight:NSFontWeightSemibold], NSForegroundColorAttributeName: NSColor.labelColor }; }
- (NSDictionary *)soft { return @{ NSFontAttributeName: [NSFont systemFontOfSize:11], NSForegroundColorAttributeName: NSColor.secondaryLabelColor }; }
// The pressure note sits beside the name, or under it when the figure leaves no room.
- (BOOL)noteBelow {
    double room = MENU_W - 32; // the width its height was worked out for
    return self.note.length && [self.name sizeWithAttributes:self.strong].width + [self.note sizeWithAttributes:self.soft].width + [self.figure sizeWithAttributes:self.strong].width + 16 > room;
}
- (double)tall { return !self.parts ? 36 : self.noteBelow ? 111 : 96; }
- (void)drawRect:(NSRect)dirty {
    (void)dirty;
    double left = 16, right = self.bounds.size.width - 16;
    NSDictionary *strong = self.strong, *soft = self.soft;
    BOOL below = self.noteBelow;
    [self.name drawAtPoint:NSMakePoint(left, 6) withAttributes:strong];
    if (self.note.length) [self.note drawAtPoint:below ? NSMakePoint(left, 23) : NSMakePoint(left + [self.name sizeWithAttributes:strong].width + 8, 7.5) withAttributes:soft];
    draw_right(self.figure, right, 6, strong);
    double y = below ? 41 : 26;
    NSRect track = NSMakeRect(left, y, right - left, 4);
    if (!self.parts) {
        rounded(track, 2, NSColor.quaternaryLabelColor);
        track.size.width *= self.level < 0 ? 0 : self.level > 1 ? 1 : self.level;
        if (track.size.width < 4) track.size.width = 4;
        rounded(track, 2, rgb(0xe01c33, 1));
        return;
    }
    // The window's colours, adjusted only where one gets lost in the menu. Cached is the quiet one.
    BOOL dark = [[self.effectiveAppearance bestMatchFromAppearancesWithNames:@[ NSAppearanceNameAqua, NSAppearanceNameDarkAqua ]] isEqualToString:NSAppearanceNameDarkAqua];
    NSColor *colour[4] = { rgb(0xd8152d, 1), rgb(dark ? 0x9e1b2e : 0x7c0d1d, 1), rgb(dark ? 0xf4707a : 0xe04f5e, 1), rgb(0x6b5a58, dark ? 1 : 0.55) };
    [NSGraphicsContext saveGraphicsState];
    [[NSBezierPath bezierPathWithRoundedRect:track xRadius:2 yRadius:2] addClip];
    [NSColor.quaternaryLabelColor set];
    NSRectFillUsingOperation(track, NSCompositingOperationSourceOver);
    double x = left;
    for (int i = 0; i < 4; i++) {
        double share = self.parts[1 + i * 2].doubleValue / 1000;
        if (share <= 0) continue;
        // A wider break before Cached: what comes before it adds up to the figure above.
        if (x > left) {
            double gap = i == 3 ? 2 : 1;
            [NSGraphicsContext.currentContext saveGraphicsState];
            NSGraphicsContext.currentContext.compositingOperation = NSCompositingOperationClear;
            NSRectFill(NSMakeRect(x, y, gap, 4));
            [NSGraphicsContext.currentContext restoreGraphicsState];
            x += gap;
        }
        double width = MIN(MAX(share * track.size.width, 2), right - x);
        if (width <= 0) break;
        [colour[i] set];
        NSRectFillUsingOperation(NSMakeRect(x, y, width, 4), NSCompositingOperationSourceOver);
        x += width;
    }
    [NSGraphicsContext restoreGraphicsState];
    NSDictionary *figure = @{ NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightRegular], NSForegroundColorAttributeName: [NSColor.labelColor colorWithAlphaComponent:0.85] };
    for (int i = 0; i < 4; i++) {
        // The first column is wider, for "Compressed".
        double cell = i % 2 ? left + 138 : left, end = i % 2 ? right : left + 128, top = y + 12 + i / 2 * 18;
        rounded(NSMakeRect(cell, top + 4, 6, 6), 1.5, colour[i]);
        [PART[i] drawAtPoint:NSMakePoint(cell + 11, top) withAttributes:soft];
        draw_right(self.parts[2 + i * 2], end, top, figure);
    }
    // Swap stays after pressure has passed, so it only stands out while there is pressure.
    NSString *swap = self.parts[9];
    BOOL matters = self.note.length && ![self.note isEqualToString:@"Pressure is normal"] && ![swap isEqualToString:@"0 KB"] && ![swap isEqualToString:@"–"];
    NSDictionary *plain = @{ NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:11 weight:matters ? NSFontWeightSemibold : NSFontWeightRegular],
        NSForegroundColorAttributeName: matters ? NSColor.labelColor : NSColor.secondaryLabelColor };
    [@"Swapped to disk" drawAtPoint:NSMakePoint(left, y + 50) withAttributes:soft];
    draw_right(swap, right, y + 50, plain);
}
- (BOOL)isAccessibilityElement { return YES; }
- (NSAccessibilityRole)accessibilityRole { return NSAccessibilityStaticTextRole; }
- (id)accessibilityValue {
    NSMutableString *all = [NSMutableString stringWithFormat:@"%@ %@ %@", self.name, self.figure, self.note];
    if (!self.parts) return all;
    for (int i = 0; i < 4; i++) [all appendFormat:@", %@ %@", PART[i], self.parts[2 + i * 2]];
    [all appendFormat:@", Swapped to disk %@", self.parts[9]];
    return all;
}
@end

static NSMenuItem *add(NSString *title, SEL action, NSInteger tag) {
    NSMenuItem *row = [item.menu addItemWithTitle:title action:action keyEquivalent:@""];
    row.tag = tag;
    row.target = target;
    return row;
}

// A row can stand for a program that has no icon of its own, such as node run from a terminal. It gets the
// icon of the app macOS holds responsible for it.
static NSImage *icon_of(pid_t pid) {
    static pid_t (*responsible)(pid_t);
    if (!responsible) responsible = (pid_t (*)(pid_t))dlsym(RTLD_DEFAULT, "responsibility_get_pid_responsible_for_pid"); // private, as in the sampler
    NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
    if (!app && responsible) {
        pid_t owner = responsible(pid);
        if (owner > 1 && owner != pid) app = [NSRunningApplication runningApplicationWithProcessIdentifier:owner];
    }
    NSImage *icon = [app.icon copy];
    if (!icon) icon = [NSImage imageWithSystemSymbolName:@"gearshape" accessibilityDescription:nil];
    icon.size = NSMakeSize(16, 16);
    return icon;
}

static NSDictionary *row_look(void) {
    NSMutableParagraphStyle *style = [NSMutableParagraphStyle new];
    style.tabStops = @[ [[NSTextTab alloc] initWithTextAlignment:NSTextAlignmentRight location:FIGURE_X options:@{}] ];
    return @{ NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:13 weight:NSFontWeightRegular], NSParagraphStyleAttributeName: style };
}

// Cut with "…" so that a long name does not widen the menu.
static NSString *fitted(NSString *name, double room) {
    NSDictionary *look = row_look();
    NSString *fit = name;
    while (fit.length > 1 && [fit sizeWithAttributes:look].width > room) {
        NSRange last = [name rangeOfComposedCharacterSequenceAtIndex:fit.length - (fit == name ? 1 : 2)];
        fit = [[name substringToIndex:last.location] stringByAppendingString:@"…"];
    }
    return fit;
}

// Name on the left, figure in a column on the right. No colours, so macOS can turn it white when chosen.
static NSAttributedString *columns(NSString *name, NSString *figure) {
    return [[NSAttributedString alloc] initWithString:[NSString stringWithFormat:@"%@\t%@", fitted(name, NAME_W), figure] attributes:row_look()];
}

// "status", tag, words, tooltip.
static void add_status(NSArray<NSString *> *parts) {
    // A count at the end, " +1", stays whole: the name before it gives way.
    NSString *words = parts[2], *count = @"";
    NSRange plus = [words rangeOfString:@" +" options:NSBackwardsSearch];
    if (plus.location != NSNotFound && words.length > NSMaxRange(plus) &&
        [[words substringFromIndex:NSMaxRange(plus)] rangeOfCharacterFromSet:NSCharacterSet.decimalDigitCharacterSet.invertedSet].location == NSNotFound) {
        count = [words substringFromIndex:plus.location];
        words = [words substringToIndex:plus.location];
    }
    NSString *fit = [fitted(words, STATUS_W - [count sizeWithAttributes:row_look()].width) stringByAppendingString:count];
    NSMenuItem *row = add(fit, @selector(open:), parts[1].integerValue);
    row.toolTip = parts[3].length ? parts[3] : fit == parts[2] ? nil : parts[2];
}

static void separate(void) {
    if (item.menu.numberOfItems && !item.menu.itemArray.lastObject.separatorItem) [item.menu addItem:NSMenuItem.separatorItem];
}

static void fill_menu(void) {
    @autoreleasepool {
        NSArray<NSString *> *lines = [last_text componentsSeparatedByString:@"\n"];
        [item.menu removeAllItems];
        NabzVital *last = nil;
        // Status lines go below both vitals, Open apps with the other things one can do, and an update above Quit.
        NSMutableArray<NSArray<NSString *> *> *told = [NSMutableArray new];
        NSArray<NSString *> *apps = nil, *update = nil;
        for (NSUInteger i = 1; i < lines.count; i++) {
            NSArray<NSString *> *parts = [lines[i] componentsSeparatedByString:@"\t"];
            if (parts.count == 5 && [parts[0] isEqualToString:@"status"]) {
                uint32_t tag = (uint32_t)parts[1].longLongValue;
                if (tag == NABZ_APPS) apps = parts;
                else if (tag == NABZ_UPDATE || tag == NABZ_RESTART) update = parts;
                else [told addObject:parts];
            } else if (parts.count == 4) { // name, figure, level in thousandths, note
                separate();
                NabzVital *vital = [[NabzVital alloc] initWithFrame:NSMakeRect(0, 0, MENU_W, 36)];
                vital.autoresizingMask = NSViewWidthSizable;
                vital.name = parts[0];
                vital.figure = parts[1];
                vital.level = parts[2].doubleValue / 1000;
                vital.note = parts[3];
                last = vital;
                NSMenuItem *row = [NSMenuItem new];
                row.view = vital;
                [item.menu addItem:row];
            } else if (parts.count == 10) { // what the vital above is made of
                last.parts = parts;
                [last setFrameSize:NSMakeSize(MENU_W, last.tall)];
            } else if (parts.count == 3 || parts.count == 5) { // pid, name, figure, and maybe a tooltip
                NSMenuItem *row = add(parts[1], @selector(open:), parts[0].integerValue);
                row.attributedTitle = columns(parts[1], parts[2]);
                row.image = icon_of((pid_t)parts[0].intValue);
#if __MAC_OS_X_VERSION_MAX_ALLOWED >= 270000
                // macOS 27 hides menu pictures unless asked. These say which app it is.
                if (@available(macOS 27.0, *)) row.preferredImageVisibility = NSMenuItemImageVisibilityVisible;
#endif
                row.toolTip = parts.count == 5 && parts[3].length ? parts[3] : [NSString stringWithFormat:@"Show %@ in Nabz", parts[1]];
            }
        }
        if (told.count) separate();
        for (NSArray<NSString *> *parts in told) add_status(parts);
        separate();
        if (apps) add_status(apps);
        add(@"Open Nabz", @selector(open:), 0);
        add(@"Settings…", @selector(open:), NABZ_SETTINGS);
        if (update) {
            separate();
            add_status(update);
        }
        separate();
        add(@"Quit Nabz", @selector(terminate:), 0).target = NSApp;
    }
}

void nabz_menu(const uint8_t *text, size_t len, uint32_t pressure, uint32_t dot) {
    if (!item) return;
    @autoreleasepool {
        show_pressure(pressure, dot != 0);
        NSString *all = [[NSString alloc] initWithBytes:text length:len encoding:NSUTF8StringEncoding];
        if (!all || ([all isEqualToString:last_text] && dot == last_dot)) return;
        last_text = all;
        last_dot = dot;
        NSString *figures = [all componentsSeparatedByString:@"\n"][0];
        item.button.imagePosition = !dot ? NSNoImage : figures.length ? NSImageTrailing : NSImageOnly;
        item.button.attributedTitle = [[NSAttributedString alloc] initWithString:(figures.length && dot ? [figures stringByAppendingString:@" "] : figures)
            attributes:@{ NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightRegular] }];
    }
}
