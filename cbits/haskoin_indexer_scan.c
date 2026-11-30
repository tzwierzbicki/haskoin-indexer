/*
 * The scanner of blocks. haskoin_indexer_scan.h says what it does, what it
 * refuses and why.
 *
 * A scan is one pass over a block with a cursor. The cursor holds the
 * first refusal, and after it nothing is read: a function that reads then
 * gives 0. So the functions that step over the fields need no test after
 * each read, and the loops stop at the refusal. This keeps the walk of a
 * transaction as short as the format is.
 *
 * Nothing is read through a pointer that take() did not check, and
 * take() never moves the cursor past the end of the block.
 */

#include <string.h>

#include "haskoin_indexer_scan.h"
#include "haskoin_indexer_sha256.h"

#define HASH HASKOIN_INDEXER_SCAN_HASH
#define KEY HASKOIN_INDEXER_SCAN_KEY

/* The layout that the Haskell binding reads and writes, field by field. */
_Static_assert(sizeof(struct haskoin_indexer_scan_place) == 16 &&
                   offsetof(struct haskoin_indexer_scan_place, size) == 8 &&
                   offsetof(struct haskoin_indexer_scan_place, tx_count) == 12,
               "the place of a block is 16 bytes with no gap");
_Static_assert(sizeof(struct haskoin_indexer_scan_tx) == 52 &&
                   offsetof(struct haskoin_indexer_scan_tx, offset) == 32 &&
                   offsetof(struct haskoin_indexer_scan_tx, size) == 36 &&
                   offsetof(struct haskoin_indexer_scan_tx, base_size) == 40 &&
                   offsetof(struct haskoin_indexer_scan_tx, input_count) == 44 &&
                   offsetof(struct haskoin_indexer_scan_tx, output_count) == 48,
               "the record of a transaction is 52 bytes with no gap");
_Static_assert(sizeof(struct haskoin_indexer_scan_block) == 64 &&
                   offsetof(struct haskoin_indexer_scan_block, amount) == 32 &&
                   offsetof(struct haskoin_indexer_scan_block, base_size) == 40 &&
                   offsetof(struct haskoin_indexer_scan_block, tx_count) == 44 &&
                   offsetof(struct haskoin_indexer_scan_block, input_count) == 48 &&
                   offsetof(struct haskoin_indexer_scan_block, output_count) == 52 &&
                   offsetof(struct haskoin_indexer_scan_block, status) == 56 &&
                   offsetof(struct haskoin_indexer_scan_block, stopped_at) == 60,
               "the result of a block is 64 bytes with no gap");

/* Bytes of a block header. */
#define HEADER_SIZE 80

/* The largest size that Bitcoin Core reads as a compact size: MAX_SIZE. */
#define MAX_COMPACT_SIZE 0x02000000u

/* ---- The cursor ---- */

/* Where a scan is in its block. */
struct cursor {
    /* the next byte to read */
    const uint8_t *at;
    /* the end of the block: one past its last byte */
    const uint8_t *end;
    /* the first refusal, or HASKOIN_INDEXER_SCAN_OK. Once it is set, "at"
     * is the place of the refusal and moves no more. */
    uint32_t status;
};

static int ok(const struct cursor *c)
{
    return c->status == HASKOIN_INDEXER_SCAN_OK;
}

/* Refuses the block for what is at "at". Only the first refusal counts. */
static void refuse(struct cursor *c, uint32_t status, const uint8_t *at)
{
    if (ok(c)) {
        c->status = status;
        c->at = at;
    }
}

/* Steps over "count" bytes and gives their place, or refuses the block and
 * gives NULL when it has fewer bytes left. */
static const uint8_t *take(struct cursor *c, uint64_t count)
{
    if (!ok(c))
        return NULL;
    if (count > (uint64_t)(c->end - c->at)) {
        refuse(c, HASKOIN_INDEXER_SCAN_TRUNCATED, c->at);
        return NULL;
    }
    const uint8_t *bytes = c->at;
    c->at += count;
    return bytes;
}

/* A little-endian number of "width" bytes, 8 at most, read byte by byte:
 * right for any byte order and any alignment. Compilers make one load of
 * it where the processor allows. */
static uint64_t little_endian(const uint8_t *bytes, unsigned width)
{
    uint64_t number = 0;
    for (unsigned i = 0; i < width; i++)
        number |= (uint64_t)bytes[i] << (8 * i);
    return number;
}

/* The next "width" bytes as a little-endian number, or 0 after a refusal. */
static uint64_t read_number(struct cursor *c, unsigned width)
{
    const uint8_t *bytes = take(c, width);
    return bytes ? little_endian(bytes, width) : 0;
}

