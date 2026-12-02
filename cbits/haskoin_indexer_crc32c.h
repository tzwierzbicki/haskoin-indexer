/*
 * The CRC-32C kernel of haskoin-indexer: the CRC-32C of a range of
 * memory, with the CRC32 instruction of x86-64 processors when the
 * processor has it.
 *
 * Why: the index keeps a CRC-32C of each group of undo entries of the
 * node's undo files (Haskoin.Indexer.Files.UndoGroups), so that a full
 * transaction reads only the bytes of its own group and still finds a
 * byte that changed since the first build. The first build computes
 * these CRCs over the 110 GB of undo data of mainnet, and a question
 * computes one for each full transaction that it reads.
 *
 * CRC-32C is the CRC of Castagnoli (iSCSI, RFC 3720, appendix B.4): the
 * reflected polynomial 0x82F63B78, starting from 0xFFFFFFFF and ending
 * with an exclusive or of 0xFFFFFFFF. It finds every change of 32 bits
 * or fewer in a row, and misses a random change once in 2^32. It is
 * chosen over the CRC-32 of zlib because SSE 4.2 has an instruction for
 * it, which computes 8 bytes in a few cycles: a table takes a cycle or
 * more for each byte.
 *
 * There are two implementations: one with the CRC32 instruction of SSE
 * 4.2, and a portable one in plain C with a table of 256 numbers. The
 * first is compiled with a function attribute, not with a compiler flag,
 * so the program still runs on a processor without the instruction. The
 * processor is asked once (cpuid) whether it has it, as the SHA-256
 * kernel asks for its instructions. A test can choose either
 * implementation, to check both on the same machine.
 *
 * No function allocates memory or keeps a state but the answer of the
 * processor, so several threads compute at once.
 *
 * Haskoin.Indexer.Kernel.Crc32c is the Haskell binding. The scanner of
 * blocks, in C, calls haskoin_indexer_crc32c directly.
 */

#ifndef HASKOIN_INDEXER_CRC32C_H
#define HASKOIN_INDEXER_CRC32C_H

#include <stddef.h>
#include <stdint.h>

/* The implementations. */
enum haskoin_indexer_crc32c_impl {
    /* plain C with a table, on every processor */
    HASKOIN_INDEXER_CRC32C_PORTABLE = 0,
    /* the CRC32 instruction of SSE 4.2, on x86-64 */
    HASKOIN_INDEXER_CRC32C_SSE42 = 1,
};

/* 1 when this processor can run the implementation "impl", else 0. */
int haskoin_indexer_crc32c_available(int impl);

/* The CRC-32C of "size" bytes at "data", with the fastest implementation
 * of this processor. "data" may be NULL when "size" is 0. */
uint32_t haskoin_indexer_crc32c(const void *data, size_t size);

/* The CRC-32C of "size" bytes at "data" with the implementation "impl",
 * written to "out". Returns 1, or 0 when this processor cannot run it,
 * and then writes nothing. */
int haskoin_indexer_crc32c_with(int impl, const void *data, size_t size,
                                uint32_t *out);

#endif
