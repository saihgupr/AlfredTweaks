//
//  at_ui.m
//
//  AlfredTweaks — a native "Tweaks" tab in Alfred Preferences, added to the
//  sidebar below Advanced by calling Alfred's own
//  -[AlfredPreferencesTabBarView addItemWithID:label:imageName:contentClass:].
//
//  The tab edits ~/.config/alfred-depth-filter.json, which the filter dylib
//  in the main Alfred process reloads on mtime change.
//
//  Built as libAlfredTweaksUI.dylib and injected into
//  "Alfred Preferences.app/Contents/MacOS/Alfred Preferences".
//

#import <Cocoa/Cocoa.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <os/log.h>

#include <fcntl.h>
#include <unistd.h>

static NSString *const kConfigPath = @"~/.config/alfred-depth-filter.json";
static NSString *const kStatsPath = @"/tmp/alfred-depth-filter.stats.json";
static NSString *const kFilterLogPath = @"/tmp/alfred-depth-filter.log";
static NSString *const kUIDebugLog = @"/tmp/alfred-tweaks-ui.log";
static NSString *const kSnapshotPath = @"/tmp/alfred-tweaks-ui.png";

static os_log_t gLog;
static void (*gOrigPrepare)(id, SEL);
static void (*gOrigAdd)(id, SEL, id, id, id, Class);
static BOOL gAddedTab;

@class ATTweaksViewController;

/* MARK: - logging */

static void at_log(NSString *message)
{
    if (!message)
        return;

    os_log_info(gLog, "%{public}s", message.UTF8String);

    int fd = open(kUIDebugLog.fileSystemRepresentation, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd < 0)
        return;

    const char *bytes = message.UTF8String;
    if (bytes && bytes[0]) {
        size_t length = strlen(bytes);
        ssize_t ignored = write(fd, bytes, length);
        ignored = write(fd, "\n", 1);
        (void)ignored;
    }
    close(fd);
}

/* MARK: - configuration */

static NSString *at_config_path(void)
{
    NSString *override = [NSProcessInfo processInfo].environment[@"ALFRED_DEPTH_FILTER_CONFIG"];
    if (override.length)
        return override;
    return [kConfigPath stringByExpandingTildeInPath];
}

static NSMutableDictionary *at_defaults(void)
{
    NSString *home = NSHomeDirectory();
    return [@{
        @"_help" : @"maxDepth counts from / (2 = /Users/you). rootOverrides entries use an "
                   @"absolute depth unless \"relative\": true, which counts from that folder.",
        @"maxDepth" : @4,
        @"rootOverrides" : @[],
        @"excludePathComponents" : @[
            @"node_modules", @".git", @"Pods", @".venv", @"__pycache__", @"target"
        ],
        @"allowPrefixes" : @[
            @"/Applications", @"/System/Applications", @"/System/Library/CoreServices",
            @"/usr/bin", @"/bin", @"/sbin", @"/opt/homebrew/bin",
            [home stringByAppendingPathComponent:@"Applications"]
        ],
        @"headroomMultiplier" : @8,
        @"debugLog" : @NO,
        @"enabled" : @YES,
        @"excludeEnabled" : @YES
    } mutableCopy];
}

static NSMutableDictionary *at_config(void)
{
    NSMutableDictionary *defaults = at_defaults();
    NSData *data = [NSData dataWithContentsOfFile:at_config_path()];
    if (data) {
        id object = [NSJSONSerialization JSONObjectWithData:data
                                                    options:NSJSONReadingMutableContainers
                                                      error:NULL];
        if ([object isKindOfClass:[NSDictionary class]])
            [defaults addEntriesFromDictionary:object];
    }
    return defaults;
}

