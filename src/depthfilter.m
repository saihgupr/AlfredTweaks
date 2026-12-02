//
//  depthfilter.m
//
//  Filters Alfred's file search results by maximum folder depth and by
//  excluded path components. Injected into the Alfred process; hooks
//  AlfredMetadataQuerier, the sole MDQuery consumer used by file search.
//

#import <Foundation/Foundation.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <os/log.h>

#include <fcntl.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#include "df_config.h"
#include "df_mdquery.h"

static const char *kConfigPath = "~/.config/alfred-depth-filter.json";
static const char *kLogPath = "/tmp/alfred-depth-filter.log";

static os_log_t gLog;
static DFConfig *gConfig;
static struct timespec gConfigStamp;
static long gLastStatMs;

static void (*gOrigNotify)(id, SEL, id);
static long long (*gOrigLimit)(id, SEL);
static void (*gOrigUpdate)(id, SEL, void *, id);
static NSString *(*gOrigReplaceQuery)(id, SEL, NSString *, NSString *);
static BOOL gInstalled;
static BOOL gRevealHooked;
static BOOL gMdqueryAttempted;

/* MARK: - logging */

static long now_ms(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (long)ts.tv_sec * 1000L + ts.tv_nsec / 1000000L;
}

static void df_log(NSString *message)
{
    if (!message)
        return;

    os_log_info(gLog, "%{public}s", message.UTF8String);

    /* Opened per write so deleting or rotating the log cannot strand the fd
       on an unlinked inode. Debug-only path, so the cost does not matter. */
    int fd = open(kLogPath, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd < 0)
        return;

    const char *bytes = message.UTF8String;
    if (bytes && bytes[0]) {
        size_t length = strlen(bytes);
        ssize_t ignored = write(fd, bytes, length);
        if (length)
            ignored = write(fd, "\n", 1);
        (void)ignored;
    }
    close(fd);
}

/* MARK: - configuration */

static NSDictionary *df_default_config(void)
{
    NSString *home = NSHomeDirectory();
    return @{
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
        @"excludeEnabled" : @YES,
        @"tweaks" : @{
            @"depthFilter" : @{ @"enabled" : @NO },
            /* Prototype: append the abbreviated path to the modifier label. */
            @"revealPath" : @{ @"enabled" : @NO },
            @"hideContents" : @{ @"enabled" : @NO }
        }
    };
}

static char *df_dup(NSString *string)
{
    return [string isKindOfClass:[NSString class]] ? strdup(string.UTF8String) : NULL;
}

static int df_string_list(NSArray *array, char ***out)
{
    *out = NULL;
    if (![array isKindOfClass:[NSArray class]] || array.count == 0)
        return 0;

    char **list = calloc(array.count, sizeof(char *));
    int count = 0;
    for (id item in array) {
        char *copy = df_dup(item);
        if (copy)
            list[count++] = copy;
    }
    *out = list;
    return count;
}

