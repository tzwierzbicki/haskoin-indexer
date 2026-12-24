/*
 * A check of the writer of the JSON of transactions, for run.sh, which
 * compiles it with the address and undefined-behaviour sanitizers. It
 * makes runs of transactions with every kind of script, of witness and of
 * spent output, has them written, then damages their bytes, their undo
 * data and their records, and has them written again.
 *
 * What it proves is that the writer reads and writes nothing outside its
 * buffers, whatever the bytes, and that the room it asks for is enough:
 * every array is an allocation of its exact size, and the buffer of a
 * transaction has the bytes that the writer said it needs, not one more.
 * That the text is right is the matter of the Haskell tests, which
 * compare it with the encoder on the transactions of two nodes. Here the
 * text of a whole run must have its brackets and its quotes in pairs.
 *
 * Prints what failed and exits with 1, or exits with 0.
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "haskoin_indexer_json.h"

/* How many runs are made, and how many times each is damaged. */
#define RUNS 400
#define DAMAGES 60

/* The transactions of a run. */
#define COUNT 3

/* More than any run that is made here takes. */
#define MOST 400000

typedef struct haskoin_indexer_json_rules rules_t;
typedef struct haskoin_indexer_json_run run_t;
typedef struct haskoin_indexer_json_spender spender_t;
typedef struct haskoin_indexer_json_progress progress_t;
typedef struct haskoin_indexer_scan_tx tx_t;

static int failures = 0;

static void fail(const char *what, unsigned run)
{
    if (failures++ < 20)
        printf("run %u: %s\n", run, what);
}

/* Numbers that look random and are the same in every run of the check. */
static uint32_t state = 2463534242u;
static uint32_t below(uint32_t bound)
{
    state ^= state << 13;
    state ^= state >> 17;
    state ^= state << 5;
    return state % bound;
}

/* ---- What is made ---- */

struct bytes {
    uint8_t *data;
    size_t size;
};

static void add(struct bytes *b, uint8_t byte)
{
    if (b->size >= MOST)
        abort();
    b->data[b->size++] = byte;
}

static void add_random(struct bytes *b, size_t count)
{
    while (count-- > 0)
        add(b, (uint8_t)below(256));
}

static void add_little(struct bytes *b, uint64_t number, unsigned width)
{
    for (unsigned i = 0; i < width; i++)
        add(b, (uint8_t)(number >> (8 * i)));
}

static void add_size(struct bytes *b, uint32_t size)
{
    if (size < 0xfd) {
        add(b, (uint8_t)size);
    } else {
        add(b, 0xfd);
        add_little(b, size, 2);
    }
}

/* The VARINT of Bitcoin Core. */
static void add_varint(struct bytes *b, uint64_t number)
{
    uint8_t digits[10];
    int count = 0;
    for (;; number = (number >> 7) - 1) {
        digits[count] = (uint8_t)((number & 0x7f) | (count > 0 ? 0x80 : 0));
        count++;
        if (number <= 0x7f)
            break;
    }
    while (count > 0)
        add(b, digits[--count]);
}

/* A script of any kind, the last of them with the byte of a token prefix
 * first: 0 to 300 bytes. */
static size_t make_script(uint8_t script[300])
{
    static const uint8_t starts[][3] = {{0x76, 0xa9, 20}, {0xa9, 20, 0}, {0xaa, 32, 0},
                                        {0x00, 20, 0},    {0x00, 32, 0}, {0x51, 32, 0}};
    static const size_t sizes[] = {25, 23, 35, 22, 34, 34};
    for (int i = 0; i < 300; i++)
        script[i] = (uint8_t)below(256);
    uint32_t kind = below(10);
    if (kind < 6) {
        memcpy(script, starts[kind], kind == 0 ? 3 : 2);
        script[23] = kind == 0 ? 0x88 : script[23];
        script[24] = kind == 0 ? 0xac : script[24];
        script[22] = kind == 1 ? 0x87 : script[22];
        script[34] = kind == 2 ? 0x87 : script[34];
        return sizes[kind];
    }
    if (kind == 6) { /* a witness program of any version and size */
        size_t size = 2 + below(39);
        script[0] = (uint8_t)(0x51 + below(16));
        script[1] = (uint8_t)size;
        return 2 + size;
    }
    if (kind == 7) {
        script[0] = below(4) == 0 ? 0xef : 0x6a;
        return 1 + below(299);
    }
    return below(300);
}

static uint32_t small_count(void)
{
    return below(40) == 0 ? 253 + below(3) : 1 + below(4);
}

static uint32_t script_size(void)
{
    static const uint32_t sizes[] = {0, 1, 15, 16, 17, 31, 32, 33, 72, 107, 253};
    return sizes[below(sizeof sizes / sizeof *sizes)];
}

