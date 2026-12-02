#include "df_config.h"

#include <string.h>

int df_depth_of(const char *path)
{
    if (!path || path[0] != '/')
        return 0;

    size_t len = strlen(path);
    if (len == 1)
        return 0;

    int depth = 0;
    for (const char *s = path; *s; s++)
        if (*s == '/')
            depth++;

    if (path[len - 1] == '/')
        depth--;

    return depth < 0 ? 0 : depth;
}

static int prefix_match(const char *path, const char *prefix)
{
    size_t len = strlen(prefix);
    if (strncmp(path, prefix, len) != 0)
        return 0;
    return path[len] == '\0' || path[len] == '/';
}

/* 1 if path is strictly below folder; the folder itself does not count, so
   hiding a folder's contents leaves the folder visible. Trailing slashes in
   the configured path are tolerated. */
static int inside_folder(const char *path, const char *folder)
{
    size_t len = strlen(folder);
    while (len > 1 && folder[len - 1] == '/')
        len--;

    if (len == 0)
        return 0;

    /* "/" hides everything except the root itself. */
    if (len == 1)
        return path[1] != '\0';

    if (strncmp(path, folder, len) != 0)
        return 0;

    if (path[len] != '/')
        return 0;

    return path[len + 1] != '\0';
}

int df_path_inside_hidden(const char *path, const DFConfig *cfg)
{
    if (!path || !cfg)
        return 0;

    for (int i = 0; i < cfg->hiddenCount; i++) {
        const char *folder = cfg->hidden[i];
        if (folder && folder[0] && inside_folder(path, folder))
            return 1;
    }

    return 0;
}

static int effective_limit(const char *path, const DFConfig *cfg)
{
    int limit = cfg->maxDepth;
    size_t best = 0;

    for (int i = 0; i < cfg->rootCount; i++) {
        const DFRoot *r = &cfg->roots[i];
        if (!r->path || !prefix_match(path, r->path))
            continue;
        size_t len = strlen(r->path);
        if (len < best)
            continue;
        best = len;
        limit = r->relative ? r->maxDepth + df_depth_of(r->path) : r->maxDepth;
    }

    return limit;
}

int df_path_allowed(const char *path, const DFConfig *cfg)
{
    if (!path || path[0] != '/')
        return 1;

    if (!cfg)
        return 1;

    /* Hiding a folder's contents is its own tweak: it applies whether or not
       the depth filter is on, and it wins over allowPrefixes because the
       folder was chosen explicitly. */
    if (cfg->hideContents && df_path_inside_hidden(path, cfg))
        return 0;

    if (!cfg->enabled)
        return 1;

    for (int i = 0; i < cfg->allowCount; i++)
        if (cfg->allow[i] && prefix_match(path, cfg->allow[i]))
            return 1;

    const int limit = effective_limit(path, cfg);

    /* Single pass: component depth plus excluded-component matching.
       No allocation, no copying. */
    const char *seg = path + 1;
    int depth = 0;

    while (*seg) {
        const char *end = strchr(seg, '/');
        size_t len = end ? (size_t)(end - seg) : strlen(seg);

        if (len > 0) {
            if (++depth > limit)
                return 0;

            if (cfg->excludeEnabled) {
                for (int i = 0; i < cfg->excludeCount; i++) {
                    const char *ex = cfg->exclude[i];
                    if (ex && strlen(ex) == len && memcmp(seg, ex, len) == 0)
                        return 0;
                }
            }
        }

        if (!end)
            break;
        seg = end + 1;
    }

    return 1;
}
