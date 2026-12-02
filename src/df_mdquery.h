#ifndef DF_MDQUERY_H
#define DF_MDQUERY_H

/* Patches the framework's __got slots for MDQueryGetResultCount/AtIndex.
   Returns 1 if both hooks are in place. */
int df_mdquery_install(void);

/* Filtering only applies between begin/end, so folder browsing is untouched. */
void df_mdquery_begin(void);
void df_mdquery_end(void);
void df_mdquery_invalidate(void);

#endif
