/*
 * A check of the fetch of a transaction, for run.sh, which compiles it with
 * the address and undefined-behaviour sanitizers. It makes the files of a
 * small index and of its node, in memory, and fetches each transaction:
 *
 *   - whole files: every transaction is found, its raw bytes are those of
 *     its block, and its JSON fits in the room that is asked for;
 *   - an id that no file has: absent;
 *   - each read in turn from a page that is not in memory: cold, with that
 *     read noted;
 *   - nothing in memory, but for what the calls before noted: 6 calls or
 *     fewer find the transaction;
 *   - a byte changed in any file or table: any answer, and no access
 *     outside the memory. The id proves the bytes of a transaction with no
 *     witness, and the CRC its undo entry: such a raw transaction is right
 *     or undecided, and so is its JSON when the change is in the files of
 *     the node.
 *
 * That the text is right is the matter of the Haskell tests. Every file,
 * table and buffer is an allocation of its exact size, so that an access
 * outside one is caught.
 *
 * Prints what failed and exits with 1, or exits with 0.
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "haskoin_indexer_crc32c.h"
#include "haskoin_indexer_fetch.h"

#define BLOCKS 5
#define GROUP 4
#define DAMAGES 60000

/* The files, by their descriptor */
enum { BASE, RECENT, TXS, IDS, SPENDERS, GROUPS, BLOCK_FILE, UNDO_FILE, FILES };

/* The tables in memory, after them */
enum { BASE_KEYS = FILES, RECENT_KEYS, TABLE, ALL };

/* The count of the transactions of each block, whose base file of ids has
 * the first three blocks */
static const uint32_t counts[BLOCKS] = {1, 14, 6, 1, 9};
#define BASE_TXS 21
#define ALL_TXS 31

struct bytes {
    uint8_t *data;
    size_t size;
};

static struct bytes files[ALL];
static uint8_t ids[ALL_TXS][32];
static struct bytes raws[ALL_TXS];
static struct haskoin_indexer_fetch_index opened;
static int failures = 0;

/* The rank of the read that finds its page not in memory, or -1 */
static int cold = -1;
/* Whether only the bytes of these reads are in memory */
static int all_cold = 0;
static struct haskoin_indexer_cold_read there[256];
static size_t there_count = 0;
/* What the last fetch gave, and how many cold reads it noted */
static struct haskoin_indexer_fetch_place last_place;
static uint64_t noted;
static int reads = 0;

static void fail(const char *what, unsigned which)
{
    if (failures++ < 20)
        printf("FAIL %s: %u\n", what, which);
}

static uint32_t state = 2463534242u;
static uint32_t below(uint32_t bound)
{
    state ^= state << 13;
    state ^= state >> 17;
    state ^= state << 5;
    return state % bound;
}

static void *exact(size_t size)
{
    void *memory = malloc(size + (size == 0));
    if (memory == NULL)
        abort();
    return memory;
}

static void add(struct bytes *b, const void *bytes, size_t size)
{
    b->data = realloc(b->data, b->size + size + (b->size + size == 0));
    if (b->data == NULL)
        abort();
    memcpy(b->data + b->size, bytes, size);
    b->size += size;
}

static void add_little(struct bytes *b, uint64_t number, unsigned width)
{
    uint8_t bytes[8];
    for (unsigned i = 0; i < width; i++)
        bytes[i] = (uint8_t)(number >> (8 * i));
    add(b, bytes, width);
}

static void add_big(struct bytes *b, uint64_t number, unsigned width)
{
    for (; width > 0; width--)
        add_little(b, number >> (8 * (width - 1)) & 0xff, 1);
}

static void add_random(struct bytes *b, size_t count)
{
    while (count-- > 0)
        add_little(b, below(256), 1);
}

static int64_t read_file(int fd, void *buffer, size_t size, uint64_t at)
{
    if (reads++ == cold)
        return -1;
    int found = !all_cold;
    for (size_t i = 0; i < there_count && !found; i++)
        found = there[i].file == fd && there[i].at <= at && at + size <= there[i].at + there[i].size;
    if (!found)
        return -1;
    if (fd < 0 || fd >= FILES) {
        fail("a file that is not open", (unsigned)fd);
        return -1;
    }
    if (at > files[fd].size)
        return 0;
    size_t left = files[fd].size - (size_t)at, got = size < left ? size : left;
    memcpy(buffer, files[fd].data + at, got);
    return (int64_t)got;
}