static void make_tx(struct bytes *b, tx_t *tx, int witness)
{
    uint8_t script[300];
    size_t start = b->size;
    memset(tx, 0, sizeof *tx);
    tx->offset = (uint32_t)start;
    tx->input_count = small_count();
    tx->output_count = small_count();
    add_random(b, 4);
    if (witness) {
        add(b, 0);
        add(b, 1);
    }
    add_size(b, tx->input_count);
    for (uint32_t i = 0; i < tx->input_count; i++) {
        add_random(b, 36);
        uint32_t size = script_size();
        add_size(b, size);
        add_random(b, size);
        add_random(b, 4);
    }
    add_size(b, tx->output_count);
    for (uint32_t i = 0; i < tx->output_count; i++) {
        add_little(b, below(4) == 0 ? 0xffffffffffull : below(100000), 8);
        size_t size = make_script(script);
        add_size(b, (uint32_t)size);
        for (size_t j = 0; j < size; j++)
            add(b, script[j]);
    }
    if (witness)
        for (uint32_t i = 0; i < tx->input_count; i++) {
            /* The first has an item, so that the witness is one */
            uint32_t items = i == 0 ? 1 + below(5) : below(4);
            add_size(b, items);
            for (uint32_t j = 0; j < items; j++) {
                uint32_t size = below(3) == 0 ? 0 : script_size();
                add_size(b, size);
                add_random(b, size);
            }
        }
    add_random(b, 4);
    for (int i = 0; i < HASKOIN_INDEXER_SCAN_HASH; i++)
        tx->id[i] = (uint8_t)below(256);
    tx->size = (uint32_t)(b->size - start);
}

static void make_entry(struct bytes *b, uint32_t inputs)
{
    uint8_t script[300];
    add_size(b, inputs);
    for (uint32_t i = 0; i < inputs; i++) {
        uint32_t height = below(3) == 0 ? 0 : below(1000000);
        add_varint(b, 2 * (uint64_t)height + below(2));
        if (height > 0)
            add_varint(b, 0);
        add_varint(b, below(5) == 0 ? UINT64_MAX - below(9) : below(1000000));
        uint32_t form = below(60) == 0 ? 4 + below(2) : below(8);
        if (form < 6 && !(form == 4 || form == 5)) {
            add_varint(b, form);
            add_random(b, form < 2 ? 20 : 32);
        } else if (form < 6 && inputs < 3) {
            add_varint(b, form);
            add_random(b, 32);
        } else {
            size_t size = make_script(script);
            add_varint(b, 6 + size);
            for (size_t j = 0; j < size; j++)
                add(b, script[j]);
        }
    }
}

/* ---- The check ---- */

/* A copy of its exact size, which the sanitizer guards on both sides. */
static void *exact(const void *data, size_t size)
{
    void *copy = malloc(size > 0 ? size : 1);
    if (copy == NULL)
        abort();
    memcpy(copy, data, size);
    return size > 0 ? copy : realloc(copy, 1);
}

static void check_text(const uint8_t *text, size_t size, unsigned run)
{
    long braces = 0, brackets = 0, quotes = 0;
    for (size_t i = 0; i < size; i++) {
        braces += (text[i] == '{') - (text[i] == '}');
        brackets += (text[i] == '[') - (text[i] == ']');
        quotes += text[i] == '"';
        if (text[i] < 0x20 || text[i] > 0x7e || braces < 0 || brackets < 0) {
            fail("a byte that is not in place", run);
            return;
        }
    }
    if (braces != 0 || brackets != 0 || quotes % 2 != 0 || size < 2 ||
        text[0] != ',' || text[1] != '{' || text[size - 1] != '}')
        fail("the text is not a comma and an object", run);
}

/* Has each transaction of a run written alone, in the room that the
 * writer asks for, and gives how many it wrote. */
static unsigned write_each(const rules_t *rules, const run_t *run, unsigned number)
{
    unsigned written = 0;
    for (uint32_t i = 0; i < run->count; i++) {
        progress_t progress = {0, 0, i};
        uint8_t none;
        uint32_t status = haskoin_indexer_json_write(rules, run, i + 1, &none, 0, &progress);
        if (status == HASKOIN_INDEXER_JSON_OTHER)
            continue;
        if (status != HASKOIN_INDEXER_JSON_FULL || progress.next != i || progress.used != 0) {
            fail("a transaction fits in no byte", number);
            continue;
        }
        size_t room = progress.needed;
        uint8_t *out = malloc(room);
        if (out == NULL)
            abort();
        status = haskoin_indexer_json_write(rules, run, i + 1, out, room, &progress);
        if (status != HASKOIN_INDEXER_JSON_DONE || progress.next != i + 1 || progress.used > room)
            fail("a transaction does not fit in the room that it asks for", number);
        else
            check_text(out, progress.used, number);
        written++;
        free(out);
    }
    return written;
}

