/*
 * The reads of haskoin-indexer whose bytes are not in the memory of the
 * system ("cold"): how a kernel notes them, and the one call that waits for
 * a group of them.
 *
 * Why: the kernels read from the memory of the system only
 * (haskoin_indexer_lookup.h). A question of 100 transactions with nothing in
 * memory has 700 reads to wait for. As a call each, on a thread each, that
 * took 8 to 15 us of the processor for a read, most of it to hand the core
 * of the runtime from thread to thread, where a read costs the system 3 us.
 *
 * So a kernel that misses bytes notes where they are, and says so. Haskell
 * collects what the items of a question miss, has them all read in one call
 * of the function below, and asks the kernels again, which then come one
 * read further (Haskoin.Indexer.Cold and Haskoin.Indexer.FanOut).
 */

#ifndef HASKOIN_INDEXER_COLD_H
#define HASKOIN_INDEXER_COLD_H

#include <stddef.h>
#include <stdint.h>

/* The bytes that a read did not find in memory. */
struct haskoin_indexer_cold_read {
    /* a descriptor */
    int64_t file;
    uint64_t at;
    uint64_t size;
};

/* What a kernel answers for such reads: it noted one at least. */
#define HASKOIN_INDEXER_COLD (-2)

/* The read of a kernel: haskoin_indexer_lookup_read. */
typedef int64_t (*haskoin_indexer_cached_read)(int fd, void *buffer, size_t size,
                                               uint64_t at);

/* Notes the bytes that a read of "size" bytes at "at" did not find, from the
 * count that it "got", below "size": 1, or 0 when it is not the memory that
 * lacks them, because the system cannot say or the file ends before. */
static inline int haskoin_indexer_cold_note(struct haskoin_indexer_cold_read *cold,
                                            haskoin_indexer_cached_read read,
                                            int64_t got, int64_t file,
                                            uint64_t at, uint64_t size)
{
    if (got > 0) {
        /* The first pages only, or the end of the file: ask for the next
         * byte */
        uint8_t next;
        at += (uint64_t)got;
        size -= (uint64_t)got;
        got = read((int)file, &next, 1, at);
        /* It came meanwhile, and so may the others */
        if (got == 1)
            got = -1;
    }
    if (got != -1)
        return 0;
    *cold = (struct haskoin_indexer_cold_read){file, at, size};
    return 1;
}

/*
 * Brings bytes from the drive to the memory of the system, and returns once
 * they are there. The system is told of all of them first, so the drive has
 * them all in its queue, then all the bytes of each are read and thrown
 * away: the last one can be there before the others. A system that does not
 * take such an advice reads them one after the other.
 *
 * It waits, so Haskell calls it "safe". It reports no failure: the bytes are
 * then still missing when the kernel asks again. A descriptor that was closed
 * meanwhile, or that names another file now, does no harm: a read at a place
 * changes nothing of any file.
 */
void haskoin_indexer_cold_wait(const struct haskoin_indexer_cold_read *reads,
                               size_t count);

#endif
