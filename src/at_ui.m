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
static NSString *const kUIDebugLog = @"/tmp/alfred-tweaks-ui.log";

static NSString *const kDepthTweakID = @"depthFilter";
static NSString *const kRevealTweakID = @"revealPath";
static NSString *const kHideContentsTweakID = @"hideContents";
static NSString *const kTabID = @"tweaks";

static os_log_t gLog;
static void (*gOrigPrepare)(id, SEL);
static void (*gOrigAdd)(id, SEL, id, id, id, Class);
static void (*gOrigItemDraw)(id, SEL, NSRect);
static BOOL gAddedTab;
static NSString *gTabIcon;
static CGFloat gTabIconSize = 30.0;
static CGFloat gTabIconOffset = 0.0;
static CGFloat gTabIconOffsetY = 0.0;
static __weak NSView *gTweaksItem;
void ATDrawTabIcon(NSString *name, NSRect rect, BOOL yDown);
static NSArray<NSString *> *at_icon_choices(void);
static NSString *at_tab_icon_name(void);

@class ATTweaksViewController;
@class ATTweaksView;
@class ATToggleController;
@class ATFolderController;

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
        @"hiddenFolders" : @[],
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

/* The single translucent panel behind the tweak rows, like the one on
   Alfred's General page. Dark and slightly transparent so the purple
   backdrop shows through. */
@interface ATPanelView : NSView
@property (nonatomic, copy) NSArray<NSNumber *> *dividerYs;
@end

@implementation ATPanelView

- (BOOL)isFlipped
{
    return YES;
}

- (void)drawRect:(NSRect)dirtyRect
{
    NSRect bounds = self.bounds;
    NSBezierPath *path = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(bounds, 0.5, 0.5)
                                                         xRadius:12
                                                         yRadius:12];

    [NSGraphicsContext saveGraphicsState];
    NSShadow *shadow = [NSShadow new];
    shadow.shadowColor = [NSColor colorWithWhite:0.0 alpha:0.20];
    shadow.shadowBlurRadius = 18;
    shadow.shadowOffset = NSMakeSize(0, 6);
    [shadow set];
    [[NSColor colorWithWhite:0.10 alpha:0.42] setFill];
    [path fill];
    [NSGraphicsContext restoreGraphicsState];

    [[NSColor colorWithWhite:1.0 alpha:0.09] setStroke];
    path.lineWidth = 1.0;
    [path stroke];

    for (NSNumber *position in self.dividerYs) {
        CGFloat dividerY = position.doubleValue;
        if (dividerY <= 4.0 || dividerY >= NSHeight(bounds) - 4.0)
            continue;

        NSBezierPath *divider = [NSBezierPath bezierPath];
        [divider moveToPoint:NSMakePoint(16, floor(dividerY) + 0.5)];
        [divider lineToPoint:NSMakePoint(NSWidth(bounds) - 16, floor(dividerY) + 0.5)];
        [[NSColor colorWithWhite:1.0 alpha:0.075] setStroke];
        divider.lineWidth = 1.0;
        [divider stroke];
    }
}

@end

/* Flipped document for the folder list, so rows stack downward. */
@interface ATFlippedView : NSView
@end

@implementation ATFlippedView

- (BOOL)isFlipped
{
    return YES;
}

@end

@class ATCardView;

@interface ATController : NSObject
@property (nonatomic, weak) ATCardView *card;
@property (nonatomic, weak) ATTweaksView *pane;
@end

@interface ATCardView : NSView
@property (nonatomic, copy) NSString *tweakID;
@property (nonatomic, assign) BOOL expanded;
@property (nonatomic, assign) CGFloat expandedHeight;

@property (nonatomic, strong) NSTextField *titleLabel;
@property (nonatomic, strong) NSTextField *descriptionLabel;
@property (nonatomic, strong) NSImageView *iconView;
@property (nonatomic, strong) NSSwitch *toggle;
@property (nonatomic, strong) NSTextField *depthCaption;
@property (nonatomic, strong) NSTextField *depthField;
@property (nonatomic, strong) NSStepper *stepper;
@property (nonatomic, strong) NSButton *excludeBox;

