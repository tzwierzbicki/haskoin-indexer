/*
 * The record of a key in the sorted files of the index.
 * haskoin_indexer_lookup.h says why and how to use it.
 */

#include <string.h>

#include "haskoin_indexer_lookup.h"

#define UNDECIDED HASKOIN_INDEXER_LOOKUP_UNDECIDED
#define ABSENT HASKOIN_INDEXER_LOOKUP_ABSENT
#define FOUND HASKOIN_INDEXER_LOOKUP_FOUND
#define BLOCK HASKOIN_INDEXER_LOOKUP_BLOCK

/* Bytes of the offset of an entry of a table of first keys. */
#define OFFSET 6

/* Bytes of an unspent output, of an entry of the table of the blocks of a
 * history, and how many transactions such a block has. */
#define OUTPUT 16
#define DIRECTORY_ENTRY 6
#define HISTORY_BLOCK 1024

/* The largest count or size of a record: with it, no sum below passes 64
 * bits (countAt of Haskoin.Indexer.Files.Address.Record). */
#define MOST ((uint64_t)0x3fffffffffff)

/* How many ranks are guessed before the ranks left are halved. */
#define GUESSES 8

_Static_assert(sizeof(struct haskoin_indexer_lookup_start) == 104,
               "the binding reads 13 numbers of 8 bytes");

/* A number of "size" bytes, most significant first. */
static inline uint64_t big_endian(const uint8_t *at, size_t size)
{
    uint64_t n = 0;
    for (size_t i = 0; i < size; i++)
        n = n << 8 | at[i];
    return n;
}

/* The first 8 bytes of a key as a number, most significant first: written
 * out, it compiles to one load, on a processor of either byte order. */
static inline uint64_t first_of(const uint8_t *key)
{
    return (uint64_t)key[0] << 56 | (uint64_t)key[1] << 48 |
           (uint64_t)key[2] << 40 | (uint64_t)key[3] << 32 |
           (uint64_t)key[4] << 24 | (uint64_t)key[5] << 16 |
           (uint64_t)key[6] << 8 | (uint64_t)key[7];
}

size_t haskoin_indexer_lookup_rank(const uint8_t *records, size_t count,
                                   size_t stride, const uint8_t *key,
                                   size_t key_size, int above)
{
    const uint64_t sought = first_of(key);
    /* Ranks for each step of the first 8 bytes of a key */
    const double density = (double)count / 18446744073709551616.0;
    size_t low = 0, high = count;
    size_t at = (size_t)((double)sought * density);
    for (int looks = 1; low < high; looks++) {
        if (at < low)
            at = low;
        if (at >= high)
            at = high - 1;
        const uint8_t *record = records + at * stride;
        uint64_t first = first_of(record);
        int below = first < sought;
        if (first == sought) {
            int order = memcmp(record + 8, key + 8, key_size - 8);
            below = above ? order <= 0 : order < 0;
        }
        size_t from = at;
        if (below)
            low = at + 1;
        else
            high = at;
        if (looks >= GUESSES) {
            at = low + (high - low) / 2;
        } else if (first < sought) {
            at = from + (size_t)((double)(sought - first) * density);
        } else {
            size_t back = (size_t)((double)(first - sought) * density);
            at = back < from ? from - back : 0;
        }
    }
    return low;
}

/* The place of the block of a file that has the records of a key, if the
 * file has them. 0 when the key is below the first one of the file, and
 * -1 for a table that gives no place in the file. */
static int block_of(const uint8_t *keys, size_t blocks, uint64_t end,
                    const uint8_t *key, size_t key_size, uint64_t *offset,
                    uint64_t *size)
{
    const size_t stride = key_size + OFFSET;
    size_t after = haskoin_indexer_lookup_rank(keys, blocks, stride, key,
                                               key_size, 1);
    if (after == 0)
        return 0;
    uint64_t from = big_endian(keys + (after - 1) * stride + key_size, OFFSET);
    uint64_t to = after < blocks
                      ? big_endian(keys + after * stride + key_size, OFFSET)
                      : end;
    if (from >= to || to > end)
        return -1;
    *offset = from;
    *size = to - from;
    return 1;
}

/* Reads the page of a block, all of it: 1, UNDECIDED, or COLD with the read
 * noted. */
static int read_page(haskoin_indexer_lookup_read read, int fd, uint8_t *page,
                     size_t size, uint64_t offset,
                     struct haskoin_indexer_cold_read *cold)
{
    int64_t got = read(fd, page, size, offset);
    if (got == (int64_t)size)
        return 1;
    return haskoin_indexer_cold_note(cold, read, got, fd, offset, size)
               ? HASKOIN_INDEXER_COLD
               : UNDECIDED;
}

/* The number of variable length at "*at" of "size" bytes, as
 * Sediment.Vlq.vlqAt reads it. Moves "*at" past it. 0 for bytes that are
 * not such a number, or that are one above "most". */
static inline int number_at(const uint8_t *bytes, size_t size, size_t *at,
                            uint64_t most, uint64_t *number)
{
    size_t next = *at;
    if (next >= size || bytes[next] == 0x80)
        return 0;
    uint64_t n = 0;
    uint8_t byte;
    do {
        if (next >= size || n > UINT64_MAX >> 7)
            return 0;
        byte = bytes[next++];
        n = n << 7 | (byte & 0x7f);
    } while (byte >= 0x80);
    *at = next;
    *number = n;
    return n <= most;
}

