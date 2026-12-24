/*
 * The rows of a page of an address: haskoin_indexer_rows.h says why and
 * how to use it.
 */

#include <stdlib.h>
#include <string.h>

#include "haskoin_indexer_files.h"
#include "haskoin_indexer_rows.h"

typedef struct haskoin_indexer_rows_row row;
typedef struct haskoin_indexer_rows_cursor cursor;

_Static_assert(sizeof(row) == 64, "the binding reads rows of 64 bytes");
_Static_assert(sizeof(cursor) == 32, "the binding makes cursors of 32 bytes");

/* The merge */

/* The order of the outputs as one number that rises: the transaction
 * number, falling, then the position. */
static inline uint64_t key_of(uint32_t tx, uint32_t position)
{
    return (uint64_t)~tx << 32 | position;
}

/* Puts the cursor at a place of the heap, whose first cursor has the
 * lowest key, at its place among those below it. */
static void sift(cursor *heap, size_t count, size_t at)
{
    cursor moved = heap[at];
    for (;;) {
        size_t child = 2 * at + 1;
        if (child >= count)
            break;
        if (child + 1 < count && heap[child + 1].key < heap[child].key)
            child++;
        if (heap[child].key >= moved.key)
            break;
        heap[at] = heap[child];
        at = child;
    }
    heap[at] = moved;
}

size_t haskoin_indexer_rows_merge(const uint32_t *txs,
                                  const uint32_t *positions,
                                  const uint64_t *amounts,
                                  const uint64_t *starts, size_t lists,
                                  size_t wanted, cursor *cursors,
                                  uint32_t *merged_txs,
                                  uint32_t *merged_positions,
                                  uint64_t *merged_amounts,
                                  uint32_t *merged_owners)
{
    size_t open = 0, done = 0;
    for (size_t list = 0; list < lists; list++) {
        uint64_t at = starts[list], end = starts[list + 1];
        if (at < end)
            cursors[open++] =
                (cursor){key_of(txs[at], positions[at]), at, end, list};
    }
    for (size_t at = open / 2; at-- > 0;)
        sift(cursors, open, at);
    while (open > 0) {
        cursor *first = &cursors[0];
        uint64_t at = first->at;
        if (done >= wanted && (done == 0 || txs[at] != merged_txs[done - 1]))
            break;
        merged_txs[done] = txs[at];
        merged_positions[done] = positions[at];
        merged_amounts[done] = amounts[at];
        merged_owners[done] = (uint32_t)first->owner;
        done++;
        if (++at < first->end) {
            first->at = at;
            first->key = key_of(txs[at], positions[at]);
        } else {
            *first = cursors[--open];
        }
        if (open > 1)
            sift(cursors, open, 0);
    }
    return done;
}

/* The rows */

/* A read takes in a number that is at most NEAR above or below those it
 * has, and spans WIDEST records at most, 32 kB. A call of the system for one
 * id, 0.32 us, takes as long as the copy of about CALL more records, so a
 * NEAR close to it is the best one: with 32 the pages took 3 to 5 % more
 * processor time. BUDGET is where a call of the kernel ends, in these
 * records: some 30 us. */
enum { NEAR = 128, WIDEST = 1024, CALL = 140, BUDGET = 64 * CALL };

/* The amount in satoshis, the index plus one and the mark of the tokens
 * (Haskoin.Indexer.Scan.OutputIndex and Haskoin.Indexer.Scan.Tokens) */
#define SATOSHIS ((uint64_t)0x7ffffffffffff)
#define INDEX_SHIFT 51
#define INDEX_BITS 2047
#define TOKENS_SHIFT 62

/* Transactions near each other, whose ids one read takes: those before the
 * rank "end", and the lowest and the highest of their numbers. */
struct run {
    size_t end;
    uint32_t low;
    uint32_t high;
};

/* The run that starts at a rank. */
static inline struct run run_at(const uint32_t *txs, size_t first, size_t count)
{
    struct run run = {first + 1, txs[first], txs[first]};
    for (; run.end < count; run.end++) {
        uint32_t tx = txs[run.end];
        uint32_t from = tx < run.low ? tx : run.low;
        uint32_t to = tx > run.high ? tx : run.high;
        if (run.low - from > NEAR || to - run.high > NEAR || to - from >= WIDEST)
            break;
        run.low = from;
        run.high = to;
    }
    return run;
}

static inline uint64_t run_bytes(const struct run *run)
{
    return ((uint64_t)(run->high - run->low) + 1) * FILES_ID;
}

_Static_assert(sizeof(struct haskoin_indexer_cold_read) <= sizeof(row),
               "the rows left have room for a cold read of each");

/* Notes the read of each run, in the memory of their rows, which are not
 * filled: minus their count. */
