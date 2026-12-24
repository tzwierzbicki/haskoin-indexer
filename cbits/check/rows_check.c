/*
 * A check of the row kernel, for run.sh, which compiles it with the address
 * and undefined-behaviour sanitizers. It merges lists of outputs of every
 * small shape and compares them with a sort of all the outputs, orders the
 * outputs of transactions, and writes rows of numbers of every length and
 * compares them with printf.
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

int main(void)
{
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
