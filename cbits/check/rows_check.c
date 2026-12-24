/*
 * A check of the row kernel, for run.sh, which compiles it with the address
 * and undefined-behaviour sanitizers. It merges lists of outputs of every
 * small shape and compares them with a sort of all the outputs, orders the
 * outputs of transactions, and writes rows of numbers of every length and
 * compares them with printf. It fills rows from a chain made here, and
 * compares them with a walk over its blocks: numbers near each other and
 * far apart, and a row that the kernel must leave at every kind of place.
 *
 * Every array is an allocation of its exact size, so that an access outside
 * one is caught; the buffer of the JSON has the room that the header says.
 *
 * Prints what failed and exits with 1, or exits with 0.
 */

#include <inttypes.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "haskoin_indexer_rows.h"

typedef struct haskoin_indexer_rows_row row;

static int failures = 0;

static void fail(const char *what, size_t a, size_t b)
{
    if (failures++ < 20)
        printf("FAIL %s: %zu, %zu\n", what, a, b);
}

/* splitmix64: a fixed sequence of numbers that look random */
static uint64_t seed = 0x13198a2e03707344u;

static uint64_t next_random(void)
{
    uint64_t z = (seed += 0x9e3779b97f4a7c15u);
    z = (z ^ (z >> 30)) * 0xbf58476d1ce4e5b9u;
    z = (z ^ (z >> 27)) * 0x94d049bb133111ebu;
    return z ^ (z >> 31);
}

/* An allocation of exactly "size" bytes, to be freed with free(). */
static void *exact(size_t size)
{
    void *memory = malloc(size + (size == 0));
    if (memory == NULL) {
        printf("no memory\n");
        exit(1);
    }
    return memory;
}

/* An output, as the check sorts them: newest first, then by position. The
 * amount tells the outputs apart. */
struct output {
    uint32_t tx, position;
    uint64_t amount;
    uint32_t owner;
};

static int newest_first(const void *a, const void *b)
{
    const struct output *x = a, *y = b;
    if (x->tx != y->tx)
        return x->tx > y->tx ? -1 : 1;
    return (x->position > y->position) - (x->position < y->position);
}

/* Merges "lists" lists of up to "longest" outputs, of transactions below
 * "range", up to "wanted" outputs. */
static void check_merge(size_t lists, size_t longest, uint32_t range,
                        size_t wanted)
{
    uint64_t *starts = exact((lists + 1) * sizeof *starts);
    size_t count = 0;
    for (size_t l = 0; l < lists; l++) {
        starts[l] = count;
        count += next_random() % (longest + 1);
    }
    starts[lists] = count;
    struct output *all = exact(count * sizeof *all);
    uint32_t *txs = exact(count * 4), *positions = exact(count * 4);
    uint64_t *amounts = exact(count * 8);
    for (size_t l = 0; l < lists; l++) {
        for (size_t i = starts[l]; i < starts[l + 1]; i++)
            /* The rank in the position, so that no two are the same */
            all[i] = (struct output){(uint32_t)(next_random() % range) + (range == 1 ? UINT32_MAX : 0),
                                     (uint32_t)(i * 7 % 1000003), i, (uint32_t)l};
        qsort(all + starts[l], starts[l + 1] - starts[l], sizeof *all, newest_first);
    }
    for (size_t i = 0; i < count; i++) {
        txs[i] = all[i].tx;
        positions[i] = all[i].position;
        amounts[i] = all[i].amount;
    }
    struct haskoin_indexer_rows_cursor *cursors = exact(lists * sizeof *cursors);
    uint32_t *to_txs = exact(count * 4), *to_positions = exact(count * 4), *owners = exact(count * 4);
    uint64_t *to_amounts = exact(count * 8);
    size_t done = haskoin_indexer_rows_merge(txs, positions, amounts, starts, lists, wanted, cursors, to_txs,
                                             to_positions, to_amounts, owners);
    qsort(all, count, sizeof *all, newest_first);
    size_t expected = wanted < count ? wanted : count;
    while (expected > 0 && expected < count && all[expected].tx == all[expected - 1].tx)
        expected++;
    if (done != expected)
        fail("merged count", done, expected);
    for (size_t i = 0; i < done && i < expected; i++)
        if (to_txs[i] != all[i].tx || to_positions[i] != all[i].position || to_amounts[i] != all[i].amount ||
            owners[i] != all[i].owner) {
            fail("merged output", lists, i);
            break;
        }
    free(starts), free(all), free(txs), free(positions), free(amounts), free(cursors);
    free(to_txs), free(to_positions), free(owners), free(to_amounts);
}