@property (nonatomic, strong) NSTextField *folderHint;
@property (nonatomic, strong) NSButton *addFolderButton;
@property (nonatomic, strong) NSScrollView *folderScroll;
@property (nonatomic, strong) ATFlippedView *folderDocument;
@property (nonatomic, strong) NSMutableArray<NSTextField *> *folderLabels;
@property (nonatomic, strong) NSMutableArray<NSButton *> *folderRemoveButtons;
@property (nonatomic, copy) NSArray<NSString *> *folders;

- (void)setFolders:(NSArray<NSString *> *)folders target:(id)target;
- (void)layoutFolderRows;
@end

@interface ATTweaksView : NSView
@property (nonatomic, strong) ATController *controller;
@property (nonatomic, strong) ATToggleController *revealController;
@property (nonatomic, strong) ATFolderController *folderController;
@property (nonatomic, strong) ATCardView *card;
@property (nonatomic, strong) ATCardView *folderCard;
@property (nonatomic, strong) ATCardView *revealCard;
@property (nonatomic, strong) ATPanelView *panel;
@property (nonatomic, strong) NSVisualEffectView *backdrop;
@property (nonatomic, strong) NSView *backdropTint;
- (void)refresh;
- (void)relayout;
@end

static const CGFloat kCardCollapsedHeight = 68.0;
static const CGFloat kCardExpandedHeight = 112.0;
static const CGFloat kFolderHeaderHeight = 96.0;
static const CGFloat kFolderRowHeight = 24.0;
static const CGFloat kFolderBottomPadding = 8.0;
static const NSUInteger kFolderVisibleRows = 4;

@implementation ATCardView

- (BOOL)isFlipped
{
    return YES;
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

    self.depthCaption.hidden = !open;
    self.depthField.hidden = !open;
    self.stepper.hidden = !open;
    self.excludeBox.hidden = !open;

    self.folderHint.hidden = !open;
    self.addFolderButton.hidden = !open;
    self.folderScroll.hidden = !open || self.folders.count == 0;

    if (!open)
        return;

    if (self.depthField) {
        self.depthCaption.frame = NSMakeRect(64, 74, 72, 16);
        self.depthField.frame = NSMakeRect(138, 71, 46, 22);
        self.stepper.frame = NSMakeRect(189, 69, 19, 25);
        self.excludeBox.frame = NSMakeRect(250, 74, 190, 20);
    }

    if (self.folderScroll) {
        self.folderHint.frame = NSMakeRect(64, 72, width - 64 - 16 - 112, 15);
        self.addFolderButton.frame = NSMakeRect(width - 16 - 104, 66, 104, 24);
        CGFloat listHeight = self.expandedHeight - kFolderHeaderHeight - kFolderBottomPadding;
        self.folderScroll.frame = NSMakeRect(64, kFolderHeaderHeight,
                                             width - 64 - 16, MAX(0, listHeight));
        [self layoutFolderRows];
    }
}

/* Rows live in the scroll view's flipped document, so a long folder list
   scrolls instead of growing the card. */
- (void)layoutFolderRows
{
    CGFloat docWidth = NSWidth(self.folderScroll.contentView.bounds);
    if (docWidth < 80)
        docWidth = MAX(80, NSWidth(self.bounds) - 64 - 16 - 2);

    const NSUInteger rows = MAX(self.folderLabels.count, (NSUInteger)1);
    self.folderDocument.frame = NSMakeRect(0, 0, docWidth, rows * kFolderRowHeight);

    for (NSUInteger i = 0; i < self.folderLabels.count; i++) {
        self.folderLabels[i].frame = NSMakeRect(0, i * kFolderRowHeight + 4, docWidth - 30, 16);
        self.folderRemoveButtons[i].frame = NSMakeRect(docWidth - 24, i * kFolderRowHeight + 1, 22, 22);
    }
}