static const rules_t bitcoin = {HASKOIN_INDEXER_SCAN_WITNESS, 0, 5, 2, "bc"};
static const rules_t longest = {HASKOIN_INDEXER_SCAN_WITNESS, 111, 196, 25,
                                {'a', 'b', 'c', 'd', 'e', 'f', 'g', 'h', 'i', 'j', 'k', 'l', 'm',
                                 'n', 'o', 'p', 'q', 'r', 's', 't', 'u', 'v', 'w', 'x', 'y'}};
static const rules_t cash = {HASKOIN_INDEXER_SCAN_SCRIPT32 | HASKOIN_INDEXER_SCAN_TOKENS, 0, 5, 11, "bitcoincash"};

static void check_addresses(void)
{
    const rules_t *all[] = {&bitcoin, &longest, &cash};
    for (unsigned i = 0; i < 20000; i++) {
        uint8_t made[300], *out = malloc(HASKOIN_INDEXER_JSON_ADDRESS);
        size_t size = make_script(made);
        uint8_t *script = exact(made, size);
        /* A version byte and a hash of zeros give the most characters of
         * the value 0 */
        if (i % 50 == 0 && size >= 23)
            memset(script + 3, 0, 18);
        size_t used = haskoin_indexer_json_address(all[i % 3], script, size, out);
        if (used < 4 || used > HASKOIN_INDEXER_JSON_ADDRESS)
            fail("an address longer than its bound", i);
        free(script);
        free(out);
    }
}

int main(void)
{
    struct bytes block = {malloc(MOST), 0}, undo = {malloc(MOST), 0};
    unsigned written = 0, asked = 0;
    if (block.data == NULL || undo.data == NULL)
        abort();
    check_addresses();
    for (unsigned number = 0; number < RUNS; number++) {
        const rules_t *rules = number % 3 == 0 ? &cash : number % 3 == 1 ? &bitcoin : &longest;
        tx_t txs[COUNT];
        uint32_t undo_starts[COUNT + 1], first_outputs[COUNT + 1] = {0};
        /* The first transaction of some runs is a coinbase */
        uint32_t first_position = number % 2;
        block.size = undo.size = 0;
        add_random(&block, below(100));
        add_random(&undo, below(3));
        for (int i = 0; i < COUNT; i++) {
            make_tx(&block, &txs[i], rules != &cash && below(2));
            undo_starts[i] = (uint32_t)undo.size;
            if (first_position + i > 0)
                make_entry(&undo, txs[i].input_count);
            first_outputs[i + 1] = first_outputs[i] + txs[i].output_count;
        }
        undo_starts[COUNT] = (uint32_t)undo.size;
        uint32_t outputs = first_outputs[COUNT];
        spender_t *spenders = malloc(outputs * sizeof *spenders);
        if (spenders == NULL)
            abort();
        for (uint32_t i = 0; i < outputs; i++) {
            memset(&spenders[i], (int)below(256), sizeof spenders[i]);
            spenders[i].spent = below(2);
        }
        for (unsigned damage = 0; damage <= DAMAGES; damage++) {
            size_t block_size = block.size, undo_size = undo.size;
            /* Cut before the copies, so that the ends are guarded */
            if (damage % 5 == 1)
                block_size = below((uint32_t)block.size);
            if (damage % 5 == 2)
                undo_size = below((uint32_t)undo.size + 1);
            uint8_t *bytes = exact(block.data, block_size), *entries = exact(undo.data, undo_size);
            tx_t *records = exact(txs, sizeof txs);
            uint32_t *starts = exact(undo_starts, sizeof undo_starts);
            if (damage % 5 == 3)
                for (uint32_t i = 0; i <= below(3); i++)
                    bytes[below((uint32_t)block_size)] = (uint8_t)below(256);
            if (damage % 5 == 4 && undo_size > 0)
                entries[below((uint32_t)undo_size)] = (uint8_t)below(256);
            if (damage > 0 && damage % 5 == 0) {
                records[below(COUNT)].offset = below(2) ? below((uint32_t)block_size + 10) : UINT32_MAX;
                records[below(COUNT)].size = below(2) ? below(200) : UINT32_MAX;
                starts[below(COUNT + 1)] = below(2) ? below((uint32_t)undo_size + 10) : UINT32_MAX;
            }
            run_t run = {bytes, block_size, entries, undo_size, records, starts,
                         first_outputs, spenders, COUNT, first_position, 840000, 1713571767};
            unsigned count = write_each(rules, &run, number);
            if (damage == 0) {
                written += count;
                asked += COUNT;
            }
            free(bytes);
            free(entries);
            free(records);
            free(starts);
        }
        free(spenders);
    }
    /* Tokens and keys of 65 bytes go to the other path: not most */
    if (written * 2 < asked)
        fail("the writer leaves most transactions", written);
    free(block.data);
    free(undo.data);
    printf("%u of %u whole transactions written, %d failures\n", written, asked, failures);
    return failures > 0;
}