/*
 * A compact size, as ReadCompactSize of Bitcoin Core reads it: one byte
 * below 253, else a byte that says how many bytes follow, 2, 4 or 8.
 * Refused when it is not in its shortest form or is above MAX_SIZE. The
 * answer is then 0, as after any refusal, so it never counts a loop.
 */
static uint32_t read_compact_size(struct cursor *c)
{
    const uint8_t *start = c->at;
    uint64_t first = read_number(c, 1);
    uint64_t size, least;
    switch (first) {
    case 0xfd:
        size = read_number(c, 2);
        least = 0xfd;
        break;
    case 0xfe:
        size = read_number(c, 4);
        least = 0x10000;
        break;
    case 0xff:
        size = read_number(c, 8);
        least = 0x100000000;
        break;
    default:
        return (uint32_t)first;
    }
    if (size < least || size > MAX_COMPACT_SIZE)
        refuse(c, HASKOIN_INDEXER_SCAN_BAD_SIZE, start);
    return ok(c) ? (uint32_t)size : 0;
}

/* Steps over bytes that start with their count: a script, or an item of
 * a witness. */
static void skip_sized(struct cursor *c)
{
    take(c, read_compact_size(c));
}

/* ---- A transaction ---- */

/*
 * Steps over the inputs of a transaction, their count first, and gives
 * the count. An input is an outpoint of 36 bytes, a script and a sequence
 * number of 4 bytes.
 *
 * The outpoints that the next step of the indexer needs are read here.
 */
static uint32_t skip_inputs(struct cursor *c)
{
    uint32_t count = read_compact_size(c);
    for (uint32_t i = 0; i < count && ok(c); i++) {
        take(c, 36);
        skip_sized(c);
        take(c, 4);
    }
    return ok(c) ? count : 0;
}

/*
 * Steps over the outputs of a transaction, their count first, gives the
 * count and adds their amounts to "amount". An output is an amount of 8
 * bytes and a script.
 *
 * The amounts and the scripts that the next step of the indexer needs are
 * read here.
 */
static uint32_t skip_outputs(struct cursor *c, uint64_t *amount)
{
    uint32_t count = read_compact_size(c);
    for (uint32_t i = 0; i < count && ok(c); i++) {
        const uint8_t *start = c->at;
        uint64_t value = read_number(c, 8);
        if (value > UINT64_MAX - *amount)
            refuse(c, HASKOIN_INDEXER_SCAN_AMOUNT, start);
        else
            *amount += value;
        skip_sized(c);
    }
    return ok(c) ? count : 0;
}

/* Steps over the witness of a transaction: for each input, a count of
 * items, then the items. Gives 1 when an input has an item. */
static int skip_witness(struct cursor *c, uint32_t input_count)
{
    int found = 0;
    for (uint32_t i = 0; i < input_count && ok(c); i++) {
        uint32_t items = read_compact_size(c);
        found |= items > 0;
        for (uint32_t j = 0; j < items && ok(c); j++)
            skip_sized(c);
    }
    return found;
}

/* A count of bytes between two places of one block, which has fewer than
 * 2^32 bytes. */
static uint32_t distance(const uint8_t *from, const uint8_t *to)
{
    return (uint32_t)(to - from);
}

/*
 * Scans the transaction at the cursor, as UnserializeTransaction of
 * Bitcoin Core reads it, and fills its record. Adds the amounts of its
 * outputs to "amount".
 *
 * A transaction is a version, the inputs, the outputs and a lock time.
 * In the extended format of BIP 144, the version is followed by a marker,
 * which is the byte 00 and reads as a count of no input, and by a byte of
 * flags. The inputs and the outputs then follow, and when the flags have
 * bit 0, a witness for each input comes before the lock time. The id is
 * the hash of the transaction in the first format: here, of the bytes of
 * the block but the marker, the flags and the witness.
 */
static void scan_tx(struct cursor *c, const uint8_t *block,
                    struct haskoin_indexer_scan_tx *tx, uint64_t *amount)
{
    const uint8_t *start = c->at;
    take(c, 4);
    /* The inputs and the outputs, with their counts */
    const uint8_t *body = c->at;
    uint32_t input_count = skip_inputs(c);
    uint32_t output_count = 0;
    uint64_t flags = 0;
    if (input_count == 0) {
        flags = read_number(c, 1);
        if (flags != 0) {
            body = c->at;
            input_count = skip_inputs(c);
            output_count = skip_outputs(c, amount);
        }
    } else {
        output_count = skip_outputs(c, amount);
    }
    const uint8_t *body_end = c->at;