static int64_t note_runs(const struct haskoin_indexer_rows_chain *chain,
                         int ids, const uint32_t *txs, size_t count, row *rows)
{
    struct haskoin_indexer_cold_read *reads = (void *)rows;
    int64_t noted = 0;
    struct run run;
    for (size_t first = 0; first < count; first = run.end) {
        run = run_at(txs, first, count);
        if (run.high >= chain->txs)
            break;
        reads[noted++] = (struct haskoin_indexer_cold_read){
            ids, (uint64_t)run.low * FILES_ID, run_bytes(&run)};
    }
    return -noted;
}

/* Writes the ids of transactions into their rows, and gives how many it
 * wrote: the budget can end before them, but not before the first. When the
 * ids of the first are not in memory, it notes all the reads. */
static int64_t fill_ids(const struct haskoin_indexer_rows_chain *chain,
                       haskoin_indexer_lookup_read read, int ids,
                       const uint32_t *txs, size_t count, row *rows)
{
    uint8_t near[WIDEST * FILES_ID];
    size_t spent = 0;
    struct run run;
    for (size_t first = 0; first < count; first = run.end) {
        if (spent >= BUDGET)
            return (int64_t)first;
        run = run_at(txs, first, count);
        if (run.high >= chain->txs)
            return (int64_t)first;
        spent += CALL + (run.high - run.low);
        /* One transaction goes straight to its row */
        int one = run.low == run.high;
        uint8_t *to_ids = one ? rows[first].id : near;
        uint64_t size = run_bytes(&run), at = (uint64_t)run.low * FILES_ID;
        int64_t got = read(ids, to_ids, size, at);
        if (got != (int64_t)size) {
            struct haskoin_indexer_cold_read cold;
            return first == 0 && haskoin_indexer_cold_note(&cold, read, got, ids, at, size)
                       ? note_runs(chain, ids, txs, count, rows)
                       : (int64_t)first;
        }
        for (size_t i = first + (size_t)one; i < run.end; i++)
            memcpy(rows[i].id, to_ids + (size_t)(txs[i] - run.low) * FILES_ID,
                   FILES_ID);
    }
    return (int64_t)count;
}

/* The height of the block of a settled transaction */
static uint32_t block_of(const struct haskoin_indexer_rows_chain *chain,
                         uint32_t tx)
{
    uint32_t run = tx >> chain->run_bits;
    uint32_t low = chain->runs[run], high = chain->runs[run + 1] + 1;
    while (high - low > 1) {
        uint32_t middle = low + (high - low) / 2;
        if (chain->first_txs[middle] <= tx)
            low = middle;
        else
            high = middle;
    }
    return low;
}

int64_t
haskoin_indexer_rows_fill_txs(const struct haskoin_indexer_rows_chain *chain,
                              haskoin_indexer_lookup_read read, int ids,
                              const uint32_t *txs, size_t from, size_t count,
                              row *rows)
{
    txs += from;
    rows += from;
    int64_t filled = fill_ids(chain, read, ids, txs, count, rows);
    /* The block of the row before, which has many rows of a busy address:
     * its transactions are from "first" to before "end" */
    uint32_t height = 0, first = 0, end = 0;
    for (int64_t i = 0; i < filled; i++) {
        if (txs[i] < first || txs[i] >= end) {
            height = block_of(chain, txs[i]);
            first = chain->first_txs[height];
            end = height + 1 < chain->blocks ? chain->first_txs[height + 1]
                                             : chain->txs;
        }
        rows[i].amount = 0;
        rows[i].height = height;
        rows[i].position = txs[i] - first;
        rows[i].index = rows[i].owner = rows[i].tokens = 0;
        rows[i].tx = txs[i];
    }
    return filled;
}

int64_t haskoin_indexer_rows_fill_outputs(
    const struct haskoin_indexer_rows_chain *chain,
    haskoin_indexer_lookup_read read, int ids, const uint32_t *txs,
    const uint32_t *positions, const uint64_t *amounts,
    const uint32_t *owners, size_t from, size_t count, row *rows)
{
    int64_t filled = haskoin_indexer_rows_fill_txs(chain, read, ids, txs, from,
                                                   count, rows);
    for (size_t i = from; filled > 0 && i < from + (size_t)filled; i++) {
        struct files_block block =
            files_block_at(chain->entries + (size_t)rows[i].height * FILES_BLOCK);
        uint32_t next = (uint32_t)(amounts[i] >> INDEX_SHIFT) & INDEX_BITS;
        if (next == 0 || next - 1 > positions[i] ||
            positions[i] >= block.output_count)
            return (int64_t)(i - from);
        rows[i].amount = amounts[i] & SATOSHIS;
        rows[i].index = next - 1;
        rows[i].owner = owners[i];
        rows[i].tokens = chain->tokens & (uint32_t)(amounts[i] >> TOKENS_SHIFT);
    }
    return filled;
}

/* The order of the outputs of a transaction */