/* The bytes of an index, least significant first, as a string compares */
static int by_bytes(uint32_t x, uint32_t y)
{
    for (int i = 0; i < 4; i++) {
        uint8_t a = (uint8_t)(x >> 8 * i), b = (uint8_t)(y >> 8 * i);
        if (a != b)
            return a < b ? -1 : 1;
    }
    return 0;
}

/* Orders "count" outputs, some of each transaction, with rising indexes
 * from "first". */
static void check_order(size_t count, uint32_t first)
{
    row *rows = exact(count * sizeof *rows);
    uint32_t tx = 1000, index = first;
    uint64_t sum = 0, ordered = 0;
    for (size_t i = 0; i < count; i++) {
        if (next_random() % 8 == 0)
            tx--, index = first;
        rows[i] = (row){.tx = tx, .index = index, .amount = (uint64_t)tx << 32 | index};
        sum += rows[i].amount;
        index += 1 + (uint32_t)(next_random() % 200);
    }
    haskoin_indexer_rows_order(rows, count);
    for (size_t i = 0; i < count; i++) {
        ordered += rows[i].amount;
        if (rows[i].amount != ((uint64_t)rows[i].tx << 32 | rows[i].index))
            fail("a row was torn", count, i);
        if (i > 0 && (rows[i - 1].tx < rows[i].tx ||
                      (rows[i - 1].tx == rows[i].tx && by_bytes(rows[i - 1].index, rows[i].index) > 0)))
            fail("order", count, i);
    }
    if (sum != ordered)
        fail("the rows of an order", count, first);
    free(rows);
}

/* A number of up to so many bits */
static uint64_t number(unsigned bits)
{
    uint64_t n = next_random() >> (64 - bits);
    return n >> next_random() % bits;
}

static void check_json(size_t count, int largest)
{
    row *rows = exact(count * sizeof *rows);
    for (size_t i = 0; i < count; i++) {
        for (int b = 0; b < 32; b++)
            rows[i].id[b] = (uint8_t)next_random();
        rows[i].amount = largest ? UINT64_MAX : number(64);
        rows[i].height = largest ? UINT32_MAX : (uint32_t)number(32);
        rows[i].position = largest ? UINT32_MAX : (uint32_t)number(32);
        rows[i].index = largest ? UINT32_MAX : (uint32_t)number(32);
        rows[i].owner = (uint32_t)(next_random() % 3);
        rows[i].tx = rows[i].tokens = 0;
    }
    /* Three addresses, the second one with two empty pieces */
    static const char pieces[] = "head:mid;::h;m";
    static const uint32_t from[] = {0, 5, 9, 9, 9, 12, 14};
    static const char tail[] = "}tail";
    uint8_t *texts = exact(14);
    memcpy(texts, pieces, 14);
    uint32_t *starts = exact(sizeof from);
    memcpy(starts, from, sizeof from);
    uint8_t *end = exact(5);
    memcpy(end, tail, 5);
    size_t room_txs = count * HASKOIN_INDEXER_ROWS_TX_BOUND;
    size_t room_unspent = count * (HASKOIN_INDEXER_ROWS_UNSPENT_BOUND + 9 + 5);
    uint8_t *txs = exact(room_txs), *unspent = exact(room_unspent);
    char *expected = exact(count * 400 + 1);
    size_t size = 0;
    for (size_t i = 0; i < count; i++) {
        size += (size_t)sprintf(expected + size, ",{\"txid\":\"");
        for (int b = 31; b >= 0; b--)
            size += (size_t)sprintf(expected + size, "%02x", rows[i].id[b]);
        size += (size_t)sprintf(expected + size, "\",\"block\":{\"height\":%" PRIu32 ",\"position\":%" PRIu32 "}}",
                                rows[i].height, rows[i].position);
    }
    if (haskoin_indexer_rows_txs(rows, count, txs) != size || memcmp(txs, expected, size) != 0)
        fail("the JSON of transactions", count, (size_t)largest);
    size = 0;
    for (size_t i = 0; i < count; i++) {
        const uint32_t *at = from + 2 * rows[i].owner;
        size += (size_t)sprintf(expected + size, ",%.*s%" PRIu32 ",\"position\":%" PRIu32 "},\"txid\":\"",
                                (int)(at[1] - at[0]), pieces + at[0], rows[i].height, rows[i].position);
        for (int b = 31; b >= 0; b--)
            size += (size_t)sprintf(expected + size, "%02x", rows[i].id[b]);
        size += (size_t)sprintf(expected + size, "\",\"index\":%" PRIu32 "%.*s%" PRIu64 "%s", rows[i].index,
                                (int)(at[2] - at[1]), pieces + at[1], rows[i].amount, tail);
    }
    if (haskoin_indexer_rows_unspent(rows, count, texts, starts, end, 5, unspent) != size ||
        memcmp(unspent, expected, size) != 0)
        fail("the JSON of unspent outputs", count, (size_t)largest);
    free(rows), free(texts), free(starts), free(end), free(txs), free(unspent), free(expected);
}

