/*
 * The wait for a group of reads. haskoin_indexer_cold.h says why.
 */

#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <sys/types.h>
#include <unistd.h>

#include "haskoin_indexer_cold.h"

/* How much one advice asks for. Linux brings no more for one than the drive
 * takes in a request, 128 KiB on an encrypted drive, and drops the rest
 * without a word: a block of 2 MiB came in 16 waits or more. */
#define PIECE 65536

/* The size of the piece of a read after so many bytes. */
static size_t piece(const struct haskoin_indexer_cold_read *read, uint64_t done)
{
    uint64_t left = read->size - done;
    return left < PIECE ? (size_t)left : PIECE;
}

void haskoin_indexer_cold_wait(const struct haskoin_indexer_cold_read *reads,
                               size_t count)
{
    uint8_t thrown[PIECE];
#ifdef POSIX_FADV_WILLNEED
    for (size_t i = 0; i < count; i++)
        for (uint64_t done = 0; done < reads[i].size; done += PIECE)
            posix_fadvise((int)reads[i].file, (off_t)(reads[i].at + done),
                          (off_t)piece(&reads[i], done), POSIX_FADV_WILLNEED);
#endif
    for (size_t i = 0; i < count; i++)
        for (uint64_t done = 0; done < reads[i].size;) {
            ssize_t got = pread((int)reads[i].file, thrown,
                                piece(&reads[i], done),
                                (off_t)(reads[i].at + done));
            if (got > 0)
                done += (uint64_t)got;
            else if (got == 0 || errno != EINTR)
                break;
        }
}