- (void)setFolders:(NSArray<NSString *> *)folders target:(id)target
{
    self.folders = folders ?: @[];

    NSUInteger visibleRows = MIN(self.folders.count, kFolderVisibleRows);
    self.expandedHeight = self.folders.count == 0
        ? kFolderHeaderHeight
        : kFolderHeaderHeight + visibleRows * kFolderRowHeight + kFolderBottomPadding;

    for (NSView *view in [self.folderDocument.subviews copy])
        [view removeFromSuperview];
    [self.folderLabels removeAllObjects];
    [self.folderRemoveButtons removeAllObjects];

    for (NSUInteger i = 0; i < self.folders.count; i++) {
        NSString *path = self.folders[i];
        NSTextField *label = at_label([path stringByAbbreviatingWithTildeInPath],
                                      11, at_primary(), NO);
        label.toolTip = path;

        NSImage *image = [NSImage imageWithSystemSymbolName:@"minus.circle"
                                   accessibilityDescription:@"Remove folder"];
        NSButton *remove = [NSButton buttonWithImage:image
                                              target:target
                                              action:@selector(removeFolder:)];
        remove.bordered = NO;
        remove.imageScaling = NSImageScaleProportionallyDown;
        remove.contentTintColor = [NSColor colorWithWhite:0.72 alpha:1.0];
        remove.toolTip = @"Stop hiding this folder's contents";
        remove.tag = (NSInteger)i;

        [self.folderDocument addSubview:label];
        [self.folderDocument addSubview:remove];
        [self.folderLabels addObject:label];
        [self.folderRemoveButtons addObject:remove];
    }

    [self layoutFolderRows];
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

    NSInteger depth = [config[@"maxDepth"] integerValue];
    if (depth < 1)
        depth = 1;
    card.depthField.integerValue = depth;
    card.stepper.integerValue = depth;

    [self.pane relayout];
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
    config[@"maxDepth"] = @(depth);

    if (!at_save(config)) {
        at_log(@"could not save the config file");
        return;
    }

    card.expanded = card.toggle.state == NSControlStateValueOn;
    [self.pane relayout];
}

