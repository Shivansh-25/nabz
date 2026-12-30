// Standalone test of the menu bar item in menu.m, on a plain button that is in no window: no status item is made,
// nothing is opened and no preferences are touched:
//   clang -fobjc-arc -Wall -Wextra -Wno-unused-function -Wno-unused-parameter native/menu_test.m -framework AppKit -framework Metal -framework QuartzCore -o menu_test && ./menu_test
#include "menu.m"

#include <assert.h>
#include <stdio.h>

uint32_t nabz_opened_at_login(void) { return 0; }
uint32_t nabz_update_relaunch(void) { return 0; }

@interface FakeItem : NSObject
@property(strong) NSButton *button;
@end
@implementation FakeItem
@end

static void say(const char *text, uint32_t pressure, uint32_t dot) {
    nabz_menu((const uint8_t *)text, strlen(text), pressure, dot);
}

// The colour in the middle of the dot, as it is drawn on a light menu bar.
static NSColor *colour_of(uint32_t pressure) {
    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:12 pixelsHigh:18 bitsPerSample:8
        samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSCalibratedRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithBitmapImageRep:rep];
    [[NSAppearance appearanceNamed:NSAppearanceNameAqua] performAsCurrentDrawingAppearance:^{
        [dot_of(pressure) drawInRect:NSMakeRect(0, 0, 12, 18)];
    }];
    [NSGraphicsContext restoreGraphicsState];
    return [[rep colorAtX:6 y:9] colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
}

int main(void) {
    @autoreleasepool {
        FakeItem *fake = [FakeItem new];
        fake.button = [NSButton new];
        fake.button.bordered = NO;
        item = (NSStatusItem *)fake;
        NSButton *button = fake.button;

        // Green, orange, red, and grey until it is known.
        NSColor *green = colour_of(1), *orange = colour_of(2), *red = colour_of(4), *unknown = colour_of(0);
        assert(green.greenComponent > green.redComponent + 0.2 && green.greenComponent > green.blueComponent + 0.2);
        assert(orange.redComponent > 0.8 && orange.greenComponent > 0.4 && orange.greenComponent < 0.75 && orange.blueComponent < 0.35);
        assert(red.redComponent > 0.8 && red.greenComponent < 0.4);
        assert(unknown.alphaComponent < 0.6 && fabs(unknown.redComponent - unknown.blueComponent) < 0.1);

        // The picture is made anew only when the colour changes, and its size never does.
        say("42%  9.1 GB\n", 1, 1);
        NSImage *first = button.image;
        CGFloat width = button.fittingSize.width;
        assert(first && button.imagePosition == NSImageTrailing);
        say("43%  9.1 GB\n", 1, 1);
        assert(button.image == first);
        say("43%  9.1 GB\n", 2, 1);
        assert(button.image != first && NSEqualSizes(button.image.size, first.size));
        say("42%  9.1 GB\n", 4, 1);
        assert(fabs(button.fittingSize.width - width) < 0.5);
        assert([button.toolTip isEqualToString:@"Nabz. Memory pressure is critical"]);
        assert([button.accessibilityHelp isEqualToString:@"Memory pressure is critical"]);
        assert([button.image.accessibilityDescription isEqualToString:@"Memory pressure is critical"]);

        // Off: figures alone, and the words still follow the pressure.
        say("42%  9.1 GB\n", 4, 0);
        assert(!button.image && button.imagePosition == NSNoImage && [button.attributedTitle.string isEqualToString:@"42%  9.1 GB"]);
        say("42%  9.1 GB\n", 2, 0);
        assert(!button.image && [button.toolTip isEqualToString:@"Nabz. Memory pressure is high"]);

        // The dot alone, and never an empty item.
        say("\n", 2, 1);
        assert(button.image && button.imagePosition != NSNoImage && !button.attributedTitle.length);
        say("\n", 0, 1);
        assert(button.image && [button.toolTip hasSuffix:@"not known yet"]);
    }
    puts("menu_test: ok");
    return 0;
}
