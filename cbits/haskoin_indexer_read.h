/*
 * The read of the start of a file past the page cache, for
 * haskoin-indexer: not a kernel, but a call of the system that the
 * Haskell libraries of the package do not give (O_DIRECT).
 *
 * Why: step 2 of the first build reads every block file and undo file of
 * the node once, about 800 GB on mainnet, each in one piece, and never
 * reads them again. Through the page cache, the system copies each byte
 * once more, and must then push these pages out of the cache to make
 * room. On the NVMe drive of the development machine, cold reads of 13.4
 * GB of block files took 0.22 s of system time for each GB with 4 threads
 * and 0.6 to 0.7 s with 24, against 0.075 s and 0.13 to 0.19 s past the
 * cache, and ran at 4.7 GB/s against 7.1 with 4 threads. The scan of 77
 * GB of the node's files took 25 s in place of 36.5 inside 4 cores, and
 * 13.5 s in place of 17.8 on 24 cores: architecture.md, "Reads past the
 * cache of the system". The pages that the cache keeps instead are those
 * of the files that step 2 writes and the later steps read.
 *
 * A read past the cache wants its memory, its place in the file and its
 * size to be multiples of the block size of the file system: the caller
 * gives memory aligned to HASKOIN_INDEXER_READ_ALIGN with room for the
 * size rounded up to it. A file system that refuses such reads (EINVAL:
 * some network and overlay file systems) is read through the cache, with
 * the same result. A system without O_DIRECT always reads through the
 * cache.
 *
 * Haskoin.Indexer.Build.Drive is the Haskell binding.
 */

#ifndef HASKOIN_INDEXER_READ_H
#define HASKOIN_INDEXER_READ_H

#include <stddef.h>
#include <stdint.h>

/* The alignment of the memory and the unit of the sizes of a read past
 * the cache: the largest block size of the usual file systems. */
#define HASKOIN_INDEXER_READ_ALIGN 4096

/* Reads at most "size" bytes from the start of the file at "path" into
 * "buffer", which is aligned to HASKOIN_INDEXER_READ_ALIGN and holds
 * "size" rounded up to it. With "direct" not 0, past the page cache when
 * the file system allows it; with 0, through the cache. Returns the count
 * of bytes read, less than "size" only when the file is shorter, or -1
 * with errno set. */
int64_t haskoin_indexer_read_start(const char *path, void *buffer, size_t size,
                                   int direct);

#endif
