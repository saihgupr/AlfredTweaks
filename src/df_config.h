#ifndef DF_CONFIG_H
#define DF_CONFIG_H

/* One per-root override. `relative` == 0 means maxDepth is counted from "/",
   otherwise it is counted from the root itself. */
typedef struct {
    char *path;
    int maxDepth;
    int relative;
} DFRoot;

typedef struct {
    int maxDepth;
    int headroom;
    int debugLog;
    int enabled;
    int revealPath;
    int hideContents;
    int excludeEnabled;
    DFRoot *roots;
    int rootCount;
    char **exclude;
    int excludeCount;
    char **allow;
    int allowCount;
    char **hidden;
    int hiddenCount;
} DFConfig;

/* Number of path components after "/" ("/" -> 0, "/Users" -> 1). */
int df_depth_of(const char *path);

/* 1 if the path survives the filter, 0 if it must be dropped. */
int df_path_allowed(const char *path, const DFConfig *cfg);

/* 1 if the path is strictly inside one of cfg->hidden folders. The folder
   itself is not inside itself, so it stays visible in results. */
int df_path_inside_hidden(const char *path, const DFConfig *cfg);

/* Implemented in depthfilter.m; defined here so the MDQuery layer can use them. */
DFConfig *df_current_config(void);
void df_debug_log_path(const char *path, int kept);

/* Last query's kept/total counts, for the preferences UI. */
void df_stats_write(long kept, long total);

#endif