    /* Bitcoin Core reads flags of 0 as a transaction with no input and no
     * output, and CheckTransaction refuses it, as it refuses one without
     * an output */
    if (input_count == 0)
        refuse(c, HASKOIN_INDEXER_SCAN_NO_INPUT, start);
    else if (output_count == 0)
        refuse(c, HASKOIN_INDEXER_SCAN_NO_OUTPUT, start);
    if (flags & 1) {
        const uint8_t *witness = c->at;
        if (!skip_witness(c, input_count))
            refuse(c, HASKOIN_INDEXER_SCAN_NO_WITNESS, witness);
        flags ^= 1;
    }
    if (flags != 0)
        refuse(c, HASKOIN_INDEXER_SCAN_BAD_FLAGS, body - 1);
    const uint8_t *lock_time = take(c, 4);
    if (!ok(c))
        return;

    tx->offset = distance(block, start);
    tx->size = distance(start, c->at);
    tx->base_size = 4 + distance(body, body_end) + 4;
    tx->input_count = input_count;
    tx->output_count = output_count;
    if (tx->base_size == tx->size) {
        haskoin_indexer_sha256d(tx->id, start, tx->size);
    } else {
        struct haskoin_indexer_sha256_range ranges[] = {
            {start, 4}, {body, distance(body, body_end)}, {lock_time, 4}};
        haskoin_indexer_sha256d_ranges(tx->id, ranges, 3);
    }
}

/* ---- The merkle root ---- */

/*
 * The merkle tree of a block, built one id at a time in the memory of a
 * few hashes, as the count of ids can pass a million.
 *
 * A node of the tree is the double hash of its two children, and the
 * leaves are the ids. After "count" ids, pending[L] holds the root of a
 * whole subtree of 2^L ids for each bit L of "count" that is set, and the
 * other entries hold nothing. Adding an id is adding 1 to that binary
 * number, where a carry hashes two subtrees into one. A count of 32 bits
 * needs 32 entries.
 */
struct merkle {
    uint8_t pending[32][HASH];
    uint32_t count;
    /* two equal nodes were side by side */
    int mutated;
};

/* Writes to "parent" the parent of two nodes, which may be the memory of
 * one of them. */
static void merkle_parent(const uint8_t left[HASH], const uint8_t right[HASH],
                          uint8_t parent[HASH])
{
    uint8_t children[2 * HASH];
    memcpy(children, left, HASH);
    memcpy(children + HASH, right, HASH);
    haskoin_indexer_sha256d(parent, children, sizeof children);
}

/* Replaces "node" with its parent, where "left" is the node on its left.
 * Two equal nodes side by side make the tree mutated. */
static void merkle_join(struct merkle *m, const uint8_t left[HASH],
                        uint8_t node[HASH])
{
    m->mutated |= memcmp(left, node, HASH) == 0;
    merkle_parent(left, node, node);
}

/* Adds the next id of the block to the tree. A block of fewer than 2^32
 * bytes has fewer than 2^32 transactions, so "level" stays below 32. */
static void merkle_add(struct merkle *m, const uint8_t id[HASH])
{
    uint8_t node[HASH];
    unsigned level = 0;
    memcpy(node, id, HASH);
    for (; m->count >> level & 1; level++)
        merkle_join(m, m->pending[level], node);
    memcpy(m->pending[level], node, HASH);
    m->count++;
}

/*
 * Writes the root of the tree to "root". The tree must have an id.
 *
 * The walk goes up the right edge of the tree, from the lowest pending
 * subtree, which is the last node of its level. At each level, the last
 * node has a neighbour on its left when the level has an even count of
 * nodes: the pending subtree of that level. Else it is alone at the end
 * of its level, and Bitcoin hashes it with itself.
 *
 * Two equal nodes side by side make the tree mutated, which the node
 * refuses (CVE-2012-2459): a block with its last transactions twice has
 * the root of the block without the copies. A node hashed with itself is
 * not such a pair: the tree has one node there, and not two.
 */
static void merkle_root(struct merkle *m, uint8_t root[HASH])
{
    unsigned level = 0;
    while (!(m->count >> level & 1))
        level++;
    memcpy(root, m->pending[level], HASH);
    /* nodes: how many the tree has at this level. "root" is the last. */
    for (uint32_t nodes = m->count >> level; nodes > 1;
         nodes = nodes / 2 + nodes % 2, level++) {
        if (nodes % 2 == 0)
            merkle_join(m, m->pending[level], root);
        else
            merkle_parent(root, root, root);
    }
}

/* ---- A block ---- */

/* Refuses a block: every field of its result is 0 but these two. */
static void refuse_block(struct haskoin_indexer_scan_block *result,
                         uint32_t status, uint32_t stopped_at)
{
    memset(result, 0, sizeof *result);
    result->status = status;
    result->stopped_at = stopped_at;
}

/*
 * Scans one block of "size" bytes that must have "tx_count" transactions,
 * one at least. "txs" has room for that many records.
 *
 * A block is a header of 80 bytes, the count of its transactions and the
 * transactions. The counts of the result fit in 32 bits: every input,
 * output and transaction that is counted was stepped over, and takes more
 * than one byte of a block of fewer than 2^32 bytes.
 */
