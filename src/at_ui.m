//
//  at_ui.m
//
//  AlfredTweaks — a native "Tweaks" tab in Alfred Preferences, added below
//  Advanced through Alfred's own tab bar, plus the tweak-card pane.
//
//  Every tweak is a card with a switch. The switch edits
//  ~/.config/alfred-depth-filter.json under "tweaks.<id>.enabled"; the filter
//  dylib in the main Alfred process reloads that file on mtime change.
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

static NSString *const kDepthTweakID = @"depthFilter";
static NSString *const kTabID = @"tweaks";

static os_log_t gLog;
static void (*gOrigPrepare)(id, SEL);
static void (*gOrigAdd)(id, SEL, id, id, id, Class);
static void (*gOrigItemDraw)(id, SEL, NSRect);
static BOOL gAddedTab;
static NSString *gTabIcon;
static CGFloat gTabIconSize = 30.0;
static CGFloat gTabIconOffset = 0.0;
static __weak NSView *gTweaksItem;
void ATDrawTabIcon(NSString *name, NSRect rect, BOOL yDown);
static NSArray<NSString *> *at_icon_choices(void);
static NSString *at_tab_icon_name(void);

@class ATTweaksViewController;
@class ATTweaksView;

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

static BOOL at_tweak_enabled(NSDictionary *config, NSString *tweakID)
{
    NSDictionary *tweaks = config[@"tweaks"];
    if ([tweaks isKindOfClass:[NSDictionary class]]) {
        NSDictionary *tweak = tweaks[tweakID];
        if ([tweak isKindOfClass:[NSDictionary class]]) {
            NSNumber *value = tweak[@"enabled"];
            if ([value isKindOfClass:[NSNumber class]])
                return value.boolValue;
        }
    }

    /* Older configs used a top-level "enabled" for the depth filter. */
    if ([tweakID isEqualToString:kDepthTweakID]) {
        NSNumber *legacy = config[@"enabled"];
        if ([legacy isKindOfClass:[NSNumber class]])
            return legacy.boolValue;
    }
    return NO;
}

static void at_set_tweak_enabled(NSMutableDictionary *config, NSString *tweakID, BOOL enabled)
{
    NSMutableDictionary *tweaks = config[@"tweaks"];
    if (![tweaks isKindOfClass:[NSDictionary class]]) {
        tweaks = [NSMutableDictionary dictionary];
        config[@"tweaks"] = tweaks;
    }

    NSMutableDictionary *tweak = tweaks[tweakID];
    if (![tweak isKindOfClass:[NSDictionary class]]) {
        tweak = [NSMutableDictionary dictionary];
        tweaks[tweakID] = tweak;
    }
    tweak[@"enabled"] = @(enabled);
}

