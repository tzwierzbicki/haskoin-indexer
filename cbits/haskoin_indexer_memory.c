/*
 * The memory that malloc holds free. haskoin_indexer_memory.h says why
 * and how to use it.
 */

#include <stdlib.h>
#ifdef __GLIBC__
#include <malloc.h>
#endif

#include "haskoin_indexer_memory.h"

/* Runs when the program loads, before the runtime starts any thread */
__attribute__((constructor)) static void one_arena(void)
{
#ifdef __GLIBC__
    mallopt(M_ARENA_MAX, 1);
#endif
}

void haskoin_indexer_give_back_free_memory(void)
{
#ifdef __GLIBC__
    malloc_trim(0);
#endif
}