static BOOL at_save(NSDictionary *config)
{
    NSString *path = at_config_path();
    NSString *directory = [path stringByDeletingLastPathComponent];
    [[NSFileManager defaultManager] createDirectoryAtPath:directory
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:NULL];

    NSData *data = [NSJSONSerialization dataWithJSONObject:config
                                                   options:NSJSONWritingPrettyPrinted |
                                                           NSJSONWritingSortedKeys
                                                     error:NULL];
    if (!data)
        return NO;

    BOOL written = [data writeToFile:path atomically:YES];
    at_log(written ? [NSString stringWithFormat:@"saved %@", path] : @"could not save config");
    return written;
}

static NSDictionary *at_stats(void)
{
    NSData *data = [NSData dataWithContentsOfFile:kStatsPath];
    if (!data)
        return nil;
    id object = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    return [object isKindOfClass:[NSDictionary class]] ? object : nil;
}

/* MARK: - colours and labels */

static NSColor *at_primary(void)
{
    return [NSColor colorWithWhite:0.94 alpha:1.0];
}

static NSColor *at_secondary(void)
{
    return [NSColor colorWithWhite:0.58 alpha:1.0];
}

static NSTextField *at_label(NSString *text, CGFloat size, NSColor *color, BOOL bold)
{
    NSTextField *label = [NSTextField labelWithString:text];
    label.font = bold ? [NSFont systemFontOfSize:size weight:NSFontWeightSemibold]
                      : [NSFont systemFontOfSize:size];
    label.textColor = color;
    label.lineBreakMode = NSLineBreakByTruncatingTail;
    return label;
}

static NSButton *at_checkbox(NSString *title, id target, SEL action)
{
    NSButton *box = [NSButton checkboxWithTitle:title target:target action:action];
    box.font = [NSFont systemFontOfSize:12];
    box.contentTintColor = at_primary();
    return box;
}

static NSButton *at_button(NSString *title, id target, SEL action)
{
    NSButton *button = [NSButton buttonWithTitle:title target:target action:action];
    button.bezelStyle = NSBezelStyleRounded;
    button.controlSize = NSControlSizeSmall;
    button.font = [NSFont systemFontOfSize:11];
    return button;
}

/* MARK: - tweak card */

@class ATCardView;

@interface ATController : NSObject
@property (nonatomic, weak) ATCardView *card;
@end

@interface ATCardView : NSView
@property (nonatomic, strong) NSTextField *titleLabel;
@property (nonatomic, strong) NSTextField *descriptionLabel;
@property (nonatomic, strong) NSTextField *statusLabel;
@property (nonatomic, strong) NSButton *enabledBox;
@property (nonatomic, strong) NSTextField *depthCaption;
@property (nonatomic, strong) NSTextField *depthField;
@property (nonatomic, strong) NSStepper *stepper;
@property (nonatomic, strong) NSTextField *depthHint;
@property (nonatomic, strong) NSButton *excludeBox;
@property (nonatomic, strong) NSTextField *excludeHint;
@property (nonatomic, strong) NSButton *debugBox;
@property (nonatomic, strong) NSButton *configButton;
@property (nonatomic, strong) NSButton *logButton;
@end

@implementation ATCardView

- (BOOL)isFlipped
{
    return YES;
}

- (void)drawRect:(NSRect)dirtyRect
{
    NSBezierPath *path = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.bounds, 0.5, 0.5)
                                                         xRadius:9
                                                         yRadius:9];
    [[NSColor colorWithWhite:1.0 alpha:0.055] setFill];
    [path fill];
    [[NSColor colorWithWhite:1.0 alpha:0.10] setStroke];
    path.lineWidth = 1.0;
    [path stroke];
}