static BOOL at_save(NSDictionary *config)
{
    NSString *path = at_config_path();
    [[NSFileManager defaultManager] createDirectoryAtPath:[path stringByDeletingLastPathComponent]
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
    at_log(written ? @"config saved" : @"could not save config");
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

/* MARK: - drawing helpers */

static NSColor *at_primary(void)
{
    return [NSColor colorWithWhite:0.94 alpha:1.0];
}

static NSColor *at_secondary(void)
{
    return [NSColor colorWithWhite:0.60 alpha:1.0];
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

/* SF Symbols are template images; bake the tint in so we can draw them
   straight into a custom view. */
static NSImage *at_symbol(NSString *name, CGFloat size, NSFontWeight weight, NSColor *color)
{
    NSImage *base = [NSImage imageWithSystemSymbolName:name accessibilityDescription:nil];
    if (!base)
        return nil;

    NSImageSymbolConfiguration *configuration =
        [NSImageSymbolConfiguration configurationWithPointSize:size weight:weight];
    base = [base imageWithSymbolConfiguration:configuration] ?: base;

    NSSize dimensions = base.size;
    return [NSImage imageWithSize:dimensions
                          flipped:NO
                   drawingHandler:^BOOL(NSRect rect) {
                       [base drawInRect:rect];
                       [color set];
                       NSRectFillUsingOperation(rect, NSCompositingOperationSourceAtop);
                       return YES;
                   }];
}

/* MARK: - tweak card */

@class ATCardView;

@interface ATController : NSObject
@property (nonatomic, weak) ATCardView *card;
@property (nonatomic, weak) ATTweaksView *pane;
@property (nonatomic, weak) NSSlider *iconSizeSlider;
@property (nonatomic, weak) NSSlider *iconOffsetSlider;
@property (nonatomic, weak) NSTextField *iconSizeValue;
@property (nonatomic, weak) NSTextField *iconOffsetValue;
@end

@interface ATCardView : NSView
@property (nonatomic, copy) NSString *tweakID;
@property (nonatomic, assign) BOOL expanded;

@property (nonatomic, strong) NSTextField *titleLabel;
@property (nonatomic, strong) NSTextField *descriptionLabel;
@property (nonatomic, strong) NSImageView *iconView;
@property (nonatomic, strong) NSSwitch *toggle;
@property (nonatomic, strong) NSView *divider;
@property (nonatomic, strong) NSTextField *depthCaption;
@property (nonatomic, strong) NSTextField *depthField;
@property (nonatomic, strong) NSStepper *stepper;
@property (nonatomic, strong) NSTextField *depthHint;
@property (nonatomic, strong) NSButton *excludeBox;
@property (nonatomic, strong) NSButton *debugBox;
@property (nonatomic, strong) NSTextField *statusLabel;
@property (nonatomic, strong) NSButton *configButton;
@property (nonatomic, strong) NSButton *logButton;
@end

@interface ATIconButton : NSButton
@property (nonatomic, copy) NSString *iconName;
@property (nonatomic, assign) BOOL chosen;
@end

@implementation ATIconButton

- (BOOL)isFlipped
{
    return YES;
}

- (void)drawRect:(NSRect)dirtyRect
{
    NSRect box = NSInsetRect(self.bounds, 1.0, 1.0);
    NSBezierPath *background = [NSBezierPath bezierPathWithRoundedRect:box xRadius:9 yRadius:9];
    [[NSColor colorWithWhite:1.0 alpha:self.chosen ? 0.22 : 0.06] setFill];
    [background fill];
    [[NSColor colorWithWhite:1.0 alpha:self.chosen ? 0.45 : 0.10] setStroke];
    background.lineWidth = 1.0;
    [background stroke];

    CGFloat iconSize = 24.0;
    ATDrawTabIcon(self.iconName,
                  NSMakeRect(NSMidX(self.bounds) - iconSize / 2.0,
                             NSMidY(self.bounds) - iconSize / 2.0,
                             iconSize, iconSize),
                  self.isFlipped);
}

@end

@interface ATTweaksView : NSView
@property (nonatomic, strong) ATController *controller;
@property (nonatomic, strong) ATCardView *card;
- (void)refresh;
- (void)relayout;
@end

static const CGFloat kCardCollapsedHeight = 68.0;
static const CGFloat kCardExpandedHeight = 196.0;

@implementation ATCardView

- (BOOL)isFlipped
{
    return YES;
}

- (void)drawRect:(NSRect)dirtyRect
{
    NSBezierPath *path = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.bounds, 0.5, 0.5)
                                                         xRadius:10
                                                         yRadius:10];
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
    const BOOL open = self.expanded;

    self.iconView.frame = NSMakeRect(16, 16, 36, 36);
    self.titleLabel.frame = NSMakeRect(64, 15, width - 64 - 76, 18);
    self.descriptionLabel.frame = NSMakeRect(64, 34, width - 64 - 76, 15);
    self.toggle.frame = NSMakeRect(width - 16 - 38, 24, 38, 22);

    self.divider.hidden = !open;
    self.depthCaption.hidden = !open;
    self.depthField.hidden = !open;
    self.stepper.hidden = !open;
    self.depthHint.hidden = !open;
    self.excludeBox.hidden = !open;
    self.debugBox.hidden = !open;
    self.statusLabel.hidden = !open;
    self.configButton.hidden = !open;
    self.logButton.hidden = !open;

    if (!open)
        return;

    self.divider.frame = NSMakeRect(16, 61, width - 32, 1);

    self.depthCaption.frame = NSMakeRect(64, 74, 72, 16);
    self.depthField.frame = NSMakeRect(138, 71, 46, 22);
    self.stepper.frame = NSMakeRect(189, 69, 19, 25);
    CGFloat configX = width - 16 - 104;
    self.depthHint.frame = NSMakeRect(configX - 8 - 280, 74, 280, 16);
    self.configButton.frame = NSMakeRect(configX, 69, 104, 24);

    self.excludeBox.frame = NSMakeRect(64, 106, 210, 20);
    self.debugBox.frame = NSMakeRect(286, 106, 110, 20);

    CGFloat logX = width - 16 - 82;
    self.statusLabel.frame = NSMakeRect(logX - 8 - 280, 107, 280, 16);
    self.logButton.frame = NSMakeRect(logX, 103, 82, 24);
}

@end

@implementation ATController

- (void)refresh
{
    if (!self.card)
        return;

    NSMutableDictionary *config = at_config();
    ATCardView *card = self.card;

    BOOL enabled = at_tweak_enabled(config, card.tweakID);
    card.toggle.state = enabled ? NSControlStateValueOn : NSControlStateValueOff;
    card.expanded = enabled;

    BOOL excludeEnabled = YES;
    NSNumber *exclude = config[@"excludeEnabled"];
    if ([exclude isKindOfClass:[NSNumber class]])
        excludeEnabled = exclude.boolValue;
    card.excludeBox.state = excludeEnabled ? NSControlStateValueOn : NSControlStateValueOff;

    NSNumber *debug = config[@"debugLog"];
    card.debugBox.state = [debug isKindOfClass:[NSNumber class]] && debug.boolValue
        ? NSControlStateValueOn
        : NSControlStateValueOff;

    NSInteger depth = [config[@"maxDepth"] integerValue];
    if (depth < 1)
        depth = 1;
    card.depthField.integerValue = depth;
    card.stepper.integerValue = depth;

    card.statusLabel.stringValue = enabled ? [self summary] : @"Off — no results are filtered";
    [self updateIconPicker];
    [self syncIconControls];
    [self.pane relayout];
}

- (NSString *)summary
{
    NSMutableDictionary *config = at_config();
    if (!at_tweak_enabled(config, kDepthTweakID))
        return @"Off — no results are filtered";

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

- (void)syncIconControls
{
    if (!self.iconSizeSlider)
        return;

    NSDictionary *config = at_config();
    NSInteger size = [config[@"tabIconSize"] integerValue];
    if (size < 16 || size > 36)
        size = 30;
    NSInteger offset = [config[@"tabIconOffsetX"] integerValue];
    if (offset < -10 || offset > 10)
        offset = 0;

    self.iconSizeSlider.doubleValue = size;
    self.iconOffsetSlider.doubleValue = offset;
    self.iconSizeValue.stringValue = [NSString stringWithFormat:@"%ld", (long)size];
    self.iconOffsetValue.stringValue = [NSString stringWithFormat:@"%ld", (long)offset];
}

- (void)iconSizeChanged:(id)sender
{
    [self saveIconSettings];
}

- (void)iconOffsetChanged:(id)sender
{
    [self saveIconSettings];
}

- (void)saveIconSettings
{
    NSInteger size = lround(self.iconSizeSlider.doubleValue);
    NSInteger offset = lround(self.iconOffsetSlider.doubleValue);

    gTabIconSize = size;
    gTabIconOffset = offset;

    NSMutableDictionary *config = at_config();
    config[@"tabIconSize"] = @(size);
    config[@"tabIconOffsetX"] = @(offset);
    at_save(config);

    [gTweaksItem setNeedsDisplay:YES];
    self.iconSizeValue.stringValue = [NSString stringWithFormat:@"%ld", (long)size];
    self.iconOffsetValue.stringValue = [NSString stringWithFormat:@"%ld", (long)offset];
}

- (void)copyIconSettings:(NSButton *)sender
{
    NSInteger size = lround(self.iconSizeSlider.doubleValue);
    NSInteger offset = lround(self.iconOffsetSlider.doubleValue);
    NSString *json = [NSString stringWithFormat:
        @"{\"tabIcon\":\"%@\",\"tabIconSize\":%ld,\"tabIconOffsetX\":%ld}",
        at_tab_icon_name(), (long)size, (long)offset];

    NSPasteboard *pasteboard = [NSPasteboard generalPasteboard];
    [pasteboard clearContents];
    [pasteboard setString:json forType:NSPasteboardTypeString];

    sender.title = @"Copied";
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1200 * NSEC_PER_MSEC),
                   dispatch_get_main_queue(), ^{
                       sender.title = @"Copy";
                   });
}