static void scan_block(const uint8_t *block, uint32_t size, uint32_t tx_count,
                       struct haskoin_indexer_scan_tx *txs,
                       struct haskoin_indexer_scan_block *result)
{
    struct cursor c = {block, block + size, HASKOIN_INDEXER_SCAN_OK};
    struct merkle tree = {.count = 0, .mutated = 0};
    uint64_t amount = 0;
    uint32_t base_size, input_count = 0, output_count = 0;

    take(&c, HEADER_SIZE);
    const uint8_t *count_start = c.at;
    uint32_t count = read_compact_size(&c);
    if (count != tx_count)
        refuse(&c, HASKOIN_INDEXER_SCAN_TX_COUNT, count_start);
    base_size = distance(block, c.at);
    for (uint32_t i = 0; i < tx_count && ok(&c); i++) {
        scan_tx(&c, block, &txs[i], &amount);
        if (!ok(&c))
            break;
        merkle_add(&tree, txs[i].id);
        base_size += txs[i].base_size;
        input_count += txs[i].input_count;
        output_count += txs[i].output_count;
    }
    if (c.at != c.end)
        refuse(&c, HASKOIN_INDEXER_SCAN_TRAILING, c.at);
    if (!ok(&c)) {
        refuse_block(result, c.status, distance(block, c.at));
        return;
    }

    merkle_root(&tree, result->merkle_root);
    if (tree.mutated) {
        refuse_block(result, HASKOIN_INDEXER_SCAN_MUTATED, size);
        return;
    }
    result->amount = amount;
    result->base_size = base_size;
    result->tx_count = tx_count;
    result->input_count = input_count;
    result->output_count = output_count;
    result->status = HASKOIN_INDEXER_SCAN_OK;
    result->stopped_at = 0;
}

/* Why the block at a place of a buffer of "size" bytes cannot be read, or
 * HASKOIN_INDEXER_SCAN_OK. */
static uint32_t place_status(const struct haskoin_indexer_scan_place *place,
                             size_t size)
{
    if (place->offset > size || place->size > size - place->offset)
        return HASKOIN_INDEXER_SCAN_OUTSIDE;
    /* A block has at least its coinbase */
    if (place->tx_count == 0)
        return HASKOIN_INDEXER_SCAN_TX_COUNT;
    /* Also keeps the buffer out of pointer arithmetic when it is NULL, as
     * an empty buffer can be */
    if (place->size == 0)
        return HASKOIN_INDEXER_SCAN_TRUNCATED;
    return HASKOIN_INDEXER_SCAN_OK;
}

size_t haskoin_indexer_scan_blocks(
    const uint8_t *data, size_t size,
    const struct haskoin_indexer_scan_place *places, size_t block_count,
    struct haskoin_indexer_scan_tx *txs, size_t tx_capacity,
    struct haskoin_indexer_scan_block *blocks)
{
    size_t refused = 0;
    /* The records of the places so far, tx_capacity at most */
    size_t used = 0;
    for (size_t i = 0; i < block_count; i++) {
        const struct haskoin_indexer_scan_place *place = &places[i];
        uint32_t status = place_status(place, size);
        size_t first = used;
        if (place->tx_count > tx_capacity - used) {
            /* Nothing fits after this block either: its records would
             * start past the end of the array */
            status = HASKOIN_INDEXER_SCAN_NO_ROOM;
            used = tx_capacity;
        } else {
            used += place->tx_count;
        }
        if (status == HASKOIN_INDEXER_SCAN_OK)
            scan_block(data + place->offset, place->size, place->tx_count,
                       txs + first, &blocks[i]);
        else
            refuse_block(&blocks[i], status, 0);
        refused += blocks[i].status != HASKOIN_INDEXER_SCAN_OK;
    }
    return refused;
}

/* ---- The mask of the files ---- */

void haskoin_indexer_scan_unmask(uint8_t *data, size_t size,
                                 const uint8_t key[KEY], uint64_t offset)
{
    /* The key, turned so that it starts with the byte of this offset */
    uint8_t turned[KEY];
    for (unsigned i = 0; i < KEY; i++)
        turned[i] = key[(offset + i) % KEY];

    /* Eight bytes at once. The key and the data are loaded the same way,
     * so the byte order of the processor does not matter, and memcpy
     * asks nothing of the alignment of the data. */
    uint64_t mask;
    memcpy(&mask, turned, KEY);
    size_t done = 0;
    for (; size - done >= KEY; done += KEY) {
        uint64_t word;
        memcpy(&word, data + done, KEY);
        word ^= mask;
        memcpy(data + done, &word, KEY);
    }
    for (unsigned i = 0; done < size; done++, i++)
        data[done] ^= turned[i];
}
