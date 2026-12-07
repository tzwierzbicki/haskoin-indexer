/*
 * The coder of the seen set of wallet mode: fingerprints of address keys,
 * sorted, coded as gaps with a Golomb-Rice code in blocks of 4,096 bytes.
 *
 * Why: the seen set holds a fingerprint of every address key that the
 * chain has paid, 1.57 billion on Bitcoin, and it must stay small on the
 * drive. A sorted run of fingerprints of w bits, coded as the gaps between
 * them, takes about log2(2^w / n) + 1.5 bits for each, where a plain array
 * takes w (Haskoin.Indexer.Wallet.Seen.Coder says how much on mainnet).
 *
 * Fingerprints. A fingerprint is the first "width" bytes of an address
 * key, 6 to 12 bytes: 48 to 96 bits. In memory and in the arguments of
 * these functions it is those bytes, most significant first, so that
 * fingerprints order as numbers and as bytes alike. The code works on
 * numbers of 128 bits (unsigned __int128 of GCC and Clang), so one code
 * serves every width: at 72 bits and more, a remainder of a gap no longer
 * fits in 64 bits, and a coder of 64-bit words would be wrong there.
 *
 * A block, of HASKOIN_INDEXER_SEEN_BLOCK bytes:
 *
 *   byte 0 and 1   the count c of its fingerprints, most significant
 *                  first, from 1 to HASKOIN_INDEXER_SEEN_MAX_COUNT
 *   byte 2         the Rice parameter k of the block, below 8 * width
 *   byte 3 on      the codes of the c - 1 gaps after the first
 *                  fingerprint, bit by bit, the most significant bit of
 *                  each byte first, then bits of 0 up to the end
 *
 * The first fingerprint of a block is not in it: the table of the first
 * fingerprints of the blocks holds it, and a reader has it in memory. The
 * gap of fingerprint i is d = f(i) - f(i-1) - 1, as the fingerprints of a
 * block are all different. Its code is q = d >> k bits of 0, one bit of
 * 1, then the k low bits of d, the most significant first.
 *
 * The parameter of a block. For gaps that fall as those of random points,
 * the best Rice parameter for a mean gap m is the largest k with 2^k <=
 * 2 ln(phi) m = 0.9624 m (Kiely, 2004, for the geometric law; phi is the
 * golden ratio). The encoder takes m from the block before: the distance
 * from its first fingerprint to the first of the new block, over its
 * count. The first block of a run takes m from the size of the range of
 * the run and a count that the caller gives, which may be too high, as
 * the count of a merge before its duplicates go. So a merge needs no count
 * of what it writes before it writes it, and a block keeps its own
 * parameter where the fingerprints are denser or sparser than elsewhere.
 *
 * Rejected. One parameter for each run, from its count: a merge then
 * writes before it knows its count, which its
 * duplicates lower, and a wrong count costs 0.4 bit for each fingerprint
 * per step of the parameter. The first fingerprint of a block in the
 * block too: 7 to 12 bytes of each 4,096 that the table holds anyway.
 *
 * Checks of a block (haskoin_indexer_seen_decode): a count of 0 or above
 * the largest, a parameter not below the width, a code that passes the
 * end of the block, a fingerprint that passes the largest of the width,
 * and bits after the last code that are not 0. A block that fails one of
 * them is refused, and never read as one with fewer fingerprints.
 *
 * No function keeps a state of its own or does input or output: an
 * encoder is a structure of the caller. Several threads can work at once,
 * each on its own memory. Bytes are read and written one by one, so
 * neither the alignment of the memory nor the byte order of the processor
 * matters.
 *
 * Haskoin.Indexer.Wallet.Seen.Coder is the Haskell binding.
 */

#ifndef HASKOIN_INDEXER_SEEN_H
#define HASKOIN_INDEXER_SEEN_H

#include <stddef.h>
#include <stdint.h>

/* The bytes of a block. */
#define HASKOIN_INDEXER_SEEN_BLOCK 4096
/* The bytes of the header of a block: the count and the parameter. */
#define HASKOIN_INDEXER_SEEN_HEADER 3
/* The bits of a block that hold codes. */
#define HASKOIN_INDEXER_SEEN_PAYLOAD_BITS \
    ((HASKOIN_INDEXER_SEEN_BLOCK - HASKOIN_INDEXER_SEEN_HEADER) * 8)
/* The most fingerprints of a block: the first, and a code of one bit for
 * each gap of 0 with a parameter of 0. */
#define HASKOIN_INDEXER_SEEN_MAX_COUNT (1 + HASKOIN_INDEXER_SEEN_PAYLOAD_BITS)
/* The narrowest and the widest fingerprint, in bytes. */
#define HASKOIN_INDEXER_SEEN_MIN_WIDTH 6
#define HASKOIN_INDEXER_SEEN_MAX_WIDTH 12

