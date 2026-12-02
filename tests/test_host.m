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

        if (failures == 0)
            printf("all swizzle tests passed\n");
    }
    return failures == 0 ? 0 : 1;
}
