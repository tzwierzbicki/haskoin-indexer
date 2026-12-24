/*
 * The gzip kernel of haskoin-indexer: an encoder of gzip (RFC 1952 and
 * 1951) made for the JSON of the answers, which is mostly hex.
 *
 * Why: haskoin-wallet asks for gzip, and zlib at level 1 took as much
 * processor time as the rest of the answer. docs/design/http.md, "The gzip
 * of the indexer", has the measures against zlib, libdeflate and zlib-ng.
 *
 * What makes it fast, and small on hex:
 *
 * - Repeats shorter than 6 bytes are not looked for. Four digits of hex
 *   are 16 bits as literals and some 20 bits as a repeat, so the repeats
 *   of 3 to 5 bytes that a general encoder takes make hex longer, and
 *   finding them takes most of its time.
 * - One place is kept for each hash, and the search takes longer steps
 *   the longer it finds nothing, as LZ4 and zstd do: signatures and keys
 *   hold no repeats.
 * - The codes are made for each block (dynamic Huffman codes), and four
 *   literals are written at a time.
 *
 * A body is one gzip member. It goes in by pieces: haskoin_indexer_gzip_take
 * copies bytes into the window until a block is full, and
 * haskoin_indexer_gzip_block writes that block. No call works on more than
 * one block of 64 kB, so each is short enough for an unsafe foreign call.
 * The bytes made do not depend on how the body is cut into pieces, nor on
 * the bodies that the encoder made before.
 *
 * An encoder is about 260 kB, allocates nothing, and may
 * be left in the middle of a body: haskoin_indexer_gzip_start begins a new
 * one from any state. One thread at a time uses an encoder.
 *
 * Haskoin.Indexer.Kernel.Gzip is the Haskell binding.
 */

#ifndef HASKOIN_INDEXER_GZIP_H
#define HASKOIN_INDEXER_GZIP_H

#include <stddef.h>
#include <stdint.h>

/* The most bytes of a body in one block: the most that a stored block of
 * deflate holds, so that a block which does not compress is stored whole. */
#define HASKOIN_INDEXER_GZIP_BLOCK 65535

/* What a block may take more than its bytes: the header and the end of
 * gzip, the header of a stored block, and the 8 bytes written at a time. */
#define HASKOIN_INDEXER_GZIP_MORE 64

struct haskoin_indexer_gzip;

/* The bytes of an encoder, aligned as malloc aligns. The caller gives the
 * memory, so that it can be of the heap of GHC. */
size_t haskoin_indexer_gzip_size(void);

/* Makes an encoder of haskoin_indexer_gzip_size bytes. */
void haskoin_indexer_gzip_init(struct haskoin_indexer_gzip *g);

/* Begins a body: the first one too. */
void haskoin_indexer_gzip_start(struct haskoin_indexer_gzip *g);

/* Takes bytes of the body and gives how many it took: fewer than "size"
 * when the block is full, and none until it is written. */
size_t haskoin_indexer_gzip_take(struct haskoin_indexer_gzip *g,
                                 const uint8_t *bytes, size_t size);

/* Writes the bytes taken as a block, the last one of the body when "last"
 * is not 0, and gives its size. "out" has room for the bytes taken since
 * the last block and HASKOIN_INDEXER_GZIP_MORE. */
size_t haskoin_indexer_gzip_block(struct haskoin_indexer_gzip *g, int last,
                                  uint8_t *out);

/* The CRC-32 of gzip, added to "crc" (0 to begin), without the instructions
 * of the processor when "portable" is not 0: for the check of the kernel. */
uint32_t haskoin_indexer_gzip_crc(const struct haskoin_indexer_gzip *g,
                                  int portable, uint32_t crc,
                                  const uint8_t *bytes, size_t size);

#endif