- (void)layout
{
    [super layout];

    const CGFloat width = NSWidth(self.bounds);

    self.titleLabel.frame = NSMakeRect(18, 14, 340, 18);
    self.descriptionLabel.frame = NSMakeRect(18, 35, width - 36, 15);

    self.enabledBox.frame = NSMakeRect(18, 66, 84, 20);
    self.statusLabel.frame = NSMakeRect(width - 18 - 340, 67, 340, 16);

    self.depthCaption.frame = NSMakeRect(18, 99, 70, 16);
    self.depthField.frame = NSMakeRect(90, 96, 46, 22);
    self.stepper.frame = NSMakeRect(141, 94, 19, 25);
    self.depthHint.frame = NSMakeRect(width - 18 - 380, 99, 380, 16);

    self.excludeBox.frame = NSMakeRect(18, 128, 220, 20);
    self.excludeHint.frame = NSMakeRect(width - 18 - 380, 129, 380, 16);

    self.debugBox.frame = NSMakeRect(18, 158, 110, 20);
    self.logButton.frame = NSMakeRect(width - 18 - 82, 155, 82, 24);
    self.configButton.frame = NSMakeRect(width - 18 - 82 - 8 - 104, 155, 104, 24);
}

@end

@implementation ATController

- (void)refresh
{
    if (!self.card)
        return;

    NSMutableDictionary *config = at_config();
    ATCardView *card = self.card;

    card.enabledBox.state = [config[@"enabled"] boolValue] ? NSControlStateValueOn : NSControlStateValueOff;
    card.excludeBox.state = [config[@"excludeEnabled"] boolValue] ? NSControlStateValueOn : NSControlStateValueOff;
    card.debugBox.state = [config[@"debugLog"] boolValue] ? NSControlStateValueOn : NSControlStateValueOff;

    NSInteger depth = [config[@"maxDepth"] integerValue];
    if (depth < 1)
        depth = 1;
    card.depthField.integerValue = depth;
    card.stepper.integerValue = depth;

    card.statusLabel.stringValue = [self summary];
}

- (NSString *)summary
{
    NSMutableDictionary *config = at_config();
    if (![config[@"enabled"] boolValue])
        return @"Paused — every file result is shown";

    NSDictionary *stats = at_stats();
    if (!stats)
        return @"No search since install";

    double stamp = [stats[@"ts"] doubleValue];
    if (stamp > 0 && [[NSDate date] timeIntervalSince1970] - stamp > 86400)
        return @"No recent search";

    long total = [stats[@"total"] longValue];
    long kept = [stats[@"kept"] longValue];
    return [NSString stringWithFormat:@"Last search: %ld shown, %ld hidden", kept, total - kept];
}

- (void)persist
{
    if (!self.card)
        return;

    NSMutableDictionary *config = at_config();
    ATCardView *card = self.card;

    NSInteger depth = card.depthField.integerValue;
    if (depth < 1)
        depth = 1;
    if (depth > 30)
        depth = 30;
    card.depthField.integerValue = depth;
    card.stepper.integerValue = depth;

    config[@"enabled"] = @(card.enabledBox.state == NSControlStateValueOn);
    config[@"excludeEnabled"] = @(card.excludeBox.state == NSControlStateValueOn);
    config[@"debugLog"] = @(card.debugBox.state == NSControlStateValueOn);
    config[@"maxDepth"] = @(depth);

    if (!at_save(config)) {
        card.statusLabel.stringValue = @"Could not save the config file";
        return;
    }

    card.statusLabel.stringValue = @"Saved — applies to the next search";
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1600 * NSEC_PER_MSEC),
                   dispatch_get_main_queue(), ^{
                       [self refresh];
                   });
}

- (void)toggleChanged:(id)sender { [self persist]; }
- (void)depthChanged:(id)sender { [self persist]; }

- (void)stepperChanged:(id)sender
{
    self.card.depthField.integerValue = self.card.stepper.integerValue;
    [self persist];
}

- (void)openConfig:(id)sender
{
    at_save(at_config());
    [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:at_config_path()]];
}

- (void)openLog:(id)sender
{
    NSFileManager *manager = [NSFileManager defaultManager];
    if (![manager fileExistsAtPath:kFilterLogPath]) {
        [manager createFileAtPath:kFilterLogPath contents:[NSData data] attributes:nil];
        self.card.statusLabel.stringValue = @"Log created — turn on Debug log, then search";
    }
    [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:kFilterLogPath]];
}

@end