- (void)toggleChanged:(id)sender
{
    [self persist];
    [self refresh];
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

@end

/* Cards without extra settings only need a switch. */
@interface ATToggleController : NSObject
@property (nonatomic, weak) ATCardView *card;
@property (nonatomic, weak) ATTweaksView *pane;
@end

@implementation ATToggleController

- (void)refresh
{
    if (!self.card)
        return;

    NSMutableDictionary *config = at_config();
    self.card.toggle.state = at_tweak_enabled(config, self.card.tweakID)
        ? NSControlStateValueOn
        : NSControlStateValueOff;
    self.card.expanded = NO;
    [self.pane relayout];
}

- (void)toggleChanged:(id)sender
{
    if (!self.card)
        return;

    NSMutableDictionary *config = at_config();
    at_set_tweak_enabled(config, self.card.tweakID,
                         self.card.toggle.state == NSControlStateValueOn);
    if (!at_save(config))
        at_log(@"could not save the config file");

    [self refresh];
}

@end

/* Hide the contents of chosen folders without hiding the folders themselves. */
@interface ATFolderController : NSObject
@property (nonatomic, weak) ATCardView *card;
@property (nonatomic, weak) ATTweaksView *pane;
@end

@interface ATFolderController ()
- (void)addURLs:(NSArray<NSURL *> *)urls;
- (NSMutableArray *)mutableFoldersFromConfig:(NSDictionary *)config;
@end

@implementation ATFolderController

- (void)refresh
{
    if (!self.card)
        return;

    NSMutableDictionary *config = at_config();
    ATCardView *card = self.card;

    BOOL enabled = at_tweak_enabled(config, card.tweakID);
    card.toggle.state = enabled ? NSControlStateValueOn : NSControlStateValueOff;
    card.expanded = enabled;

    NSArray *folders = config[@"hiddenFolders"];
    if (![folders isKindOfClass:[NSArray class]])
        folders = @[];
    [card setFolders:folders target:self];

    [self.pane relayout];
}

- (void)toggleChanged:(id)sender
{
    if (!self.card)
        return;

    NSMutableDictionary *config = at_config();
    at_set_tweak_enabled(config, self.card.tweakID,
                         self.card.toggle.state == NSControlStateValueOn);
    if (!at_save(config))
        at_log(@"could not save the config file");

    [self refresh];
}

- (void)addFolders:(id)sender
{
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.canChooseFiles = NO;
    panel.canChooseDirectories = YES;
    panel.allowsMultipleSelection = YES;
    panel.canCreateDirectories = NO;
    panel.prompt = @"Hide Contents";
    panel.message = @"Choose folders whose contents should be left out of file search.";

    NSWindow *window = self.pane.window;
    if (window) {
        [panel beginSheetModalForWindow:window
                     completionHandler:^(NSModalResponse response) {
            if (response == NSModalResponseOK)
                [self addURLs:panel.URLs];
        }];
    } else if ([panel runModal] == NSModalResponseOK) {
        [self addURLs:panel.URLs];
    }
}

- (void)addURLs:(NSArray<NSURL *> *)urls
{
    NSMutableDictionary *config = at_config();
    NSMutableArray *folders = [self mutableFoldersFromConfig:config];

    for (NSURL *url in urls) {
        NSString *path = url.path;
        while (path.length > 1 && [path hasSuffix:@"/"])
            path = [path substringToIndex:path.length - 1];
        if (!path.length || [folders containsObject:path])
            continue;
        [folders addObject:path];
    }

    config[@"hiddenFolders"] = folders;
    if (!at_save(config))
        at_log(@"could not save the config file");
    [self refresh];
}

- (void)removeFolder:(id)sender
{
    NSInteger index = ((NSButton *)sender).tag;
    NSMutableDictionary *config = at_config();
    NSMutableArray *folders = [self mutableFoldersFromConfig:config];

    if (index < 0 || (NSUInteger)index >= folders.count)
        return;

    [folders removeObjectAtIndex:(NSUInteger)index];
    config[@"hiddenFolders"] = folders;
    if (!at_save(config))
        at_log(@"could not save the config file");
    [self refresh];
}

- (NSMutableArray *)mutableFoldersFromConfig:(NSDictionary *)config
{
    NSArray *folders = config[@"hiddenFolders"];
    return [folders isKindOfClass:[NSArray class]] ? [folders mutableCopy]
                                                   : [NSMutableArray array];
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

    card.excludeBox = at_checkbox(@"Hide vendored folders", controller, @selector(depthChanged:));
    card.excludeBox.toolTip = @"node_modules, .git, Pods, .venv, __pycache__, target";

    for (NSView *view in @[ icon, card.titleLabel, card.descriptionLabel, toggle,
                            card.depthCaption, card.depthField, card.stepper,
                            card.excludeBox ]) {
        [card addSubview:view];
    }

    controller.card = card;
    return card;
}

static ATCardView *at_make_reveal_card(ATToggleController *controller)
{
    ATCardView *card = [[ATCardView alloc] initWithFrame:NSMakeRect(0, 0, 780, kCardCollapsedHeight)];
    card.tweakID = kRevealTweakID;

    NSImageView *icon = [[NSImageView alloc] initWithFrame:NSMakeRect(0, 0, 36, 36)];
    icon.image = at_symbol(@"folder", 17, NSFontWeightMedium,
                           [NSColor colorWithWhite:0.86 alpha:1.0]);
    icon.imageScaling = NSImageScaleProportionallyUpOrDown;
    card.iconView = icon;

    card.titleLabel = at_label(@"Finder Path in ⌘ Subtitle", 13, at_primary(), YES);
    card.descriptionLabel = at_label(@"Shows the file path while ⌘ is held on a result.",
                                     11, at_secondary(), NO);

    NSSwitch *toggle = [[NSSwitch alloc] initWithFrame:NSMakeRect(0, 0, 38, 22)];
    toggle.target = controller;
    toggle.action = @selector(toggleChanged:);
    toggle.toolTip = @"Turn this tweak on or off";
    card.toggle = toggle;

    for (NSView *view in @[ icon, card.titleLabel, card.descriptionLabel, toggle ])
        [card addSubview:view];

    controller.card = card;
    return card;
}

static ATCardView *at_make_folder_card(ATFolderController *controller)
{
    ATCardView *card = [[ATCardView alloc] initWithFrame:NSMakeRect(0, 0, 780, kCardCollapsedHeight)];
    card.tweakID = kHideContentsTweakID;
    card.expandedHeight = kFolderHeaderHeight;

    NSImageView *icon = [[NSImageView alloc] initWithFrame:NSMakeRect(0, 0, 36, 36)];
    icon.image = at_symbol(@"folder.badge.minus", 17, NSFontWeightMedium,
                           [NSColor colorWithWhite:0.86 alpha:1.0]);
    icon.imageScaling = NSImageScaleProportionallyUpOrDown;
    card.iconView = icon;

    card.titleLabel = at_label(@"Hide Folder Contents", 13, at_primary(), YES);
    card.descriptionLabel = at_label(@"Hides items inside chosen folders, not the folders.",
                                     11, at_secondary(), NO);

    NSSwitch *toggle = [[NSSwitch alloc] initWithFrame:NSMakeRect(0, 0, 38, 22)];
    toggle.target = controller;
    toggle.action = @selector(toggleChanged:);
    toggle.toolTip = @"Turn this tweak on or off";
    card.toggle = toggle;

    card.folderHint = at_label(@"The folders themselves still appear.", 11, at_secondary(), NO);

    NSButton *add = [NSButton buttonWithTitle:@"Add Folder…"
                                       target:controller
                                       action:@selector(addFolders:)];
    add.bezelStyle = NSBezelStyleRounded;
    add.controlSize = NSControlSizeSmall;
    add.font = [NSFont systemFontOfSize:11];
    add.toolTip = @"Choose a folder whose contents should stay out of file search";
    card.addFolderButton = add;

    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 0, 1, 1)];
    scroll.drawsBackground = NO;
    scroll.hasVerticalScroller = YES;
    scroll.autohidesScrollers = YES;
    scroll.borderType = NSNoBorder;
    card.folderScroll = scroll;

    ATFlippedView *document = [[ATFlippedView alloc] initWithFrame:NSMakeRect(0, 0, 1, 1)];
    document.autoresizingMask = NSViewWidthSizable;
    card.folderDocument = document;
    scroll.documentView = document;

    card.folderLabels = [NSMutableArray array];
    card.folderRemoveButtons = [NSMutableArray array];

    for (NSView *view in @[ icon, card.titleLabel, card.descriptionLabel, toggle,
                            card.folderHint, add, scroll ])
        [card addSubview:view];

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
    title.alignment = NSTextAlignmentCenter;
    subtitle.alignment = NSTextAlignmentCenter;

    /* Same blurred, purple-tinted backdrop Alfred uses on the General tab. */
    NSVisualEffectView *backdrop = [[NSVisualEffectView alloc] initWithFrame:NSZeroRect];
    backdrop.material = NSVisualEffectMaterialSidebar;
    backdrop.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    backdrop.state = NSVisualEffectStateFollowsWindowActiveState;
    backdrop.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    self.backdrop = backdrop;

    NSView *tint = [[NSView alloc] initWithFrame:NSZeroRect];
    tint.wantsLayer = YES;
    tint.layer.backgroundColor = [NSColor colorWithSRGBRed:0.282353
                                                     green:0.0941176
                                                      blue:0.419608
                                                     alpha:0.3].CGColor;
    tint.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    self.backdropTint = tint;

    self.panel = [[ATPanelView alloc] initWithFrame:NSZeroRect];
    self.card = at_make_depth_card(controller);

    ATFolderController *folderController = [ATFolderController new];
    folderController.pane = self;
    self.folderController = folderController;
    self.folderCard = at_make_folder_card(folderController);

    ATToggleController *revealController = [ATToggleController new];
    revealController.pane = self;
    self.revealController = revealController;
    self.revealCard = at_make_reveal_card(revealController);

    [self addSubview:self.backdrop];
    [self addSubview:self.backdropTint];
    [self addSubview:self.panel];
    [self addSubview:self.card];
    [self addSubview:self.folderCard];
    [self addSubview:self.revealCard];
    [self addSubview:title];
    [self addSubview:subtitle];

    [controller refresh];
    [folderController refresh];
    [revealController refresh];
    return self;
}