/* ---- The files ---- */

static uint32_t inputs_of(uint32_t number) { return 1 + number % 3; }
static uint32_t outputs_of(uint32_t number) { return 1 + number % 5; }
static int has_witness(uint32_t number) { return number % 2 == 1; }

static void make_tx(struct bytes *b, uint32_t number)
{
    int witness = has_witness(number);
    add_little(b, 2, 4);
    if (witness)
        add_little(b, 0x100, 2);
    add_little(b, inputs_of(number), 1);
    for (uint32_t i = 0; i < inputs_of(number); i++) {
        add_random(b, 36);
        add_little(b, 3, 1);
        add_random(b, 3 + 4);
    }
    add_little(b, outputs_of(number), 1);
    for (uint32_t i = 0; i < outputs_of(number); i++) {
        add_little(b, 1000 + i, 8);
        add_little(b, 0x140016, 3); /* 22 bytes: OP_0, 20 bytes */
        add_random(b, 20);
    }
    for (uint32_t i = 0; witness && i < inputs_of(number); i++) {
        add_little(b, 0x0501, 2); /* an item of 5 bytes */
        add_random(b, 5);
    }
    add_little(b, number, 4);
}

static void make_entry(struct bytes *b, uint32_t number)
{
    add_little(b, inputs_of(number), 1);
    for (uint32_t i = 0; i < inputs_of(number); i++) {
        /* height 5, a zero, an amount, the hash of a key */
        add_little(b, 0x0022000a, 4);
        add_random(b, 20);
    }
}

static int by_key(const void *a, const void *b)
{
    return memcmp(a, b, 12);
}

/* A sorted file of the ids of transactions, and its table: one block. */
static void make_ids(int file, int keys, uint32_t from, uint32_t to)
{
    for (uint32_t i = from; i < to; i++) {
        add(&files[file], ids[i], 8);
        add_big(&files[file], i, 4);
    }
    qsort(files[file].data, to - from, 12, by_key);
    add(&files[keys], files[file].data, 8);
    add_big(&files[keys], 0, 6);
}

static void mask(struct bytes *b)
{
    haskoin_indexer_scan_unmask(b->data, b->size, opened.key, 0);
}

static uint32_t first_txs[BLOCKS], runs[ALL_TXS + 1], first_groups[BLOCKS + 1];

