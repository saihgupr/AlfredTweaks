//
// Loads the UI dylib in a plain process and renders the Tweaks pane to a PNG,
// so the layout can be checked without opening Alfred Preferences.
//

#import <Cocoa/Cocoa.h>
#import <dlfcn.h>

static NSBitmapImageRep *render(NSView *view, NSInteger width, NSInteger height)
{
    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL
                                                                    pixelsWide:width
                                                                    pixelsHigh:height
                                                                 bitsPerSample:8
                                                               samplesPerPixel:4
                                                                      hasAlpha:YES
                                                                      isPlanar:NO
                                                                colorSpaceName:NSDeviceRGBColorSpace
                                                                   bytesPerRow:0
                                                                  bitsPerPixel:0];
    NSGraphicsContext *context = [NSGraphicsContext graphicsContextWithBitmapImageRep:rep];
    [NSGraphicsContext saveGraphicsState];
    [NSGraphicsContext setCurrentContext:context];

    /* Alfred's tinted visual-effect backdrop behind the tab content. */
    [[NSColor colorWithSRGBRed:71.0 / 255.0
                         green:55.0 / 255.0
                          blue:81.0 / 255.0
                         alpha:1.0] setFill];
    NSRectFill(NSMakeRect(0, 0, width, height));
    [view displayRectIgnoringOpacity:view.bounds inContext:context];

    [NSGraphicsContext restoreGraphicsState];
    return rep;
}

int main(int argc, char **argv)
{
    @autoreleasepool {
        if (argc < 2) {
            printf("usage: test_ui <ui dylib> [png]\n");
            return 2;
        }

        [NSApplication sharedApplication];

        if (!dlopen(argv[1], RTLD_NOW)) {
            printf("FAIL: dlopen: %s\n", dlerror());
            return 2;
        }

        Class cls = NSClassFromString(@"ATTweaksViewController");
        if (!cls) {
            printf("FAIL: ATTweaksViewController missing\n");
            return 2;
        }

        NSViewController *controller = [[cls alloc] init];
        NSView *view = controller.view;
        if (!view) {
            printf("FAIL: no view\n");
            return 2;
        }

        view.frame = NSMakeRect(0, 0, 900, 620);
        [view layoutSubtreeIfNeeded];

        NSBitmapImageRep *collapsed = render(view, 900, 620);
        NSString *path = argc > 2 ? [NSString stringWithUTF8String:argv[2]]
                                  : @"/tmp/alfred-tweaks-pane.png";
        [[collapsed representationUsingType:NSBitmapImageFileTypePNG properties:@{}]
            writeToFile:path atomically:YES];

        printf("rendered %s\n", path.UTF8String);
    }
    return 0;
}
