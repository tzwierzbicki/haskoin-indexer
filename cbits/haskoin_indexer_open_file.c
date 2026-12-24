/*
 * The state of an open file. haskoin_indexer_open_file.h says why and how
 * to use it.
 */

/* fstat of files past 2 GB, on a system of 32 bits too */
#define _FILE_OFFSET_BITS 64
#define _XOPEN_SOURCE 700

#include <sys/stat.h>

#include "haskoin_indexer_open_file.h"

int64_t haskoin_indexer_open_file_state(int file)
{
    struct stat now;
    if (fstat(file, &now) != 0)
        return -1;
    return (int64_t)now.st_size * 2 + (now.st_nlink > 0);
}