static void make(void)
{
    uint32_t number = 0, groups = 0;
    uint64_t outputs = 0;
    for (uint32_t height = 0; height < BLOCKS; height++) {
        struct bytes block = {0}, undo = {0};
        uint32_t position_of_output = 0, first = number;
        add_random(&block, 81);
        add_little(&undo, counts[height] - 1, 1);
        size_t group_start = 0;
        first_txs[height] = first;
        first_groups[height] = groups;
        for (uint32_t i = 0; i < counts[height]; i++, number++) {
            struct haskoin_indexer_scan_tx tx;
            uint32_t stopped;
            make_tx(&raws[number], number);
            if (haskoin_indexer_scan_tx(raws[number].data, (uint32_t)raws[number].size, &tx, &stopped) != 0)
                abort();
            memcpy(ids[number], tx.id, 32);
            runs[number] = height;
            add_little(&files[TXS], block.size, 4);
            add_little(&files[TXS], position_of_output, 4);
            add(&files[IDS], tx.id, 32);
            add(&block, raws[number].data, raws[number].size);
            position_of_output += outputs_of(number);
            if (i == 0)
                continue;
            if ((i - 1) % GROUP == 0)
                group_start = undo.size;
            make_entry(&undo, number);
            if (i % GROUP == 0 || i + 1 == counts[height]) {
                add_little(&files[GROUPS], group_start, 4);
                add_little(&files[GROUPS], haskoin_indexer_crc32c(undo.data + group_start, undo.size - group_start), 4);
                groups++;
            }
        }
        struct bytes *table = &files[TABLE];
        add_random(table, 80);
        add_little(table, height, 4);
        add_little(table, files[BLOCK_FILE].size, 4);
        add_little(table, block.size, 4);
        add_little(table, height, 4);
        add_little(table, files[UNDO_FILE].size, 4);
        add_little(table, undo.size, 4);
        add_little(table, first, 4);
        add_little(table, counts[height], 4);
        add_little(table, position_of_output, 4);
        add_little(table, 0, 4);
        add_little(table, outputs, 8);
        add_random(table, 52);
        outputs += position_of_output;
        add(&files[BLOCK_FILE], block.data, block.size);
        add(&files[UNDO_FILE], undo.data, undo.size);
        free(block.data);
        free(undo.data);
    }
    runs[ALL_TXS] = BLOCKS - 1;
    first_groups[BLOCKS] = groups;
    for (uint64_t i = 0; i < outputs; i++) {
        /* Every third is not spent, and one has a number that no settled
         * transaction has */
        add_little(&files[SPENDERS], i % 3 == 0 ? UINT32_MAX : i == 7 ? ALL_TXS : below(ALL_TXS), 4);
        add_little(&files[SPENDERS], below(3), 2);
    }
    make_ids(BASE, BASE_KEYS, 0, BASE_TXS);
    make_ids(RECENT, RECENT_KEYS, BASE_TXS, ALL_TXS);
    mask(&files[BLOCK_FILE]);
    mask(&files[UNDO_FILE]);

    opened.ids[0] = (struct haskoin_indexer_fetch_ids){files[BASE_KEYS].data, 1, files[BASE].size, BASE};
    opened.ids[1] = (struct haskoin_indexer_fetch_ids){files[RECENT_KEYS].data, 1, files[RECENT].size, RECENT};
    opened.blocks = files[TABLE].data;
    opened.first_txs = first_txs;
    opened.runs = runs;
    opened.first_groups = first_groups;
    opened.block_count = BLOCKS;
    opened.run_count = ALL_TXS + 1;
    opened.run_bits = 0;
    opened.tx_count = ALL_TXS;
    opened.output_count = outputs;
    opened.group_count = groups;
    opened.group_size = GROUP;
    opened.txs = TXS;
    opened.tx_ids = IDS;
    opened.spenders = SPENDERS;
    opened.undo_groups = GROUPS;
    opened.read = read_file;
    opened.rules = (struct haskoin_indexer_json_rules){HASKOIN_INDEXER_SCAN_WITNESS, 0, 5, 2, "bc"};
}

/* ---- The fetches ---- */

/* The raw bytes of a transaction: what the call answers. */
static int raw_of(uint32_t number, const uint8_t *id)
{
    const struct bytes *right = &raws[number];
    struct haskoin_indexer_fetch_place place;
    int status = haskoin_indexer_fetch_place(&opened, id, &place);
    if (status != HASKOIN_INDEXER_FETCH_DONE)
        return status;
    if (place.size > 100000)
        return HASKOIN_INDEXER_FETCH_UNDECIDED;
    uint8_t *out = exact(place.size);
    status = haskoin_indexer_fetch_raw(&opened, id, &place, BLOCK_FILE, out);
    if (status == HASKOIN_INDEXER_FETCH_DONE &&
        !has_witness(number) && (place.size != right->size || memcmp(out, right->data, right->size) != 0))
        fail("raw bytes", number);
    free(out);
    return status;
}

/* The JSON of a transaction, in the room that is asked for, to be freed
 * with free(). */