/* What a call answers. A call that returns a count returns the negative
 * of a status other than OK when it fails. */
enum haskoin_indexer_seen_status {
    HASKOIN_INDEXER_SEEN_OK = 0,
    /* the width is not 6 to 12 bytes, or the bits of a part pass it */
    HASKOIN_INDEXER_SEEN_BAD_WIDTH = 1,
    /* the memory given for the fingerprints of a block is too small */
    HASKOIN_INDEXER_SEEN_NO_ROOM = 2,
    /* a block has a count of 0, or above the most */
    HASKOIN_INDEXER_SEEN_BAD_COUNT = 3,
    /* a block has a parameter that is not below its width in bits */
    HASKOIN_INDEXER_SEEN_BAD_PARAMETER = 4,
    /* a code passes the end of its block */
    HASKOIN_INDEXER_SEEN_PAST_END = 5,
    /* a fingerprint passes the largest of the width */
    HASKOIN_INDEXER_SEEN_TOO_LARGE = 6,
    /* bits after the last code of a block are not 0 */
    HASKOIN_INDEXER_SEEN_NOT_ZERO = 7,
    /* fingerprints given to be coded or merged go down */
    HASKOIN_INDEXER_SEEN_NOT_SORTED = 8,
};

/*
 * Decodes the block at "block", whose first fingerprint is at "first",
 * into "out", which has room for "capacity" fingerprints of "width" bytes:
 * the count of the block, or the negative of a status. The count of a
 * block is in its first two bytes, so a caller can give exactly the room.
 */
int64_t haskoin_indexer_seen_decode(const uint8_t *block, const uint8_t *first,
                                    unsigned width, uint8_t *out,
                                    size_t capacity);

/*
 * An encoder, which turns sorted fingerprints into the blocks of one file
 * of a run. Its fields are for the encoder only; the caller gives the
 * memory, of haskoin_indexer_seen_encoder_size() bytes, aligned as for a
 * uint64_t. A number of 128 bits is in two words, the high one first.
 */
struct haskoin_indexer_seen_encoder {
    uint32_t width;
    /* 1 once a fingerprint was taken */
    uint32_t started;
    /* the last fingerprint taken */
    uint64_t previous[2];
    /* the first fingerprint of the open block */
    uint64_t first[2];
    /* the mean gap that the parameter of the next block comes from */
    uint64_t mean[2];
    /* the fingerprints of the open block: 0 when none is open */
    uint32_t count;
    /* the bits of codes of the open block */
    uint32_t used;
    /* the parameter of the open block */
    uint32_t parameter;
    uint8_t block[HASKOIN_INDEXER_SEEN_BLOCK];
};

/* The bytes of an encoder. */
size_t haskoin_indexer_seen_encoder_size(void);

/*
 * Starts an encoder for a file whose fingerprints have their first
 * "part_bits" bits fixed, so that its range holds 2^(8 * width -
 * part_bits) fingerprints, and of which there are about "count", which
 * gives the parameter of its first block. A count of 0 is taken as 1.
 * Returns OK, or BAD_WIDTH.
 */
int haskoin_indexer_seen_start(struct haskoin_indexer_seen_encoder *encoder,
                               unsigned width, unsigned part_bits,
                               uint64_t count);

/*
 * Takes "count" fingerprints at "fingerprints", in their order, each one
 * at or above the one before: a fingerprint equal to the one before, in
 * this call or the calls before, is skipped. Each block that the
 * fingerprints fill goes to "blocks", and its first fingerprint to
 * "firsts", until "capacity" blocks are written. Sets "taken" to the count
 * of fingerprints taken, which is "count" unless the room ran out, and
 * returns the count of blocks written, or the negative of NOT_SORTED. The
 * last block of a file stays open until haskoin_indexer_seen_finish.
 */
int64_t haskoin_indexer_seen_encode(struct haskoin_indexer_seen_encoder *encoder,
                                    const uint8_t *fingerprints, size_t count,
                                    uint8_t *blocks, uint8_t *firsts,
                                    size_t capacity, size_t *taken);

/*
 * Writes the open block of an encoder to "block", and its first
 * fingerprint to "first": 1, or 0 when no block is open, as when no
 * fingerprint was taken.
 */
int haskoin_indexer_seen_finish(struct haskoin_indexer_seen_encoder *encoder,
                                uint8_t *block, uint8_t *first);

/*
 * Merges two arrays of fingerprints of "width" bytes, each in order, into
 * "out", which has room for both: their fingerprints in order, each once.
 * Returns the count written, or the negative of BAD_WIDTH or NOT_SORTED.
 */
int64_t haskoin_indexer_seen_merge(unsigned width, const uint8_t *first,
                                   size_t first_count, const uint8_t *second,
                                   size_t second_count, uint8_t *out);

#endif