static DFConfig *df_parse_config(NSDictionary *json)
{
    if (![json isKindOfClass:[NSDictionary class]])
        return NULL;

    DFConfig *cfg = calloc(1, sizeof(DFConfig));
    if (!cfg)
        return NULL;

    cfg->maxDepth = 4;
    cfg->headroom = 8;

    id value = json[@"maxDepth"];
    if ([value isKindOfClass:[NSNumber class]])
        cfg->maxDepth = [value intValue];
    if (cfg->maxDepth < 1)
        cfg->maxDepth = 1;

    value = json[@"headroomMultiplier"];
    if ([value isKindOfClass:[NSNumber class]])
        cfg->headroom = [value intValue];
    if (cfg->headroom < 1)
        cfg->headroom = 1;
    if (cfg->headroom > 32)
        cfg->headroom = 32;

    value = json[@"debugLog"];
    if ([value isKindOfClass:[NSNumber class]])
        cfg->debugLog = [value boolValue] ? 1 : 0;

    /* Per-tweak switches live under "tweaks"; "enabled" at the top level is
       the pre-Tweaks-pane spelling and still works as a fallback. */
    value = json[@"enabled"];
    id tweaks = json[@"tweaks"];
    if ([tweaks isKindOfClass:[NSDictionary class]]) {
        id depthFilter = ((NSDictionary *)tweaks)[@"depthFilter"];
        if ([depthFilter isKindOfClass:[NSDictionary class]]) {
            id enabled = ((NSDictionary *)depthFilter)[@"enabled"];
            if ([enabled isKindOfClass:[NSNumber class]])
                value = enabled;
        }

        id revealPath = ((NSDictionary *)tweaks)[@"revealPath"];
        if ([revealPath isKindOfClass:[NSDictionary class]]) {
            id enabled = ((NSDictionary *)revealPath)[@"enabled"];
            if ([enabled isKindOfClass:[NSNumber class]])
                cfg->revealPath = [enabled boolValue] ? 1 : 0;
        }

        id hideContents = ((NSDictionary *)tweaks)[@"hideContents"];
        if ([hideContents isKindOfClass:[NSDictionary class]]) {
            id enabled = ((NSDictionary *)hideContents)[@"enabled"];
            if ([enabled isKindOfClass:[NSNumber class]])
                cfg->hideContents = [enabled boolValue] ? 1 : 0;
        }
    }
    cfg->enabled = [value isKindOfClass:[NSNumber class]] ? ([value boolValue] ? 1 : 0) : 0;

    value = json[@"excludeEnabled"];
    cfg->excludeEnabled = [value isKindOfClass:[NSNumber class]] ? ([value boolValue] ? 1 : 0) : 1;

    cfg->excludeCount = df_string_list(json[@"excludePathComponents"], &cfg->exclude);
    cfg->allowCount = df_string_list(json[@"allowPrefixes"], &cfg->allow);
    cfg->hiddenCount = df_string_list(json[@"hiddenFolders"], &cfg->hidden);

    NSArray *roots = json[@"rootOverrides"];
    if ([roots isKindOfClass:[NSArray class]] && roots.count > 0) {
        cfg->roots = calloc(roots.count, sizeof(DFRoot));
        for (id item in roots) {
            if (![item isKindOfClass:[NSDictionary class]])
                continue;
            char *path = df_dup(item[@"path"]);
            id depth = item[@"maxDepth"];
            if (!path || ![depth isKindOfClass:[NSNumber class]]) {
                free(path);
                continue;
            }
            DFRoot *root = &cfg->roots[cfg->rootCount++];
            root->path = path;
            root->maxDepth = [depth intValue];
            id relative = item[@"relative"];
            root->relative = [relative isKindOfClass:[NSNumber class]] ? [relative boolValue] : 0;
        }
    }

    return cfg;
}

static void df_write_default(NSString *path)
{
    NSString *directory = [path stringByDeletingLastPathComponent];
    [[NSFileManager defaultManager] createDirectoryAtPath:directory
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:NULL];

    NSData *data = [NSJSONSerialization dataWithJSONObject:df_default_config()
                                                   options:NSJSONWritingPrettyPrinted
                                                     error:NULL];
    [data writeToFile:path atomically:YES];
}

static NSString *df_config_path(void)
{
    const char *override = getenv("ALFRED_DEPTH_FILTER_CONFIG");
    if (override && override[0])
        return [NSString stringWithUTF8String:override];
    return [@(kConfigPath) stringByExpandingTildeInPath];
}

static void df_reload_locked(void)
{
    if (now_ms() - gLastStatMs < 200)
        return;
    gLastStatMs = now_ms();

    NSString *path = df_config_path();
    const char *fsPath = path.fileSystemRepresentation;

    struct stat st;
    if (stat(fsPath, &st) != 0) {
        df_write_default(path);
        if (stat(fsPath, &st) != 0)
            return;
    }

    if (gConfig && st.st_mtimespec.tv_sec == gConfigStamp.tv_sec &&
        st.st_mtimespec.tv_nsec == gConfigStamp.tv_nsec)
        return;

    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data) {
        df_write_default(path);
        data = [NSData dataWithContentsOfFile:path];
    }

    NSDictionary *json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
    DFConfig *cfg = df_parse_config(json);
    if (!cfg) {
        df_log(@"depth-filter: config is not valid JSON, keeping previous settings");
        return;
    }

    /* Snapshots are immutable and never freed; reloads are user-driven and small. */
    gConfig = cfg;
    gConfigStamp = st.st_mtimespec;

    if (cfg->debugLog)
        df_log([NSString stringWithFormat:@"depth-filter: loaded maxDepth=%d headroom=%d exclude=%d allow=%d hidden=%d",
                                          cfg->maxDepth, cfg->headroom, cfg->excludeCount, cfg->allowCount,
                                          cfg->hiddenCount]);
}

