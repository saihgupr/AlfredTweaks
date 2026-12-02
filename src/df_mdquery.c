//
//  df_mdquery.c
//
//  Filters MDQuery result enumeration by patching the Alfred Framework's
//  __got entries for MDQueryGetResultCount / MDQueryGetResultAtIndex.
//  Only active inside -[AlfredMetadataQuerier updateResults:...], so the
//  folder browser's own queries are never touched.
//
//  The framework uses chained fixups, so there is no indirect symbol table
//  to walk; slots are matched by their already-resolved value.
//

#include "df_mdquery.h"
#include "df_config.h"

#include <CoreFoundation/CoreFoundation.h>
#include <CoreServices/CoreServices.h>
#include <dlfcn.h>
#include <limits.h>
#include <mach/mach.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <os/log.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>

static CFIndex (*gOrigCount)(MDQueryRef);
static CFTypeRef (*gOrigAtIndex)(MDQueryRef, CFIndex);

static pthread_mutex_t gLock = PTHREAD_MUTEX_INITIALIZER;
static MDQueryRef gCachedQuery;
static CFIndex *gCachedIndices;
static CFIndex gCachedCount;
static __thread int gDepth;

static os_log_t gLog;

/* MARK: - framework lookup and GOT patching */

static const struct mach_header_64 *df_framework_header(intptr_t *slide)
{
    for (uint32_t i = 0; i < _dyld_image_count(); i++) {
        const char *name = _dyld_get_image_name(i);
        if (!name || !strstr(name, "Alfred Framework.framework"))
            continue;
        *slide = _dyld_get_image_vmaddr_slide(i);
        return (const struct mach_header_64 *)_dyld_get_image_header(i);
    }
    return NULL;
}

static int df_patch_symbol(const struct mach_header_64 *mh, intptr_t slide,
                           const char *name, void *replacement, void **original)
{
    void *target = dlsym(RTLD_DEFAULT, name);
    if (!target) {
        os_log_error(gLog, "depth-filter: dlsym(%s) failed", name);
        return 0;
    }

    int patched = 0;
    const uint8_t *cursor = (const uint8_t *)(mh + 1);

    for (uint32_t i = 0; i < mh->ncmds; i++) {
        const struct load_command *lc = (const struct load_command *)cursor;

        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)lc;
            const struct section_64 *sect = (const struct section_64 *)(seg + 1);

            for (uint32_t j = 0; j < seg->nsects; j++, sect++) {
                if ((sect->flags & SECTION_TYPE) != S_NON_LAZY_SYMBOL_POINTERS)
                    continue;

                size_t slots = (size_t)(sect->size / sizeof(void *));
                for (size_t k = 0; k < slots; k++) {
                    void **slot = (void **)(slide + (intptr_t)sect->addr + k * sizeof(void *));
                    if (*slot != target)
                        continue;

                    vm_address_t page = (vm_address_t)slot & ~(vm_address_t)(vm_page_size - 1);
                    kern_return_t result = vm_protect(mach_task_self(), page, vm_page_size, false,
                                                      VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
                    if (result != KERN_SUCCESS) {
                        os_log_error(gLog, "depth-filter: vm_protect failed (%d)", result);
                        return -1;
                    }

                    if (original && *original == NULL)
                        *original = *slot;
                    *slot = replacement;
                    patched++;
                }
            }
        }

        cursor += lc->cmdsize;
    }

    return patched;
}

/* MARK: - filtered view */

static void df_build_locked(MDQueryRef query)
{
    free(gCachedIndices);
    gCachedIndices = NULL;
    gCachedCount = 0;
    gCachedQuery = query;

    CFIndex total = gOrigCount ? gOrigCount(query) : 0;
    if (total <= 0)
        return;

    CFIndex *indices = malloc(sizeof(CFIndex) * (size_t)total);
    if (!indices)
        return;

    DFConfig *cfg = df_current_config();
    CFIndex kept = 0;
    char buffer[PATH_MAX];

    for (CFIndex i = 0; i < total; i++) {
        CFTypeRef item = gOrigAtIndex ? gOrigAtIndex(query, i) : NULL;
        CFStringRef path = NULL;

        if (item) {
            CFTypeRef value = MDItemCopyAttribute((MDItemRef)item, kMDItemPath);
            if (value && CFGetTypeID(value) == CFStringGetTypeID()) {
                path = (CFStringRef)value;
            } else if (value) {
                CFRelease(value);
            }
        }

        if (!path || !CFStringGetFileSystemRepresentation(path, buffer, sizeof(buffer))) {
            if (path)
                CFRelease(path);
            indices[kept++] = i;
            continue;
        }

        if (df_path_allowed(buffer, cfg)) {
            indices[kept++] = i;
            df_debug_log_path(buffer, 1);
        } else {
            df_debug_log_path(buffer, 0);
        }

        CFRelease(path);
    }

    gCachedIndices = indices;
    gCachedCount = kept;

    df_stats_write((long)kept, (long)total);

    os_log_info(gLog, "depth-filter: mdquery kept %ld of %ld", (long)kept, (long)total);
}

static CFIndex df_result_count(MDQueryRef query)
{
    if (gDepth == 0 || !gOrigCount)
        return gOrigCount(query);

    pthread_mutex_lock(&gLock);
    if (gCachedQuery != query)
        df_build_locked(query);
    CFIndex count = gCachedCount;
    pthread_mutex_unlock(&gLock);

    return count;
}

static CFTypeRef df_result_at_index(MDQueryRef query, CFIndex index)
{
    if (gDepth == 0 || !gOrigAtIndex)
        return gOrigAtIndex(query, index);

    pthread_mutex_lock(&gLock);
    if (gCachedQuery != query)
        df_build_locked(query);
    CFIndex mapped = (index >= 0 && index < gCachedCount) ? gCachedIndices[index] : -1;
    pthread_mutex_unlock(&gLock);

    if (mapped < 0)
        return gOrigAtIndex(query, index);

    return gOrigAtIndex(query, mapped);
}

/* MARK: - public */

int df_mdquery_install(void)
{
    if (!gLog)
        gLog = os_log_create("com.alfredtweaks.depth-filter", "mdquery");

    intptr_t slide = 0;
    const struct mach_header_64 *header = df_framework_header(&slide);
    if (!header) {
        os_log_error(gLog, "depth-filter: Alfred Framework image not found");
        return 0;
    }

    int countHooked = df_patch_symbol(header, slide, "MDQueryGetResultCount",
                                      (void *)df_result_count, (void **)&gOrigCount);
    int indexHooked = df_patch_symbol(header, slide, "MDQueryGetResultAtIndex",
                                      (void *)df_result_at_index, (void **)&gOrigAtIndex);

    os_log_info(gLog, "depth-filter: mdquery hooks count=%d index=%d", countHooked, indexHooked);

    return countHooked > 0 && indexHooked > 0;
}

void df_mdquery_begin(void)
{
    gDepth++;
}

void df_mdquery_end(void)
{
    if (gDepth > 0)
        gDepth--;
}

void df_mdquery_invalidate(void)
{
    pthread_mutex_lock(&gLock);
    free(gCachedIndices);
    gCachedIndices = NULL;
    gCachedCount = 0;
    gCachedQuery = NULL;
    pthread_mutex_unlock(&gLock);
}