- (void)updateIconPicker
{
    NSString *current = at_tab_icon_name();
    for (NSView *view in self.pane.subviews) {
        if (![view isKindOfClass:[ATIconButton class]])
            continue;
        ATIconButton *button = (ATIconButton *)view;
        button.chosen = [button.iconName isEqualToString:current];
        [button setNeedsDisplay:YES];
    }
}

- (void)iconChosen:(ATIconButton *)sender
{
    NSMutableDictionary *config = at_config();
    config[@"tabIcon"] = sender.iconName ?: @"sparkle";
    at_save(config);

    gTabIcon = sender.iconName;
    [gTweaksItem setNeedsDisplay:YES];
    [self updateIconPicker];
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

    at_set_tweak_enabled(config, card.tweakID, card.toggle.state == NSControlStateValueOn);
    config[@"excludeEnabled"] = @(card.excludeBox.state == NSControlStateValueOn);
    config[@"debugLog"] = @(card.debugBox.state == NSControlStateValueOn);
    config[@"maxDepth"] = @(depth);

    if (!at_save(config)) {
        card.statusLabel.stringValue = @"Could not save the config file";
        return;
    }

    card.expanded = card.toggle.state == NSControlStateValueOn;
    [self.pane relayout];
}

- (void)toggleChanged:(id)sender
{
    [self persist];
    [self refresh];
    self.card.statusLabel.stringValue = self.card.expanded
        ? @"On — applies to the next search"
        : @"Off — no results are filtered";
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1400 * NSEC_PER_MSEC),
                   dispatch_get_main_queue(), ^{
                       [self refresh];
                   });
}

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