/* The start of the record at the first of "size" bytes, by the rules of
 * decodeStart of Haskoin.Indexer.Files.Address.Record. 0 for bytes that
 * it refuses. */
static int read_start(const uint8_t *bytes, size_t size, int recent,
                      struct haskoin_indexer_lookup_start *start)
{
    size_t at = HASKOIN_INDEXER_LOOKUP_ADDRESS_KEY;
    uint64_t body;
    if (!number_at(bytes, size, &at, MOST, &body))
        return 0;
    start->size = at + body;
    start->balance = start->spent_count = start->spent_amount = 0;
    if (!number_at(bytes, size, &at, MOST, &start->tx_count) ||
        !number_at(bytes, size, &at, MOST, &start->unspent_count) ||
        !number_at(bytes, size, &at, UINT64_MAX, &start->received) ||
        (start->unspent_count > 0 &&
         !number_at(bytes, size, &at, UINT64_MAX, &start->balance)) ||
        (recent && !number_at(bytes, size, &at, MOST, &start->spent_count)) ||
        (start->spent_count > 0 &&
         !number_at(bytes, size, &at, UINT64_MAX, &start->spent_amount)))
        return 0;
    uint64_t history_blocks =
        (start->tx_count + HISTORY_BLOCK - 1) / HISTORY_BLOCK;
    start->unspent_at = at;
    start->spent_at = at + OUTPUT * start->unspent_count;
    start->directory_at = start->spent_at + OUTPUT * start->spent_count;
    start->history_at =
        start->directory_at +
        (history_blocks > 1 ? DIRECTORY_ENTRY * history_blocks : 0);
    return start->tx_count > 0 &&
           start->history_at + start->tx_count <= start->size;
}

int haskoin_indexer_lookup_address(const uint8_t *keys, size_t blocks,
                                   uint64_t end,
                                   haskoin_indexer_lookup_read read, int fd,
                                   int recent, const uint8_t *key,
                                   struct haskoin_indexer_lookup_start *start,
                                   uint8_t *record, size_t room,
                                   struct haskoin_indexer_cold_read *cold)
{
    enum { KEY = HASKOIN_INDEXER_LOOKUP_ADDRESS_KEY };
    uint8_t page[BLOCK];
    uint64_t offset, block;
    int placed = block_of(keys, blocks, end, key, KEY, &offset, &block);
    if (placed != 1)
        return placed == 0 ? ABSENT : UNDECIDED;
    /* A larger block is one record, whose start is in its first bytes */
    size_t size = block < BLOCK ? (size_t)block : BLOCK;
    int there = read_page(read, fd, page, size, offset, cold);
    if (there != 1)
        return there;
    const uint64_t sought = first_of(key);
    for (size_t at = 0; at < size;) {
        size_t next = at + KEY;
        uint64_t body;
        if (!number_at(page, size, &next, MOST, &body))
            return UNDECIDED;
        uint64_t first = first_of(page + at);
        int order = first != sought ? (first < sought ? -1 : 1)
                                    : memcmp(page + at + 8, key + 8, KEY - 8);
        if (order > 0)
            return ABSENT;
        if (order == 0) {
            if (!read_start(page + at, size - at, recent, start))
                return UNDECIDED;
            size_t held = size - at < room ? size - at : room;
            if (start->size < held)
                held = (size_t)start->size;
            start->place = offset + at;
            start->held = held;
            if (held > 0)
                memcpy(record, page + at, held);
            return FOUND;
        }
        if (body >= size - next)
            return ABSENT;
        at = next + (size_t)body;
    }
    return ABSENT;
}

int haskoin_indexer_lookup_ids(const uint8_t *keys, size_t blocks,
                               uint64_t end, haskoin_indexer_lookup_read read,
                               int fd, const uint8_t *key, uint32_t *numbers,
                               size_t room,
                               struct haskoin_indexer_cold_read *cold)
{
    enum {
        KEY = HASKOIN_INDEXER_LOOKUP_ID_KEY,
        RECORD = HASKOIN_INDEXER_LOOKUP_ID_RECORD
    };
    uint8_t page[BLOCK];
    uint64_t offset, size;
    int placed = block_of(keys, blocks, end, key, KEY, &offset, &size);
    if (placed != 1)
        return placed == 0 ? ABSENT : UNDECIDED;
    /* A larger block has more records of one key than any "room" */
    if (size > BLOCK || size % RECORD != 0)
        return UNDECIDED;
    int there = read_page(read, fd, page, (size_t)size, offset, cold);
    if (there != 1)
        return there;
    size_t records = (size_t)size / RECORD, found = 0;
    size_t rank =
        haskoin_indexer_lookup_rank(page, records, RECORD, key, KEY, 0);
    for (; rank < records && memcmp(page + rank * RECORD, key, KEY) == 0;
         rank++) {
        if (found == room)
            return UNDECIDED;
        numbers[found++] =
            (uint32_t)big_endian(page + rank * RECORD + KEY, 4);
    }
    return (int)found;
}