/* The table of ids of the chain below: the id of a transaction is its
 * number, in each 4 bytes. It ends after "ids_size" bytes. */
static uint64_t ids_size;

static int64_t read_ids(int fd, void *buffer, size_t size, uint64_t at)
{
    if (fd != 7)
        fail("the descriptor", (size_t)fd, 7);
    size_t got = at > ids_size ? 0 : size < ids_size - at ? size : (size_t)(ids_size - at);
    for (size_t i = 0; i + 4 <= got; i += 4) {
        uint32_t tx = (uint32_t)((at + i) / 32);
        memcpy((uint8_t *)buffer + i, &tx, 4);
    }
    return (int64_t)got;
}

static int64_t read_nothing(int fd, void *buffer, size_t size, uint64_t at)
{
    (void)fd, (void)buffer, (void)size, (void)at;
    return -1;
}

/* A chain of "blocks" blocks of up to "largest" transactions, with as many
 * outputs as three times its transactions in each block, and pages of its
 * transactions. */
static void check_fill(uint32_t blocks, uint32_t largest)
{
    uint32_t *first_txs = exact(blocks * 4), *height_of = exact((size_t)blocks * largest * 4);
    uint32_t *runs = exact(((size_t)blocks + 1) * 4), txs = 0, bits = 0;
    uint8_t *entries = exact((size_t)blocks * 180);
    memset(entries, 0xff, (size_t)blocks * 180);
    for (uint32_t height = 0; height < blocks; height++) {
        uint32_t held = 1 + (uint32_t)(next_random() % largest);
        first_txs[height] = txs;
        for (int b = 0; b < 4; b++)
            entries[180 * (size_t)height + 112 + (size_t)b] = (uint8_t)(3 * held >> 8 * b);
        for (uint32_t i = 0; i < held; i++)
            height_of[txs++] = height;
    }
    while ((txs - 1) >> bits >= blocks)
        bits++;
    size_t run_count = ((txs - 1) >> bits) + 1;
    for (size_t run = 0; run < run_count; run++)
        runs[run] = height_of[run << bits];
    runs[run_count] = blocks - 1;
    runs = realloc(runs, (run_count + 1) * 4);
    struct haskoin_indexer_rows_chain chain = {first_txs, runs, entries, blocks, bits, txs, 1};
    for (size_t round = 0; round < 60; round++) {
        size_t from = next_random() % 5, count = next_random() % 150, all = from + count;
        uint32_t step = round % 3 == 0 ? 2 : round % 3 == 1 ? 100 : txs;
        uint32_t *page = exact(all * 4), *positions = exact(all * 4), *owners = exact(all * 4);
        uint64_t *amounts = exact(all * 8);
        row *rows = exact(all * sizeof *rows);
        uint32_t tx = txs - 1;
        for (size_t i = 0; i < all; i++) {
            page[i] = tx;
            uint32_t outputs = 3 * ((height_of[tx] + 1 < blocks ? first_txs[height_of[tx] + 1] : txs) - first_txs[height_of[tx]]);
            positions[i] = (uint32_t)(next_random() % outputs);
            uint32_t index = (uint32_t)(next_random() % ((positions[i] < 2046 ? positions[i] : 2046) + 1));
            amounts[i] = number(51) | (uint64_t)(index + 1) << 51 | next_random() % 2 << 62;
            owners[i] = (uint32_t)i * 3;
            tx = (uint32_t)((tx + txs - next_random() % step) % txs);
        }
        /* A row to leave, if any: past the chain, past the end of the file,
         * with no index, with an index above its position, or with a
         * position past its block. The last three only for outputs. */
        size_t left = count, wrong = next_random() % 7;
        ids_size = (uint64_t)txs * 32;
        if (count > 0 && wrong < 5) {
            left = next_random() % count;
            size_t at = from + left;
            if (wrong == 0)
                page[at] = next_random() % 2 ? txs : UINT32_MAX;
            else if (wrong == 1)
                ids_size = (uint64_t)page[at] * 32 + next_random() % 32;
            else if (wrong == 2)
                amounts[at] &= ~((uint64_t)2047 << 51);
            else if (wrong == 3)
                positions[at] = 0, amounts[at] |= (uint64_t)2 << 51;
            else
                positions[at] = UINT32_MAX;
        }
        for (int outputs = 0; outputs < 2; outputs++) {
            size_t filled = 0;
            int64_t more = count > 0;
            while (more > 0) {
                more = outputs ? haskoin_indexer_rows_fill_outputs(&chain, read_ids, 7, page, positions, amounts, owners,
                                                                   from + filled, count - filled, rows)
                               : haskoin_indexer_rows_fill_txs(&chain, read_ids, 7, page, from + filled, count - filled, rows);
                if (more < 0)
                    fail("a cold read of a file in memory", count, from);
                filled += more > 0 ? (size_t)more : 0;
                more = filled < count ? more : 0;
            }
            /* A read that takes in the row to leave leaves those before it
             * too, and a file cut short has other numbers past its end */
            if (outputs && wrong >= 2 && wrong < 5 ? filled != left : wrong >= 2 ? filled != count : count > 0 && filled > left)
                fail("the count of rows", filled, left);
            for (size_t i = from; i < from + filled; i++) {
                uint32_t height = height_of[page[i]], id[8];
                memcpy(id, rows[i].id, 32);
                for (int b = 0; b < 8; b++)
                    if (id[b] != page[i])
                        fail("an id", count, i);
                if (rows[i].tx != page[i] || rows[i].height != height || rows[i].position != page[i] - first_txs[height])
                    fail("the place of a row", count, i);
                uint32_t next = (uint32_t)(amounts[i] >> 51) & 2047;
                if (outputs ? rows[i].amount != (amounts[i] & 0x7ffffffffffff) || rows[i].index != next - 1 ||
                                  rows[i].owner != i * 3 || rows[i].tokens != (amounts[i] >> 62)
                            : rows[i].amount != 0 || rows[i].index != 0 || rows[i].owner != 0 || rows[i].tokens != 0)
                    fail("the output of a row", count, i);
            }
        }
        /* Nothing in memory: the reads take in each id up to a number past
         * the chain */
        int64_t cold = -haskoin_indexer_rows_fill_txs(&chain, read_nothing, 7, page, from, count, rows);
        const struct haskoin_indexer_cold_read *reads = (const void *)(rows + from);
        int64_t at = 0;
        for (size_t i = from; i < from + count && at < cold; i++) {
            uint64_t id = (uint64_t)page[i] * 32;
            while (at < cold && (id < reads[at].at || id + 32 > reads[at].at + reads[at].size))
                at++;
            if (at == cold && page[i] < txs && wrong != 0)
                fail("an id that no cold read takes in", count, i);
        }
        if (cold < 0 || (cold == 0 && count > 0 && wrong != 0))
            fail("rows with no id in memory", count, (size_t)-cold);
        free(page), free(positions), free(owners), free(amounts), free(rows);
    }
    free(first_txs), free(height_of), free(runs), free(entries);
}

int main(void)
{
    for (uint32_t blocks = 1; blocks < 300; blocks += 1 + blocks / 2)
        for (uint32_t largest = 1; largest <= 3000; largest *= 7)
            check_fill(blocks, largest);
    for (size_t lists = 0; lists <= 12; lists++)
        for (size_t longest = 0; longest <= 20; longest += 4)
            for (uint32_t range = 1; range <= 1000; range *= 10)
                for (size_t wanted = 0; wanted <= 60; wanted += 1 + wanted / 3)
                    check_merge(lists, longest, range, wanted);
    check_merge(100, 50, 100000, SIZE_MAX);
    for (size_t count = 0; count < 200; count += 1 + count / 8)
        for (uint32_t first = 0; first < 400; first += 199)
            check_order(count, first);
    check_order(100, UINT32_MAX - 1000000);
    for (size_t count = 0; count < 100; count++)
        check_json(count, 0);
    check_json(1, 1);
    check_json(7, 1);
    printf("rows: %d failures\n", failures);
    return failures > 0;
}