static ATCardView *at_make_depth_card(ATController *controller)
{
    ATCardView *card = [[ATCardView alloc] initWithFrame:NSMakeRect(0, 0, 780, kCardCollapsedHeight)];
    card.tweakID = kDepthTweakID;

    NSImageView *icon = [[NSImageView alloc] initWithFrame:NSMakeRect(0, 0, 36, 36)];
    icon.image = at_symbol(@"slider.horizontal.3", 17, NSFontWeightMedium,
                           [NSColor colorWithWhite:0.86 alpha:1.0]);
    icon.imageScaling = NSImageScaleProportionallyUpOrDown;
    card.iconView = icon;

    card.titleLabel = at_label(@"File Search Depth Filter", 13, at_primary(), YES);
    card.descriptionLabel = at_label(@"Hides deep results and vendored folders from file search.",
                                     11, at_secondary(), NO);

    NSSwitch *toggle = [[NSSwitch alloc] initWithFrame:NSMakeRect(0, 0, 38, 22)];
    toggle.target = controller;
    toggle.action = @selector(toggleChanged:);
    toggle.toolTip = @"Turn this tweak on or off";
    card.toggle = toggle;

    NSView *divider = [[NSView alloc] initWithFrame:NSZeroRect];
    divider.wantsLayer = YES;
    divider.layer.backgroundColor = [NSColor colorWithWhite:1.0 alpha:0.08].CGColor;
    card.divider = divider;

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

    card.excludeBox = at_checkbox(@"Hide vendored folders", controller, @selector(depthChanged:));
    card.excludeBox.toolTip = @"node_modules, .git, Pods, .venv, __pycache__, target";

    card.debugBox = at_checkbox(@"Debug log", controller, @selector(depthChanged:));

    card.statusLabel = at_label(@"", 11, at_secondary(), NO);
    card.statusLabel.alignment = NSTextAlignmentRight;

    card.configButton = at_button(@"Edit config", controller, @selector(openConfig:));
    card.logButton = at_button(@"Show log", controller, @selector(openLog:));

    for (NSView *view in @[ icon, card.titleLabel, card.descriptionLabel, toggle, divider,
                            card.depthCaption, card.depthField, card.stepper, card.depthHint,
                            card.excludeBox, card.debugBox, card.statusLabel,
                            card.configButton, card.logButton ]) {
        [card addSubview:view];
    }

    controller.card = card;
    return card;
}