static int json_at(const uint8_t *id, struct bytes *json, struct haskoin_indexer_fetch_place *place)
{
    int status = haskoin_indexer_fetch_place(&opened, id, place);
    json->data = NULL;
    json->size = 0;
    if (status != HASKOIN_INDEXER_FETCH_DONE)
        return status;
    uint8_t none;
    place->used = 0;
    status = haskoin_indexer_fetch_json(&opened, id, place, BLOCK_FILE, UNDO_FILE, &none, 0);
    if (status != HASKOIN_INDEXER_FETCH_FULL)
        return status == HASKOIN_INDEXER_FETCH_DONE ? 99 : status;
    size_t room = place->needed;
    json->data = exact(room);
    /* From the sixth byte of a buffer that has five more */
    uint8_t *out = exact(room + 5);
    place->used = 5;
    status = haskoin_indexer_fetch_json(&opened, id, place, BLOCK_FILE, UNDO_FILE, out, room + 5);
    if (status == HASKOIN_INDEXER_FETCH_DONE) {
        json->size = place->used - 5;
        memcpy(json->data, out + 5, json->size);
    }
    free(out);
    return status;
}

static int json_of(const uint8_t *id, struct bytes *json)
{
    int status = json_at(id, json, &last_place);
    noted = last_place.cold_count;
    return status;
}

/* A transaction with nothing in memory at first: after each call, the bytes
 * that it noted are there. */
static void by_rounds(unsigned which, const struct bytes *right)
{
    int status = HASKOIN_INDEXER_FETCH_COLD, calls = 0;
    struct bytes json = {0};
    all_cold = 1;
    there_count = 0;
    for (; status == HASKOIN_INDEXER_FETCH_COLD && calls < 20; calls++) {
        free(json.data);
        status = json_of(ids[which], &json);
        for (uint64_t i = 0; status == HASKOIN_INDEXER_FETCH_COLD && i < noted; i++)
            there[there_count++] = last_place.cold[i];
    }
    all_cold = 0;
    if (status != HASKOIN_INDEXER_FETCH_DONE || calls > 6 ||
        json.size != right->size || memcmp(json.data, right->data, json.size) != 0)
        fail("a transaction read by rounds", which);
    free(json.data);
}

int main(void)
{
    struct bytes right[ALL_TXS];
    for (int i = 0; i < 8; i++)
        opened.key[i] = (uint8_t)below(256);
    make();

    for (unsigned i = 0; i < ALL_TXS; i++) {
        if (raw_of(i, ids[i]) != HASKOIN_INDEXER_FETCH_DONE)
            fail("a raw transaction that is not found", i);
        reads = 0;
        if (json_of(ids[i], &right[i]) != HASKOIN_INDEXER_FETCH_DONE)
            fail("a transaction that is not written", i);
        int all = reads;
        for (cold = 0; cold < all; cold++) {
            struct bytes json;
            reads = 0;
            if (json_of(ids[i], &json) != HASKOIN_INDEXER_FETCH_COLD || noted != 1)
                fail("a page that is not in memory", i);
            free(json.data);
        }
        cold = -1;
        by_rounds(i, &right[i]);
        uint8_t other[32];
        memcpy(other, ids[i], 32);
        other[7] ^= 1;
        if (raw_of(i, other) != HASKOIN_INDEXER_FETCH_ABSENT)
            fail("an id that no transaction has", i);
        memcpy(other, ids[i], 32);
        other[31] ^= 1;
        if (raw_of(i, other) != HASKOIN_INDEXER_FETCH_UNDECIDED)
            fail("an id that starts as another", i);
    }

    for (unsigned t = 0; t < DAMAGES; t++) {
        unsigned which = t % ALL, tx = below(ALL_TXS);
        size_t at = below((uint32_t)files[which].size);
        uint8_t old = files[which].data[at];
        /* All bits: a number near the largest of its field too */
        files[which].data[at] = below(3) == 0 ? 0xff : (uint8_t)below(256);
        raw_of(tx, ids[tx]);
        struct bytes json;
        if (json_of(ids[tx], &json) == HASKOIN_INDEXER_FETCH_DONE &&
            !has_witness(tx) && (which == BLOCK_FILE || which == UNDO_FILE) &&
            (json.size != right[tx].size || memcmp(json.data, right[tx].data, json.size) != 0))
            fail("a damaged file of the node", t);
        free(json.data);
        files[which].data[at] = old;
    }

    for (unsigned i = 0; i < ALL_TXS; i++) {
        free(right[i].data);
        free(raws[i].data);
    }
    for (unsigned i = 0; i < ALL; i++)
        free(files[i].data);
    printf("%d failures\n", failures);
    return failures > 0;
}