/* An index with its least significant byte as the most significant one */
static inline uint32_t swapped(uint32_t n)
{
    return n << 24 | (n & 0xff00) << 8 | (n >> 8 & 0xff00) | n >> 24;
}

static int by_index_bytes(const void *a, const void *b)
{
    uint32_t x = swapped(((const row *)a)->index);
    uint32_t y = swapped(((const row *)b)->index);
    return (x > y) - (x < y);
}

void haskoin_indexer_rows_order(row *rows, size_t count)
{
    for (size_t first = 0, end; first < count; first = end) {
        int ordered = 1;
        for (end = first + 1; end < count && rows[end].tx == rows[first].tx; end++)
            ordered &= swapped(rows[end - 1].index) <= swapped(rows[end].index);
        if (!ordered)
            qsort(rows + first, end - first, sizeof *rows, by_index_bytes);
    }
}

/* The JSON */

/* Copies a literal, and gives the place after it. */
#define PUT(out, literal) \
    ((uint8_t *)memcpy(out, literal, sizeof(literal) - 1) + sizeof(literal) - 1)

static const char pairs[] =
    "00010203040506070809101112131415161718192021222324"
    "25262728293031323334353637383940414243444546474849"
    "50515253545556575859606162636465666768697071727374"
    "75767778798081828384858687888990919293949596979899";

/* A number in decimal, two digits at a time from the last one. */
static inline uint8_t *put_number(uint8_t *out, uint64_t n)
{
    uint8_t digits[20];
    size_t at = sizeof digits;
    while (n >= 100) {
        at -= 2;
        memcpy(digits + at, pairs + 2 * (n % 100), 2);
        n /= 100;
    }
    if (n >= 10) {
        at -= 2;
        memcpy(digits + at, pairs + 2 * n, 2);
    } else {
        digits[--at] = (uint8_t)('0' + n);
    }
    memcpy(out, digits + at, sizeof digits - at);
    return out + (sizeof digits - at);
}

/* The 32 bytes of an id in hex, the last byte first, as ids are shown.
 * Four bytes at a time become 8 digits in one number of 64 bits, the first
 * digit in its least significant byte. */
static inline uint8_t *put_id(uint8_t *out, const uint8_t *id)
{
    for (int at = 28; at >= 0; at -= 4) {
        uint64_t x = (uint64_t)id[at + 3] | (uint64_t)id[at + 2] << 16 |
                     (uint64_t)id[at + 1] << 32 | (uint64_t)id[at] << 48;
        /* The high half of each byte first, each in a byte of its own */
        x = (x >> 4 & 0x000f000f000f000f) | (x & 0x000f000f000f000f) << 8;
        /* 39 more for a digit above 9: from '9' + 1 to 'a' */
        uint64_t letters = (x + 0x0606060606060606) >> 4 & 0x0101010101010101;
        x += 0x3030303030303030 + letters * 39;
#if defined(__BYTE_ORDER__) && __BYTE_ORDER__ == __ORDER_BIG_ENDIAN__
        x = __builtin_bswap64(x);
#endif
        memcpy(out, &x, 8);
        out += 8;
    }
    return out;
}

static inline uint8_t *put_bytes(uint8_t *out, const uint8_t *from, size_t size)
{
    memcpy(out, from, size);
    return out + size;
}

size_t haskoin_indexer_rows_txs(const row *rows, size_t count, uint8_t *out)
{
    uint8_t *at = out;
    for (size_t i = 0; i < count; i++) {
        at = PUT(at, ",{\"txid\":\"");
        at = put_id(at, rows[i].id);
        at = PUT(at, "\",\"block\":{\"height\":");
        at = put_number(at, rows[i].height);
        at = PUT(at, ",\"position\":");
        at = put_number(at, rows[i].position);
        at = PUT(at, "}}");
    }
    return (size_t)(at - out);
}

size_t haskoin_indexer_rows_unspent(const row *rows, size_t count,
                                    const uint8_t *texts,
                                    const uint32_t *starts,
                                    const uint8_t *tail, size_t tail_size,
                                    uint8_t *out)
{
    uint8_t *at = out;
    for (size_t i = 0; i < count; i++) {
        const uint32_t *pieces = starts + 2 * (size_t)rows[i].owner;
        *at++ = ',';
        at = put_bytes(at, texts + pieces[0], pieces[1] - pieces[0]);
        at = put_number(at, rows[i].height);
        at = PUT(at, ",\"position\":");
        at = put_number(at, rows[i].position);
        at = PUT(at, "},\"txid\":\"");
        at = put_id(at, rows[i].id);
        at = PUT(at, "\",\"index\":");
        at = put_number(at, rows[i].index);
        at = put_bytes(at, texts + pieces[1], pieces[2] - pieces[1]);
        at = put_number(at, rows[i].amount);
        at = put_bytes(at, tail, tail_size);
    }
    return (size_t)(at - out);
}