/* MARK: - Tweaks pane */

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
    controller.pane = self;
    self.controller = controller;

    NSTextField *title = at_label(@"Tweaks", 17, at_primary(), YES);
    NSTextField *subtitle = at_label(@"Extras that hook into Alfred. Each one stays off until you switch it on.",
                                     12, at_secondary(), NO);
    title.tag = 1;
    subtitle.tag = 2;

    self.card = at_make_depth_card(controller);

    NSSlider *sizeSlider = [NSSlider sliderWithValue:30
                                            minValue:16
                                            maxValue:36
                                              target:controller
                                              action:@selector(iconSizeChanged:)];
    sizeSlider.tag = 5;
    sizeSlider.controlSize = NSControlSizeSmall;
    sizeSlider.continuous = YES;
    controller.iconSizeSlider = sizeSlider;

    NSSlider *offsetSlider = [NSSlider sliderWithValue:0
                                              minValue:-10
                                              maxValue:10
                                                target:controller
                                                action:@selector(iconOffsetChanged:)];
    offsetSlider.tag = 8;
    offsetSlider.controlSize = NSControlSizeSmall;
    offsetSlider.continuous = YES;
    controller.iconOffsetSlider = offsetSlider;

    NSTextField *sizeLabel = at_label(@"Size", 12, at_secondary(), NO);
    sizeLabel.tag = 4;
    NSTextField *sizeValue = at_label(@"30", 11, at_secondary(), NO);
    sizeValue.tag = 6;
    controller.iconSizeValue = sizeValue;

    NSTextField *nudgeLabel = at_label(@"Nudge", 12, at_secondary(), NO);
    nudgeLabel.tag = 7;
    NSTextField *nudgeValue = at_label(@"0", 11, at_secondary(), NO);
    nudgeValue.tag = 9;
    controller.iconOffsetValue = nudgeValue;

    NSButton *copyButton = at_button(@"Copy", controller, @selector(copyIconSettings:));
    copyButton.tag = 10;
    copyButton.toolTip = @"Copy the icon settings to the clipboard";

    for (NSView *view in @[ sizeLabel, sizeSlider, sizeValue, nudgeLabel, offsetSlider,
                            nudgeValue, copyButton ]) {
        [self addSubview:view];
    }

    NSTextField *iconLabel = at_label(@"Tab icon", 12, at_secondary(), NO);
    iconLabel.tag = 3;

    [self addSubview:iconLabel];

    NSArray *choices = at_icon_choices();
    for (NSUInteger i = 0; i < choices.count; i++) {
        ATIconButton *button = [[ATIconButton alloc] initWithFrame:NSZeroRect];
        button.iconName = choices[i];
        button.bordered = NO;
        button.tag = 100 + (NSInteger)i;
        button.target = controller;
        button.action = @selector(iconChosen:);
        button.toolTip = choices[i];
        [self addSubview:button];
    }

    [self addSubview:title];
    [self addSubview:subtitle];
    [self addSubview:self.card];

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

    NSView *iconLabel = [self viewWithTag:3];
    iconLabel.frame = NSMakeRect(40, 88, 70, 16);

    for (NSUInteger i = 0; i < at_icon_choices().count; i++) {
        NSView *button = [self viewWithTag:100 + (NSInteger)i];
        button.frame = NSMakeRect(118 + (CGFloat)i * 48.0, 76, 40, 40);
    }

    [self viewWithTag:4].frame = NSMakeRect(40, 134, 30, 16);
    [self viewWithTag:5].frame = NSMakeRect(74, 132, 130, 20);
    [self viewWithTag:6].frame = NSMakeRect(210, 134, 30, 16);
    [self viewWithTag:7].frame = NSMakeRect(252, 134, 46, 16);
    [self viewWithTag:8].frame = NSMakeRect(302, 132, 110, 20);
    [self viewWithTag:9].frame = NSMakeRect(418, 134, 32, 16);
    [self viewWithTag:10].frame = NSMakeRect(width - 40 - 80, 128, 80, 24);

    CGFloat cardWidth = width - 80;
    if (cardWidth > 820)
        cardWidth = 820;

    CGFloat height = self.card.expanded ? kCardExpandedHeight : kCardCollapsedHeight;
    self.card.frame = NSMakeRect(40, 172, cardWidth, height);
}