- (void)layout
{
    [super layout];

    const CGFloat width = NSWidth(self.bounds);
    NSView *title = [self viewWithTag:1];
    NSView *subtitle = [self viewWithTag:2];

    self.backdrop.frame = self.bounds;
    self.backdropTint.frame = self.bounds;

    /* General's panel is about a quarter of the content width and its
       centre sits at 38.5% of the content height. */
    CGFloat column = MIN(456.0, width - 96.0);
    if (column < 320.0)
        column = MAX(280.0, width - 40.0);
    const CGFloat left = floor((width - column) / 2.0);

    const CGFloat headerHeight = 46.0;
    const CGFloat headerGap = 22.0;
    const CGFloat depthHeight = self.card.expanded ? kCardExpandedHeight : kCardCollapsedHeight;
    const CGFloat folderHeight = self.folderCard.expanded ? self.folderCard.expandedHeight
                                                         : kCardCollapsedHeight;
    const CGFloat panelHeight = depthHeight + folderHeight + kCardCollapsedHeight;
    const CGFloat panelCentre = floor(NSHeight(self.bounds) * 0.385);

    CGFloat cardTop = floor(panelCentre - panelHeight / 2.0);
    CGFloat top = cardTop - headerHeight - headerGap;
    if (top < 28.0) {
        top = 28.0;
        cardTop = top + headerHeight + headerGap;
    }

    title.frame = NSMakeRect(left, top, column, 24);
    subtitle.frame = NSMakeRect(left, top + 26, column, 16);

    CGFloat y = cardTop;
    self.card.frame = NSMakeRect(left, y, column, depthHeight);
    y += depthHeight;
    self.folderCard.frame = NSMakeRect(left, y, column, folderHeight);
    y += folderHeight;
    self.revealCard.frame = NSMakeRect(left, y, column, kCardCollapsedHeight);

    self.panel.frame = NSMakeRect(left, cardTop, column, panelHeight);
    self.panel.dividerYs = @[ @(depthHeight), @(depthHeight + folderHeight) ];
    [self.panel setNeedsDisplay:YES];
}