static ATCardView *at_make_card(ATController *controller)
{
    ATCardView *card = [[ATCardView alloc] initWithFrame:NSMakeRect(0, 0, 780, 190)];

    card.titleLabel = at_label(@"File search depth filter", 13, at_primary(), YES);
    card.descriptionLabel = at_label(@"Hides deep results and anything inside vendored or build folders.",
                                     11, at_secondary(), NO);

    card.enabledBox = at_checkbox(@"Enabled", controller, @selector(toggleChanged:));
    card.enabledBox.toolTip = @"Pause every AlfredTweak without uninstalling";
    card.statusLabel = at_label(@"", 11, at_secondary(), NO);
    card.statusLabel.alignment = NSTextAlignmentRight;

    card.depthCaption = at_label(@"Max depth", 12, at_secondary(), NO);
    NSTextField *field = [NSTextField textFieldWithString:@"4"];
    field.font = [NSFont systemFontOfSize:12];
    field.alignment = NSTextAlignmentCenter;
    field.target = controller;
    field.action = @selector(depthChanged:);
    field.toolTip = @"Counts from / — 2 is /Users/you";
    card.depthField = field;

    NSStepper *stepper = [[NSStepper alloc] initWithFrame:NSMakeRect(0, 0, 19, 25)];
    stepper.minValue = 1;
    stepper.maxValue = 30;
    stepper.increment = 1;
    stepper.valueWraps = NO;
    stepper.target = controller;
    stepper.action = @selector(stepperChanged:);
    card.stepper = stepper;

    card.depthHint = at_label(@"Counts from / — 2 is /Users/you", 11, at_secondary(), NO);
    card.depthHint.alignment = NSTextAlignmentRight;

    card.excludeBox = at_checkbox(@"Hide vendored folders", controller, @selector(toggleChanged:));
    card.excludeHint = at_label(@"node_modules, .git, Pods, .venv, __pycache__, target",
                                11, at_secondary(), NO);
    card.excludeHint.alignment = NSTextAlignmentRight;

    card.debugBox = at_checkbox(@"Debug log", controller, @selector(toggleChanged:));
    card.debugBox.toolTip = @"Log every keep/drop decision to /tmp/alfred-depth-filter.log";

    card.configButton = at_button(@"Edit config", controller, @selector(openConfig:));
    card.logButton = at_button(@"Show log", controller, @selector(openLog:));

    for (NSView *view in @[ card.titleLabel, card.descriptionLabel, card.statusLabel,
                            card.enabledBox, card.depthCaption, card.depthField,
                            card.stepper, card.depthHint, card.excludeBox,
                            card.excludeHint, card.debugBox, card.configButton,
                            card.logButton ]) {
        [card addSubview:view];
    }

    controller.card = card;
    return card;
}

/* MARK: - Tweaks pane */

@interface ATTweaksView : NSView
@property (nonatomic, strong) ATController *controller;
@property (nonatomic, strong) ATCardView *card;
@end

@implementation ATTweaksView

- (BOOL)isFlipped
{
    return YES;
}

- (instancetype)initWithFrame:(NSRect)frame
{
    self = [super initWithFrame:frame];
    if (!self)
        return nil;

    ATController *controller = [ATController new];
    self.controller = controller;

    NSTextField *title = at_label(@"Tweaks", 17, at_primary(), YES);
    NSTextField *subtitle = at_label(@"Extras for Alfred, wired into its search pipeline.",
                                     12, at_secondary(), NO);

    self.card = at_make_card(controller);

    [self addSubview:title];
    [self addSubview:subtitle];
    [self addSubview:self.card];

    title.tag = 1;
    subtitle.tag = 2;

    [controller refresh];
    return self;
}

- (void)layout
{
    [super layout];

    const CGFloat width = NSWidth(self.bounds);
    NSView *title = [self viewWithTag:1];
    NSView *subtitle = [self viewWithTag:2];

    title.frame = NSMakeRect(40, 26, 400, 24);
    subtitle.frame = NSMakeRect(40, 54, width - 80, 16);

    CGFloat cardWidth = width - 80;
    if (cardWidth > 820)
        cardWidth = 820;
    self.card.frame = NSMakeRect(40, 92, cardWidth, 190);
}

