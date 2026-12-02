//
// Stands in for Alfred: defines AlfredMetadataQuerier, loads the dylib, and
// checks that notifyObservers: is filtered and calculateLimit is raised.
//

#import <Foundation/Foundation.h>
#import <dlfcn.h>

static id gPayload;
static long long gOriginalLimit = 10;

@interface AlfredMetadataQuerier : NSObject
- (void)notifyObservers:(id)object;
- (long long)calculateLimit;
@end

@implementation AlfredMetadataQuerier
- (void)notifyObservers:(id)object
{
    gPayload = object;
}
- (long long)calculateLimit
{
    return gOriginalLimit;
}
@end

/* Stand-in for the results view in Alfred's main binary, so the reveal-path
   swizzle can be exercised outside the app. */
@interface AlfredDefaultResultsView : NSObject
- (NSString *)replaceQueryPlaceholder:(NSString *)text withText:(NSString *)replacement;
@end

@implementation AlfredDefaultResultsView
- (NSString *)replaceQueryPlaceholder:(NSString *)text withText:(NSString *)replacement
{
    return text;
}
@end

static int failures;

static void check(BOOL condition, const char *message)
{
    if (!condition) {
        printf("FAIL: %s\n", message);
        failures++;
    }
}

int main(int argc, char **argv)
{
    @autoreleasepool {
        if (argc < 2) {
            printf("usage: test_host <dylib>\n");
            return 2;
        }

        const char *override = getenv("ALFRED_DEPTH_FILTER_CONFIG");
        NSString *configPath = override && override[0]
            ? [NSString stringWithUTF8String:override]
            : [NSHomeDirectory() stringByAppendingPathComponent:@".config/alfred-depth-filter.json"];
        printf("config: %s\n", configPath.UTF8String);
        [[NSFileManager defaultManager] removeItemAtPath:configPath error:NULL];

        if (!dlopen(argv[1], RTLD_NOW)) {
            printf("FAIL: dlopen: %s\n", dlerror());
            return 2;
        }

        /* Tweaks default to off, so switch the depth filter on explicitly. */
        NSDictionary *enabled = @{
            @"maxDepth" : @4,
            @"excludePathComponents" : @[ @"node_modules" ],
            @"allowPrefixes" : @[ @"/Applications" ],
            @"headroomMultiplier" : @8,
            @"tweaks" : @{ @"depthFilter" : @{ @"enabled" : @YES } }
        };
        NSData *enabledData = [NSJSONSerialization dataWithJSONObject:enabled options:0 error:NULL];
        check([enabledData writeToFile:configPath atomically:YES], "config written");

        /* The dylib rate-limits the mtime stat to once per 200 ms. */
        usleep(300000);

        AlfredMetadataQuerier *querier = [AlfredMetadataQuerier new];

        NSArray *input = @[
            @{ @"path" : @"/Users/you/Downloads/file.pdf" },
            @{ @"path" : @"/Users/you/Projects/app/src/index.ts" },
            @{ @"path" : @"/Users/you/x/node_modules/a/b" },
            @{ @"path" : @"/Applications/Safari.app" },
            @{ @"title" : @"not a file" },
            @"/Users/you/a/b",
        ];

        [querier notifyObservers:input];

        check([gPayload isKindOfClass:[NSArray class]], "payload is an array");
        check([gPayload count] == 4, "four results kept");

        NSMutableArray *paths = [NSMutableArray array];
        for (id item in gPayload) {
            if ([item isKindOfClass:[NSDictionary class]] && item[@"path"])
                [paths addObject:item[@"path"]];
        }

        check([paths containsObject:@"/Users/you/Downloads/file.pdf"], "shallow file kept");
        check(![paths containsObject:@"/Users/you/Projects/app/src/index.ts"], "deep file dropped");
        check(![paths containsObject:@"/Users/you/x/node_modules/a/b"], "node_modules dropped");
        check([paths containsObject:@"/Applications/Safari.app"], "app bundle kept");

        check([querier calculateLimit] == gOriginalLimit * 8, "limit raised by headroom");

        /* Rewrite the config and confirm the mtime check picks it up. */
                NSDictionary *loose = @{
            @"maxDepth" : @10,
            @"excludePathComponents" : @[],
            @"allowPrefixes" : @[],
            @"headroomMultiplier" : @1,
            @"debugLog" : @NO
        };
        NSData *data = [NSJSONSerialization dataWithJSONObject:loose options:0 error:NULL];
        check([data writeToFile:configPath atomically:YES], "config rewritten");

        usleep(250000);
        [querier notifyObservers:input];

        check([gPayload count] == [input count], "reload applied: everything kept");
        check([querier calculateLimit] == gOriginalLimit, "headroom 1 leaves the limit alone");

        /* Hide-contents tweak: the folder result stays, its contents go, and
           it works with the depth filter switched off. */
        NSDictionary *hideOn = @{
            @"maxDepth" : @10,
            @"hiddenFolders" : @[ @"/Users/you/Music/Library" ],
            @"tweaks" : @{ @"hideContents" : @{ @"enabled" : @YES } }
        };
        NSData *hideData = [NSJSONSerialization dataWithJSONObject:hideOn options:0 error:NULL];
        check([hideData writeToFile:configPath atomically:YES], "hide config written");
        usleep(300000);

        NSArray *music = @[
            @{ @"path" : @"/Users/you/Music/Library" },
            @{ @"path" : @"/Users/you/Music/Library/Caches/art.db" },
            @{ @"path" : @"/Users/you/Music/Library2/song.mp3" },
        ];
        [querier notifyObservers:music];
        check([gPayload count] == 2, "hidden folder kept, its contents dropped");

        NSMutableArray *musicPaths = [NSMutableArray array];
        for (id item in gPayload)
            if ([item isKindOfClass:[NSDictionary class]] && item[@"path"])
                [musicPaths addObject:item[@"path"]];
        check([musicPaths containsObject:@"/Users/you/Music/Library"], "folder itself kept");
        check(![musicPaths containsObject:@"/Users/you/Music/Library/Caches/art.db"],
              "folder contents dropped");
        check([musicPaths containsObject:@"/Users/you/Music/Library2/song.mp3"],
              "similar name outside the folder kept");

        NSDictionary *hideOff = @{
            @"maxDepth" : @10,
            @"hiddenFolders" : @[ @"/Users/you/Music/Library" ],
            @"tweaks" : @{ @"hideContents" : @{ @"enabled" : @NO } }
        };
        NSData *hideOffData = [NSJSONSerialization dataWithJSONObject:hideOff options:0 error:NULL];
        check([hideOffData writeToFile:configPath atomically:YES], "hide config disabled");
        usleep(300000);
        [querier notifyObservers:music];
        check([gPayload count] == 3, "disabled hide keeps the contents");

        /* Reveal-path path subtitle: enabled appends the tilde-abbreviated arg. */
        AlfredDefaultResultsView *resultsView = [AlfredDefaultResultsView new];
        NSString *filePath = [NSHomeDirectory() stringByAppendingPathComponent:@"Desktop/folder/pizza.txt"];
        NSString *abbreviated = [filePath stringByAbbreviatingWithTildeInPath];
        NSString *expected = [NSString stringWithFormat:@"Reveal file in Finder %@", abbreviated];

        NSDictionary *revealOn = @{
            @"maxDepth" : @10,
            @"tweaks" : @{ @"revealPath" : @{ @"enabled" : @YES } }
        };
        NSData *revealData = [NSJSONSerialization dataWithJSONObject:revealOn options:0 error:NULL];
        check([revealData writeToFile:configPath atomically:YES], "reveal config written");
        usleep(300000);

        check([[resultsView replaceQueryPlaceholder:@"Reveal file in Finder" withText:filePath]
                  isEqualToString:expected],
              "reveal label includes the abbreviated path");
        check([[resultsView replaceQueryPlaceholder:@"Open in Finder" withText:filePath]
                  isEqualToString:[NSString stringWithFormat:@"Open in Finder %@", abbreviated]],
              "open-in-Finder label includes the abbreviated path");
        check([[resultsView replaceQueryPlaceholder:@"Reveal file in Finder" withText:@"not a path"]
                  isEqualToString:@"Reveal file in Finder"],
              "non-path arg is left alone");
        check([[resultsView replaceQueryPlaceholder:@"Search for '%@' in Finder" withText:filePath]
                  isEqualToString:@"Search for '%@' in Finder"],
              "fallback search label is left alone");

        NSDictionary *revealOff = @{
            @"maxDepth" : @10,
            @"tweaks" : @{ @"revealPath" : @{ @"enabled" : @NO } }
        };
        NSData *revealOffData = [NSJSONSerialization dataWithJSONObject:revealOff options:0 error:NULL];
        check([revealOffData writeToFile:configPath atomically:YES], "reveal config disabled");
        usleep(300000);

        check([[resultsView replaceQueryPlaceholder:@"Reveal file in Finder" withText:filePath]
                  isEqualToString:@"Reveal file in Finder"],
              "disabled reveal leaves the label alone");

        if (failures == 0)
            printf("all swizzle tests passed\n");
    }
    return failures == 0 ? 0 : 1;
}
