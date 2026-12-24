/*
 * Bytes in hex, for the answers of haskoin-indexer.
 *
 * Why: a question of 100 raw transactions writes 100 kB of hex or more.
 * byteStringHex of bytestring looks each byte up in a table, and asks
 * before each whether the buffer has room. This is plain C, in loops that
 * the compiler turns into vectors: 0.06 to 0.16 ns a byte. The same with 4
 * bytes at a time in a number of 64 bits took 0.25.
 *
 * Haskoin.Indexer.Kernel.BytesHex is the Haskell binding.
 */

#ifndef HASKOIN_INDEXER_BYTES_HEX_H
#define HASKOIN_INDEXER_BYTES_HEX_H

#include <stddef.h>
#include <stdint.h>

/* Writes the 2 * size characters of "size" bytes, in small letters. The
 * characters and the bytes must not overlap. */
void haskoin_indexer_bytes_hex(uint8_t *hex, const uint8_t *bytes, size_t size);

#endif
