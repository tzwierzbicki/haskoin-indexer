/*
 * The chunk kernel of haskoin-indexer: writes the records of a bucket
 * file in fewer bytes, and reads them back.
 *
 * Why: step 2 of the first build writes 11 billion records to bucket
 * files, and the later steps read them once. The drive limits the step,
 * and these files are most of what a first build needs of room on it. A
 * record of the scanner (haskoin_indexer_scan.h) has a fixed size, so
 * that it can be sorted, and most of its numbers are small, or near those
 * of the record before it in its file.
 *
 * The contract. A chunk is the records of one full buffer of the router
 * (haskoin_indexer_route.h). It is decoded alone, with nothing but its own
 * bytes, and gives back the same records, byte for byte, in their order.
 * A bucket file is chunks, one after the other, in any order: each task of
 * the scan adds its own.
 *
 * The layout of a chunk, each number least significant byte first:
 *
 *   4  the bytes of the chunk, these 4 and the checksum included
 *   4  the count of its records
 *   4  the smallest of the first numbers of its records: the height of a
 *      spend record, the first 4 bytes of the address key of the others
 *   1  W, in the 4 low bits: the bytes that the largest of these numbers
 *      takes, less the smallest one, from 1 to 4; the kind of the records
 *      in the 4 high bits, so that no chunk is read as one of another kind
 *   .. the records
 *   4  the CRC-32C of all the bytes before
 *
 * A record is these fields:
 *
 *   spend     W  the height, less the smallest one of the chunk
 *             8  the start of the id
 *             1  the index of the output, or ff and then its 4 bytes
 *             2  the spender (see below)
 *             1  the index of the input, or ff and then its 2 bytes
 *   funding   1  the bytes of the amount, 0 to 7, in the 3 low bits; the 5
 *                bits above are the mark of the amount, or 31 when it is
 *                31 or more
 *             W  the first 4 bytes of the key, less the smallest ones
 *             8  the rest of the key
 *             2  the transaction (see below)
 *             2  the position, or ffff and then its 4 bytes
 *             2  the mark of the amount, only when the bits above say 31
 *             .. the amount without its mark
 *   history   W  the first 4 bytes of the key, less the smallest ones
 *             8  the rest of the key
 *             2  the transaction (see below)
 *
 * A transaction number is what it adds to the one of the record before it
 * in the chunk, or ffff and then its 4 bytes: for the first record, for a
 * number below the one before, and for one that is 65,535 or more above.
 * The records of a bucket come in the order of the scan, so they are
 * near each other. The mark of an amount is its 13 high bits: the index of
 * the output and the mark of the tokens. No amount below 2^51 satoshis,
 * which is more than there are of them, uses these bits.
 *
 * On mainnet a spend record takes 14 bytes in place of 22, a funding
 * record about 19 in place of 28, and a history record 13 in place of 16.
 *
 * The checksum is there because a byte that changed in a bucket file would
 * give an index that answers wrong: a key has no rule that would show it.
 * The decoder still trusts no number of a chunk: whatever the bytes, it
 * reads and writes inside the memory that it was given.
 *
 * Rejected, with no measure: numbers of 7 bits a byte, with a bit that says that more
 * follow. Their lengths vary from one record to the next, and the
 * processor guesses each wrong often; here only the length of an amount
 * varies, and it is not guessed. Rejected too: a general compressor, which
 * finds little in keys that are hashes, for more work.
 *
 * The code is plain C11 for any processor: numbers are read and written
 * byte by byte, which the compiler joins, so neither the byte order nor an
 * alignment matters. No function allocates memory or keeps a state.
 */

#ifndef HASKOIN_INDEXER_CHUNK_H
#define HASKOIN_INDEXER_CHUNK_H

#include <stddef.h>
#include <stdint.h>

/* The kinds of record, in the order of the constructors of RecordKind of
 * Haskoin.Indexer.Build.ScanFiles. */
enum haskoin_indexer_chunk_kind {
    HASKOIN_INDEXER_CHUNK_SPENDS = 0,
    HASKOIN_INDEXER_CHUNK_FUNDINGS = 1,
    HASKOIN_INDEXER_CHUNK_HISTORIES = 2,
};

/* What haskoin_indexer_chunk_decode answers. */
enum haskoin_indexer_chunk_status {
    /* every chunk that was read is right */
    HASKOIN_INDEXER_CHUNK_OK = 0,
    /* the chunk that comes next is not one, or its bytes changed */
    HASKOIN_INDEXER_CHUNK_DAMAGED = 1,
};

/* The room that haskoin_indexer_chunk_encode needs for this count of
 * records of a kind: what they take at most, and a few bytes more. */
size_t haskoin_indexer_chunk_room(int kind, size_t count);

/*
 * Writes "count" records of a kind, one after the other at "records", as
 * one chunk at "out", which has the room of haskoin_indexer_chunk_room and
 * does not overlap the records. Returns the bytes of the chunk. The count
 * is 1 or more, and at most 2^24.
 */
size_t haskoin_indexer_chunk_encode(int kind, const uint8_t *records,
                                    size_t count, uint8_t *out);

/*
 * Reads the chunks at the start of "size" bytes, and writes their records
 * one after the other at "records", which has room for "capacity" of them.
 * It stops before a chunk whose bytes are not all there, or whose records
 * have no room.
 *
 * Sets "used" to the bytes of the chunks that were read, and "count" to
 * the records written. When the answer is HASKOIN_INDEXER_CHUNK_DAMAGED,
 * they are those of the chunks before the one that is refused, and the
 * records after them hold anything.
 */
int haskoin_indexer_chunk_decode(int kind, const uint8_t *bytes, size_t size,
                                 uint8_t *records, size_t capacity,
                                 size_t *used, size_t *count);

#endif
