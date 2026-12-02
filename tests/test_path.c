#include <stdio.h>

#include "df_config.h"

static int failures;

#define CHECK(cond)                                                       \
    do {                                                                  \
        if (!(cond)) {                                                    \
            printf("FAIL line %d: %s\n", __LINE__, #cond);                 \
            failures++;                                                   \
        }                                                                 \
    } while (0)

int main(void)
{
    char *exclude[] = { "node_modules", ".git", "target" };
    char *allow[] = { "/Applications", "/System/Applications" };
    char *hidden[] = { "/Users/you/Photos", "/Applications/Xcode.app",
                       "/Volumes/ext/Media/" };
    DFRoot roots[] = {
        { .path = "/Users/you/Code", .maxDepth = 5, .relative = 0 },
        { .path = "/Volumes/ext", .maxDepth = 2, .relative = 1 },
    };
    DFConfig cfg = {
        .maxDepth = 4,
        .headroom = 8,
        .debugLog = 0,
        .enabled = 1,
        .excludeEnabled = 1,
        .roots = roots,
        .rootCount = 2,
        .exclude = exclude,
        .excludeCount = 3,
        .allow = allow,
        .allowCount = 2,
        .hidden = hidden,
        .hiddenCount = 3,
    };

    /* Disabled filter keeps everything, including excluded components. */
    DFConfig off = cfg;
    off.enabled = 0;
    CHECK(df_path_allowed("/Users/you/a/b/c/d/e", &off) == 1);
    CHECK(df_path_allowed("/Users/you/node_modules/x", &off) == 1);

    /* Exclusions off still applies the depth limit. */
    DFConfig noExclude = cfg;
    noExclude.excludeEnabled = 0;
    CHECK(df_path_allowed("/Users/you/node_modules/x", &noExclude) == 1);
    CHECK(df_path_allowed("/Users/you/a/b/c", &noExclude) == 0);

    CHECK(df_depth_of("/") == 0);
    CHECK(df_depth_of("/Users") == 1);
    CHECK(df_depth_of("/Users/you/") == 2);
    CHECK(df_depth_of("/Users/you/a") == 3);
    CHECK(df_depth_of("/Users/you/a/b/c/d") == 6);

    /* Global depth of 4 from "/" */
    CHECK(df_path_allowed("/Users/you/a", &cfg) == 1);
    CHECK(df_path_allowed("/Users/you/a/b", &cfg) == 1);
    CHECK(df_path_allowed("/Users/you/a/b/c", &cfg) == 0);
    CHECK(df_path_allowed("/", &cfg) == 1);
    CHECK(df_path_allowed("relative/path", &cfg) == 1);

    /* allowPrefixes wins even over exclusions and depth */
    CHECK(df_path_allowed("/Applications/Xcode.app", &cfg) == 1);
    CHECK(df_path_allowed("/Applications/x/node_modules/y/z/q", &cfg) == 1);
    CHECK(df_path_allowed("/System/Applications/Utilities/Terminal.app", &cfg) == 1);

    /* Excluded components */
    CHECK(df_path_allowed("/Users/you/node_modules/x", &cfg) == 0);
    CHECK(df_path_allowed("/Users/you/.git/config", &cfg) == 0);
    CHECK(df_path_allowed("/Users/you/target/debug", &cfg) == 0);
    CHECK(df_path_allowed("/Users/node_modulesx/file", &cfg) == 1);

    /* Absolute root override: 5 from "/" under /Users/you/Code */
    CHECK(df_path_allowed("/Users/you/Code/a/b", &cfg) == 1);
    CHECK(df_path_allowed("/Users/you/Code/a/b/c", &cfg) == 0);
    CHECK(df_path_allowed("/Users/you/Documents/a/b", &cfg) == 0);

    /* Relative root override: 2 levels under /Volumes/ext (depth 2 + 2) */
    CHECK(df_path_allowed("/Volumes/ext/a/b", &cfg) == 1);
    CHECK(df_path_allowed("/Volumes/ext/a/b/c", &cfg) == 0);

    /* Hide-folder-contents tweak: folders stay, their contents go. */
    DFConfig hide = cfg;
    hide.hideContents = 1;

    CHECK(df_path_allowed("/Users/you/Photos", &hide) == 1);
    CHECK(df_path_allowed("/Users/you/Photos/", &hide) == 1);
    CHECK(df_path_allowed("/Users/you/Photos/a.jpg", &hide) == 0);
    CHECK(df_path_allowed("/Users/you/Photos/2019/a.jpg", &hide) == 0);
    CHECK(df_path_allowed("/Users/you/Photos2/a.jpg", &hide) == 1);
    CHECK(df_path_allowed("/Users/you/Other/a.jpg", &hide) == 1);

    /* A trailing slash in the configured folder is tolerated. */
    CHECK(df_path_allowed("/Volumes/ext/Media", &hide) == 1);
    CHECK(df_path_allowed("/Volumes/ext/Media/sub", &hide) == 0);

    /* Explicit hiding wins over allowPrefixes. */
    CHECK(df_path_allowed("/Applications/Xcode.app", &hide) == 1);
    CHECK(df_path_allowed("/Applications/Xcode.app/Contents/MacOS/Xcode", &hide) == 0);
    CHECK(df_path_allowed("/Applications/Safari.app", &hide) == 1);

    /* Independent of the depth-filter switch. */
    DFConfig onlyHide = hide;
    onlyHide.enabled = 0;
    CHECK(df_path_allowed("/Users/you/Photos/a.jpg", &onlyHide) == 0);
    CHECK(df_path_allowed("/Users/you/a/b/c/d/e/f", &onlyHide) == 1);

    /* Tweak off keeps the contents. */
    DFConfig hideOff = hide;
    hideOff.hideContents = 0;
    CHECK(df_path_allowed("/Users/you/Photos/a.jpg", &hideOff) == 1);

    /* Empty list hides nothing. */
    DFConfig noHidden = hide;
    noHidden.hidden = NULL;
    noHidden.hiddenCount = 0;
    CHECK(df_path_allowed("/Users/you/Photos/a.jpg", &noHidden) == 1);

    /* "/" hides everything except the root itself. */
    char *everything[] = { "/" };
    DFConfig allHidden = hide;
    allHidden.hidden = everything;
    allHidden.hiddenCount = 1;
    CHECK(df_path_allowed("/", &allHidden) == 1);
    CHECK(df_path_allowed("/Users", &allHidden) == 0);

    if (failures == 0)
        printf("all path tests passed\n");
    return failures == 0 ? 0 : 1;
}