- (void)refresh
{
    [self.controller refresh];
    [self.folderController refresh];
    [self.revealController refresh];
}

- (void)relayout
{
    [self setNeedsLayout:YES];
    [self layoutSubtreeIfNeeded];
    for (ATCardView *card in @[ self.card, self.folderCard, self.revealCard ]) {
        [card setNeedsLayout:YES];
        [card layoutSubtreeIfNeeded];
    }
}

@end

@interface ATTweaksViewController : NSViewController
@end

@interface ATTweaksViewController ()
@property (nonatomic, weak) NSWindow *translucentWindow;
@property (nonatomic, assign) BOOL savedWindowOpaque;
@end

@implementation ATTweaksViewController

- (void)loadView
{
    ATTweaksView *view = [[ATTweaksView alloc] initWithFrame:NSMakeRect(0, 0, 900, 620)];
    view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    self.view = view;
}

/* A non-opaque window lets the behind-window backdrop sample the desktop. */
- (void)applyTranslucentWindow
{
    NSWindow *window = self.view.window;
    if (!window || self.translucentWindow == window)
        return;

    if (self.translucentWindow)
        [self restoreTranslucentWindow];

    self.translucentWindow = window;
    self.savedWindowOpaque = window.isOpaque;

    /* Only the window opacity changes: keeping Alfred's default background
       lets the title bar draw its normal light/dark material. */
    [window setOpaque:NO];
    at_log(@"Tweaks window made translucent");
}

- (void)restoreTranslucentWindow
{
    NSWindow *window = self.translucentWindow;
    if (window)
        [window setOpaque:self.savedWindowOpaque];

    self.translucentWindow = nil;
    self.savedWindowOpaque = NO;
    at_log(@"Tweaks window opacity restored");
}

- (void)viewWillAppear
{
    [super viewWillAppear];
    if ([self.view isKindOfClass:[ATTweaksView class]])
        [(ATTweaksView *)self.view refresh];
    [self applyTranslucentWindow];
}

- (void)viewDidAppear
{
    [super viewDidAppear];
    [self applyTranslucentWindow];
}

- (void)viewWillDisappear
{
    [super viewWillDisappear];
    [self restoreTranslucentWindow];
}

- (void)viewDidDisappear
{
    [super viewDidDisappear];
    [self restoreTranslucentWindow];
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
    return @[ @"sparkle", @"sf.sparkles", @"sf.star", @"sf.bolt", @"sf.tools",
              @"sf.gear", @"sf.bulb", @"sf.flag" ];
}

static NSDictionary<NSString *, NSString *> *at_sf_map(void)
{
    return @{
        @"sf.sparkles" : @"sparkles",
        @"sf.star" : @"star.fill",
        @"sf.bolt" : @"bolt.fill",
        @"sf.tools" : @"wrench.and.screwdriver.fill",
        @"sf.gear" : @"gearshape.fill",
        @"sf.bulb" : @"lightbulb.fill",
        @"sf.flag" : @"flag.fill"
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
        NSImage *symbol = at_symbol(symbolName, 40.0, NSFontWeightBold,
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
    y += gTabIconOffsetY;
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
        gTabIconSize = (size >= 16 && size <= 56) ? size : 30;
        NSInteger offset = [config[@"tabIconOffsetX"] integerValue];
        gTabIconOffset = (offset >= -24 && offset <= 24) ? offset : 0;
        NSInteger offsetY = [config[@"tabIconOffsetY"] integerValue];
        gTabIconOffsetY = (offsetY >= -24 && offsetY <= 24) ? offsetY : 0;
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
