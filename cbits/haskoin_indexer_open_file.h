/*
 * What the system says of an open file, for haskoin-indexer: not a kernel,
 * but one call of the system without what the Haskell library puts around
 * it.
 *
 * Why: a reader in Haskell of a file of the node that is kept open asks its
 * size and whether a name still names it (Haskoin.Indexer.Node.OpenFiles,
 * which says why the fetch kernel does not). The
 * package unix gives both, from a copy of the struct of the system in
 * memory of its own, and guards the read of each field against a second
 * thread that evaluates it (unsafePerformIO), for which the runtime walks
 * the stack of the thread. For 100 raw transactions these guards alone
 * took 8 % of the processor time.
 *
 * The contract. "file" is a descriptor. The call asks the system for the
 * state of its file (fstat), which does not wait for a drive, and changes
 * nothing. It answers twice the size of the file, plus 1 when a name
 * names the file, or -1 when fstat fails, with errno set.
 *
 * Haskoin.Indexer.Node.OpenFiles is the Haskell binding.
 */

#ifndef HASKOIN_INDEXER_OPEN_FILE_H
#define HASKOIN_INDEXER_OPEN_FILE_H

#include <stdint.h>

int64_t haskoin_indexer_open_file_state(int file);

#endif