- (void)refresh
{
    [self.controller refresh];
}

- (void)relayout
{
    [self setNeedsLayout:YES];
    [self layoutSubtreeIfNeeded];
    [self.card setNeedsLayout:YES];
    [self.card layoutSubtreeIfNeeded];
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
    if (gOrigAdd)
        gOrigAdd(self, _cmd, tabId, label, imageName, contentClass);
}

static NSArray<NSString *> *at_icon_choices(void)
{
    return @[ @"sparkle", @"sf.sparkles", @"sf.sparkle", @"sf.wand", @"sf.tools",
              @"sf.sliders" ];
}

static NSDictionary<NSString *, NSString *> *at_sf_map(void)
{
    return @{
        @"sf.sparkles" : @"sparkles",
        @"sf.sparkle" : @"sparkle",
        @"sf.wand" : @"wand.and.stars",
        @"sf.tools" : @"wrench.and.screwdriver",
        @"sf.sliders" : @"slider.horizontal.3"
    };
}

static NSString *at_tab_icon_name(void)
{
    NSString *name = at_config()[@"tabIcon"];
    if ([name isKindOfClass:[NSString class]] && [at_icon_choices() containsObject:name])
        return name;
    return @"sparkle";
}

static NSBezierPath *at_star_path(CGFloat cx, CGFloat cy, CGFloat radius, CGFloat pinch)
{
    CGFloat waist = radius * pinch;
    NSBezierPath *path = [NSBezierPath bezierPath];
    [path moveToPoint:NSMakePoint(cx, cy - radius)];
    [path curveToPoint:NSMakePoint(cx + radius, cy)
         controlPoint1:NSMakePoint(cx + waist, cy - waist)
         controlPoint2:NSMakePoint(cx + waist, cy - waist)];
    [path curveToPoint:NSMakePoint(cx, cy + radius)
         controlPoint1:NSMakePoint(cx + waist, cy + waist)
         controlPoint2:NSMakePoint(cx + waist, cy + waist)];
    [path curveToPoint:NSMakePoint(cx - radius, cy)
         controlPoint1:NSMakePoint(cx - waist, cy + waist)
         controlPoint2:NSMakePoint(cx - waist, cy + waist)];
    [path curveToPoint:NSMakePoint(cx, cy - radius)
         controlPoint1:NSMakePoint(cx - waist, cy - waist)
         controlPoint2:NSMakePoint(cx - waist, cy - waist)];
    [path closePath];
    return path;
}