- (void)refresh
{
    [self.controller refresh];
}

@end

@interface ATTweaksViewController : NSViewController
@end

@implementation ATTweaksViewController

- (void)loadView
{
    ATTweaksView *view = [[ATTweaksView alloc] initWithFrame:NSMakeRect(0, 0, 900, 620)];
    view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    self.view = view;
}

- (void)viewWillAppear
{
    [super viewWillAppear];
    if ([self.view isKindOfClass:[ATTweaksView class]])
        [(ATTweaksView *)self.view refresh];
}

@end

/* MARK: - tab bar injection */

static void at_add_item(id self, SEL _cmd, id tabId, id label, id imageName, Class contentClass)
{
    at_log([NSString stringWithFormat:@"addItem id=%@ label=%@ image=%@ class=%@",
                                      tabId, label, imageName, contentClass]);
    if (gOrigAdd)
        gOrigAdd(self, _cmd, tabId, label, imageName, contentClass);
}

static void at_prepare(id self, SEL _cmd)
{
    if (gOrigPrepare)
        gOrigPrepare(self, _cmd);

    if (gAddedTab)
        return;
    gAddedTab = YES;

    @try {
        Class cls = objc_getClass("ATTweaksViewController");
        if (!cls) {
            at_log(@"ATTweaksViewController missing");
            return;
        }

        ((void (*)(id, SEL, id, id, id, Class))objc_msgSend)(
            self,
            @selector(addItemWithID:label:imageName:contentClass:),
            @"tweaks",
            @"Tweaks",
            @"Advanced",
            cls);

        /* addItemWithID: prepends, so move the tab directly below Advanced. */
        NSArray *current = ((id (*)(id, SEL))objc_msgSend)(self, @selector(items));
        NSMutableArray *reordered = [current mutableCopy];
        id tweaks = nil;

        for (id item in reordered) {
            NSString *tabId = ((id (*)(id, SEL))objc_msgSend)(item, @selector(tabId));
            if ([tabId isEqualToString:@"tweaks"])
                tweaks = item;
        }

        if (tweaks) {
            [reordered removeObject:tweaks];
            NSUInteger index = reordered.count;
            for (NSUInteger i = 0; i < reordered.count; i++) {
                NSString *tabId = ((id (*)(id, SEL))objc_msgSend)(reordered[i], @selector(tabId));
                if ([tabId isEqualToString:@"advanced"]) {
                    index = i + 1;
                    break;
                }
            }
            [reordered insertObject:tweaks atIndex:index];
            ((void (*)(id, SEL, id))objc_msgSend)(self, @selector(setItems:), reordered);
            if ([self respondsToSelector:@selector(layoutComponents)])
                ((void (*)(id, SEL))objc_msgSend)(self, @selector(layoutComponents));
        }

        at_log(@"Tweaks tab added below Advanced");
    } @catch (NSException *exception) {
        at_log([NSString stringWithFormat:@"tab injection failed: %@", exception.reason]);
    }
}

__attribute__((constructor)) static void at_init(void)
{
    gLog = os_log_create("com.alfredtweaks.ui", "ui");

    Class barClass = objc_getClass("AlfredPreferencesTabBarView");
    if (!barClass) {
        at_log(@"AlfredPreferencesTabBarView not found");
        return;
    }

    Method prepare = class_getInstanceMethod(barClass, @selector(prepareTabBarForLaunch));
    if (!prepare) {
        at_log(@"prepareTabBarForLaunch not found");
        return;
    }
    gOrigPrepare = (void *)method_setImplementation(prepare, (IMP)at_prepare);

    Method add = class_getInstanceMethod(barClass,
                                         @selector(addItemWithID:label:imageName:contentClass:));
    if (add)
        gOrigAdd = (void *)method_setImplementation(add, (IMP)at_add_item);

    at_log(@"AlfredTweaks UI installed");
}