static void df_reload_if_changed(void)
{
    static pthread_mutex_t reload_lock = PTHREAD_MUTEX_INITIALIZER;
    pthread_mutex_lock(&reload_lock);
    df_reload_locked();
    pthread_mutex_unlock(&reload_lock);
}

DFConfig *df_current_config(void)
{
    if (!gConfig)
        df_reload_if_changed();
    return gConfig;
}

void df_debug_log_path(const char *path, int kept)
{
    DFConfig *cfg = gConfig;
    if (!cfg || !cfg->debugLog || !path)
        return;
    df_log([NSString stringWithFormat:@"%s %s", kept ? "keep" : "drop", path]);
}

/* One small write per query; the AlfredTweaks pane reads it for its
   "last search" summary. */
void df_stats_write(long kept, long total)
{
    if (total <= 0)
        return;

    NSDictionary *stats = @{
        @"kept" : @(kept),
        @"total" : @(total),
        @"dropped" : @(total - kept),
        @"ts" : @([[NSDate date] timeIntervalSince1970])
    };
    NSData *data = [NSJSONSerialization dataWithJSONObject:stats options:0 error:NULL];
    [data writeToFile:@"/tmp/alfred-depth-filter.stats.json" atomically:YES];
}

/* MARK: - result inspection */

static NSString *df_result_path(id result)
{
    if (!result)
        return nil;

    if ([result isKindOfClass:[NSString class]])
        return [(NSString *)result hasPrefix:@"/"] ? (NSString *)result : nil;

    if ([result isKindOfClass:[NSDictionary class]]) {
        NSDictionary *dictionary = (NSDictionary *)result;
        for (NSString *key in @[ @"path", @"arg" ]) {
            id value = dictionary[key];
            if ([value isKindOfClass:[NSString class]] && [value hasPrefix:@"/"])
                return value;
        }
        return nil;
    }

    static SEL selectors[2];
    static BOOL resolved;
    if (!resolved) {
        selectors[0] = @selector(path);
        selectors[1] = @selector(arg);
        resolved = YES;
    }

    for (int i = 0; i < 2; i++) {
        if (![result respondsToSelector:selectors[i]])
            continue;
        id value = ((id(*)(id, SEL))objc_msgSend)(result, selectors[i]);
        if ([value isKindOfClass:[NSString class]] && [value hasPrefix:@"/"])
            return value;
    }

    return nil;
}

/* MARK: - hooks */

static void df_notify_observers(id self, SEL _cmd, id object)
{
    /* Rate-limited internally: one clock read per call, a stat every 200 ms. */
    df_reload_if_changed();

    DFConfig *cfg = gConfig;

    if (cfg && object && [object isKindOfClass:[NSArray class]]) {
        NSArray *results = (NSArray *)object;
        os_log_info(gLog, "depth-filter: notify %lu results", (unsigned long)results.count);
        NSMutableArray *kept = [NSMutableArray arrayWithCapacity:results.count];

        for (id result in results) {
            NSString *path = df_result_path(result);
            if (!path) {
                [kept addObject:result];
                continue;
            }

            if (df_path_allowed(path.fileSystemRepresentation, cfg)) {
                if (cfg->debugLog)
                    df_log([NSString stringWithFormat:@"keep %@", path]);
                [kept addObject:result];
            } else if (cfg->debugLog) {
                df_log([NSString stringWithFormat:@"drop %@", path]);
            }
        }

        if (kept.count != results.count)
            object = kept;
    }

    if (gOrigNotify)
        gOrigNotify(self, _cmd, object);
}

static void df_update_results(id self, SEL _cmd, void *query, id terms)
{
    os_log_info(gLog, "depth-filter: updateResults");

    df_mdquery_invalidate();
    df_mdquery_begin();
    if (gOrigUpdate)
        gOrigUpdate(self, _cmd, query, terms);
    df_mdquery_end();
}