/* All six tab icons are drawn on a 24x24 grid. "sparkle" is the outlined star
   with the plus from the mockups; the rest are alternatives for the picker. */
void ATDrawTabIcon(NSString *name, NSRect rect, BOOL yDown)
{
    NSString *symbolName = at_sf_map()[name];
    if (symbolName) {
        NSImage *symbol = at_symbol(symbolName, 40.0, NSFontWeightRegular,
                                    [NSColor colorWithWhite:0.96 alpha:1.0]);
        if (!symbol)
            return;

        NSSize imageSize = symbol.size;
        CGFloat fit = MIN(NSWidth(rect) / imageSize.width, NSHeight(rect) / imageSize.height);
        NSSize drawn = NSMakeSize(imageSize.width * fit, imageSize.height * fit);
        [symbol drawInRect:NSMakeRect(NSMidX(rect) - drawn.width / 2.0,
                                       NSMidY(rect) - drawn.height / 2.0,
                                       drawn.width, drawn.height)];
        return;
    }

    CGFloat scale = MIN(NSWidth(rect), NSHeight(rect)) / 24.0;

    NSAffineTransform *transform = [NSAffineTransform transform];
    [transform translateXBy:NSMinX(rect) yBy:NSMinY(rect)];
    [transform scaleBy:scale];

    NSBezierPath *stroked = [NSBezierPath bezierPath];
    NSBezierPath *filled = [NSBezierPath bezierPath];

    if ([name isEqualToString:@"trio"]) {
        [filled appendBezierPath:at_star_path(11.0, 13.0, 7.4, 0.22)];
        [filled appendBezierPath:at_star_path(18.4, 5.6, 3.1, 0.22)];
        [filled appendBezierPath:at_star_path(5.4, 18.4, 2.3, 0.22)];
    } else if ([name isEqualToString:@"star"]) {
        [filled appendBezierPath:at_star_path(12.0, 12.0, 9.4, 0.20)];
    } else if ([name isEqualToString:@"outline"]) {
        [stroked appendBezierPath:at_star_path(12.0, 12.0, 9.2, 0.12)];
    } else if ([name isEqualToString:@"wand"]) {
        [stroked moveToPoint:NSMakePoint(3.5, 20.5)];
        [stroked lineToPoint:NSMakePoint(13.5, 10.5)];
        [filled appendBezierPath:at_star_path(17.0, 7.0, 4.0, 0.22)];
        [filled appendBezierPath:at_star_path(7.0, 5.0, 1.8, 0.22)];
        [filled appendBezierPath:at_star_path(18.5, 17.0, 1.6, 0.22)];
    } else if ([name isEqualToString:@"ring"]) {
        [stroked appendBezierPathWithOvalInRect:NSMakeRect(2.6, 2.6, 18.8, 18.8)];
        [filled appendBezierPath:at_star_path(12.0, 12.0, 5.2, 0.20)];
    } else {
        [stroked appendBezierPath:at_star_path(12.0, 12.0, 9.6, 0.12)];
        [stroked moveToPoint:NSMakePoint(20.0, 3.0)];
        [stroked lineToPoint:NSMakePoint(20.0, 7.0)];
        [stroked moveToPoint:NSMakePoint(18.0, 5.0)];
        [stroked lineToPoint:NSMakePoint(22.0, 5.0)];
        [stroked moveToPoint:NSMakePoint(4.0, 17.0)];
        [stroked lineToPoint:NSMakePoint(4.0, 19.0)];
        [stroked moveToPoint:NSMakePoint(3.0, 18.0)];
        [stroked lineToPoint:NSMakePoint(5.0, 18.0)];
    }

    if (!yDown) {
        NSAffineTransform *mirror = [NSAffineTransform transform];
        [mirror translateXBy:0 yBy:24];
        [mirror scaleXBy:1 yBy:-1];
        [stroked transformUsingAffineTransform:mirror];
        [filled transformUsingAffineTransform:mirror];
    }

    [stroked transformUsingAffineTransform:transform];
    [filled transformUsingAffineTransform:transform];

    NSColor *color = [NSColor colorWithWhite:0.96 alpha:1.0];

    [stroked setLineWidth:1.9 * scale];
    [stroked setLineJoinStyle:NSLineJoinStyleRound];
    [stroked setLineCapStyle:NSLineCapStyleRound];
    [color setStroke];
    [stroked stroke];

    [color setFill];
    [filled fill];
}

static void at_item_draw(id self, SEL _cmd, NSRect rect)
{
    if (gOrigItemDraw)
        gOrigItemDraw(self, _cmd, rect);

    NSString *tabId = ((id (*)(id, SEL))objc_msgSend)(self, @selector(tabId));
    if (![tabId isEqualToString:kTabID])
        return;

    NSRect bounds = ((NSView *)self).bounds;
    CGFloat box = gTabIconSize > 0 ? gTabIconSize : 30.0;
    CGFloat midY = 19.0;
    CGFloat y = ((NSView *)self).isFlipped ? midY - box / 2.0
                                           : NSHeight(bounds) - midY - box / 2.0;
    CGFloat x = (NSWidth(bounds) - box) / 2.0 + gTabIconOffset;
    ATDrawTabIcon(gTabIcon ?: @"sparkle", NSMakeRect(x, y, box, box),
                  ((NSView *)self).isFlipped);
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

        /* The style-kit has no sparkles glyph, so pass a name that draws
           nothing and paint the icon in at_item_draw:. */
        ((void (*)(id, SEL, id, id, id, Class))objc_msgSend)(
            self,
            @selector(addItemWithID:label:imageName:contentClass:),
            kTabID,
            @"Tweaks",
            @"ATBlankIcon",
            cls);

        NSArray *current = ((id (*)(id, SEL))objc_msgSend)(self, @selector(items));
        NSMutableArray *reordered = [current mutableCopy];
        id tweaks = nil;

        for (id item in reordered) {
            NSString *tabId = ((id (*)(id, SEL))objc_msgSend)(item, @selector(tabId));
            if ([tabId isEqualToString:kTabID])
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

        NSDictionary *config = at_config();
        NSInteger size = [config[@"tabIconSize"] integerValue];
        gTabIconSize = (size >= 16 && size <= 36) ? size : 30;
        NSInteger offset = [config[@"tabIconOffsetX"] integerValue];
        gTabIconOffset = (offset >= -10 && offset <= 10) ? offset : 0;
        gTabIcon = at_tab_icon_name();
        gTweaksItem = (NSView *)tweaks;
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
    if (prepare)
        gOrigPrepare = (void *)method_setImplementation(prepare, (IMP)at_prepare);

    Method add = class_getInstanceMethod(barClass,
                                         @selector(addItemWithID:label:imageName:contentClass:));
    if (add)
        gOrigAdd = (void *)method_setImplementation(add, (IMP)at_add_item);

    Class itemClass = objc_getClass("AlfredPreferencesTabBarItem");
    Method draw = itemClass ? class_getInstanceMethod(itemClass, @selector(drawRect:)) : NULL;
    if (draw)
        gOrigItemDraw = (void *)method_setImplementation(draw, (IMP)at_item_draw);

    at_log(@"AlfredTweaks UI installed");
}