/* The results view asks the row model for its subtext, then passes the
   modifier label ("Reveal file in Finder") and the result's arg through this
   placeholder substitution on the way to the subtitle field. Appending the
   arg here keeps Alfred's own font, colour and truncation. */
static NSString *df_replace_query_placeholder(id self, SEL _cmd, NSString *text, NSString *replacement)
{
    NSString *result = gOrigReplaceQuery ? gOrigReplaceQuery(self, _cmd, text, replacement) : text;

    df_reload_if_changed();
    DFConfig *cfg = gConfig;
    if (!cfg || !cfg->revealPath)
        return result;

    if (![text isKindOfClass:[NSString class]] || ![replacement isKindOfClass:[NSString class]])
        return result;

    /* Leave fallback searches ("Search for '%@' in Finder") alone. */
    BOOL finderAction = [text hasPrefix:@"Reveal "] || [text isEqualToString:@"Open in Finder"];
    if (!finderAction || ![replacement hasPrefix:@"/"])
        return result;

    NSString *path = [replacement stringByAbbreviatingWithTildeInPath];
    if (path.length == 0)
        return result;

    return [NSString stringWithFormat:@"%@ %@", result ?: text, path];
}

static long long df_calculate_limit(id self, SEL _cmd)
{
    long long original = gOrigLimit ? gOrigLimit(self, _cmd) : 0;
    DFConfig *cfg = gConfig;

    if (!cfg || cfg->headroom <= 1 || original <= 0)
        return original;

    long long raised = original * cfg->headroom;
    return raised > 20000 ? 20000 : raised;
}

static BOOL df_install(void)
{
    Class cls = objc_getClass("AlfredMetadataQuerier");
    if (!cls) {
        os_log_error(gLog, "depth-filter: AlfredMetadataQuerier not found");
        return NO;
    }

    BOOL hooked = NO;

    Method notify = class_getInstanceMethod(cls, @selector(notifyObservers:));
    if (notify) {
        gOrigNotify = (void *)method_setImplementation(notify, (IMP)df_notify_observers);
        hooked = YES;
    }

    Method limit = class_getInstanceMethod(cls, @selector(calculateLimit));
    if (limit) {
        gOrigLimit = (long long (*)(id, SEL))method_setImplementation(limit, (IMP)df_calculate_limit);
        hooked = YES;
    }

    Method update = class_getInstanceMethod(cls, @selector(updateResults:scopeFolderMatchTerms:));
    if (update) {
        gOrigUpdate = (void *)method_setImplementation(update, (IMP)df_update_results);
        hooked = YES;
    }

    if (!gMdqueryAttempted) {
        gMdqueryAttempted = YES;
        df_mdquery_install();
    }

    if (!gRevealHooked) {
        Class resultsView = objc_getClass("AlfredDefaultResultsView");
        Method replace = resultsView
            ? class_getInstanceMethod(resultsView, @selector(replaceQueryPlaceholder:withText:))
            : NULL;
        if (replace) {
            gOrigReplaceQuery = (void *)method_setImplementation(replace, (IMP)df_replace_query_placeholder);
            gRevealHooked = YES;
            df_log(@"depth-filter: reveal-path hook installed");
        }
    }

    os_log_info(gLog, "depth-filter: objc hooks notify=%d limit=%d update=%d reveal=%d",
                notify != NULL, limit != NULL, update != NULL, gRevealHooked);

    return hooked;
}

static void df_install_with_retry(int attempt)
{
    if (gInstalled)
        return;

    if (df_install()) {
        gInstalled = YES;
        os_log_info(gLog, "depth-filter: installed hooks");
        df_reload_if_changed();
        if (gConfig && gConfig->debugLog)
            df_log(@"depth-filter: installed");
        return;
    }

    if (attempt >= 40)
        return;

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC),
                   dispatch_get_main_queue(), ^{
                       df_install_with_retry(attempt + 1);
                   });
}

__attribute__((constructor)) static void df_init(void)
{
    gLog = os_log_create("com.alfredtweaks.depth-filter", "filter");
    df_install_with_retry(0);

    /* Foundation work is deferred until the app is fully up. */
    dispatch_async(dispatch_get_main_queue(), ^{
        df_reload_if_changed();
    });
}
