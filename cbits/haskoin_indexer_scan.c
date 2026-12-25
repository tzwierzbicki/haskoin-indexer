/*
 * The scanner of blocks. haskoin_indexer_scan.h says what it does, what it
 * refuses and why.
 *
 * A scan is one pass over a block with a cursor, and, for the scan with
 * records, a second cursor over the undo data of the block, which moves
 * with the inputs. The two share the first refusal, and after it nothing
 * is read: a function that reads then gives 0. So the functions that step
 * over the fields need no test after each read, and the loops stop at the
 * refusal. This keeps the walk of a transaction as short as the format
 * is. The cursor, the spent outputs and the kinds of script are in
 * haskoin_indexer_parse.h, which the writer of the JSON shares.
 *
 * Nothing is written to an array of records without a test of its
 * capacity.
 *
 * The two scans are one walk. The inputs and the outputs are stepped over
 * in skip_inputs and skip_outputs, which also write the records when they
 * are given an emitter.
 *
 * The walk computes no hash. It gives the messages of its hashes to a pair
 * (haskoin_indexer_sha256.h), which runs two of them at once and writes
 * each hash in its record some messages later. So nothing reads a key or
 * an id before the walk of the block ends, and the merkle tree and the
 * undo checksum come after it.
 */

#include <string.h>

#include "haskoin_indexer_crc32c.h"
#include "haskoin_indexer_parse.h"
#include "haskoin_indexer_scan.h"
#include "haskoin_indexer_sha256.h"

#define KEY HASKOIN_INDEXER_SCAN_KEY
#define ID_PREFIX HASKOIN_INDEXER_SCAN_ID_PREFIX
#define ADDRESS_KEY HASKOIN_INDEXER_SCAN_ADDRESS_KEY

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
_Static_assert(sizeof(struct haskoin_indexer_scan_block) == 96 &&
                   offsetof(struct haskoin_indexer_scan_block, amount) == 32 &&
                   offsetof(struct haskoin_indexer_scan_block, fees) == 40 &&
                   offsetof(struct haskoin_indexer_scan_block, base_size) == 48 &&
                   offsetof(struct haskoin_indexer_scan_block, tx_count) == 52 &&
                   offsetof(struct haskoin_indexer_scan_block, witness_tx_count) == 56 &&
                   offsetof(struct haskoin_indexer_scan_block, input_count) == 60 &&
                   offsetof(struct haskoin_indexer_scan_block, output_count) == 64 &&
                   offsetof(struct haskoin_indexer_scan_block, spend_count) == 68 &&
                   offsetof(struct haskoin_indexer_scan_block, funding_count) == 72 &&
                   offsetof(struct haskoin_indexer_scan_block, history_count) == 76 &&
                   offsetof(struct haskoin_indexer_scan_block, status) == 80 &&
                   offsetof(struct haskoin_indexer_scan_block, stopped_at) == 84 &&
                   offsetof(struct haskoin_indexer_scan_block, minted) == 88,
               "the result of a block is 96 bytes with no gap");
_Static_assert(sizeof(struct haskoin_indexer_scan_job) == 104 &&
                   offsetof(struct haskoin_indexer_scan_job, undo_offset) == 16 &&
                   offsetof(struct haskoin_indexer_scan_job, undo_size) == 24 &&
                   offsetof(struct haskoin_indexer_scan_job, has_undo) == 28 &&
                   offsetof(struct haskoin_indexer_scan_job, height) == 32 &&
                   offsetof(struct haskoin_indexer_scan_job, first_tx) == 36 &&
                   offsetof(struct haskoin_indexer_scan_job, previous) == 40 &&
                   offsetof(struct haskoin_indexer_scan_job, merkle_root) == 72,
               "a job is 104 bytes with no gap");
_Static_assert(sizeof(struct haskoin_indexer_scan_tx_place) == 8 &&
                   offsetof(struct haskoin_indexer_scan_tx_place, first_output) == 4,
               "the place of a transaction is 8 bytes with no gap");
_Static_assert(sizeof(struct haskoin_indexer_scan_tx_id) == 8,
               "the start of an id is 8 bytes");
_Static_assert(sizeof(struct haskoin_indexer_scan_whole_id) == 32,
               "a whole id is 32 bytes");
_Static_assert(sizeof(struct haskoin_indexer_scan_undo_group) == 8 &&
                   offsetof(struct haskoin_indexer_scan_undo_group, crc) == 4,
               "a group of undo entries is 8 bytes with no gap");
_Static_assert(sizeof(struct haskoin_indexer_scan_spend) == 22 &&
                   offsetof(struct haskoin_indexer_scan_spend, id) == 4 &&
                   offsetof(struct haskoin_indexer_scan_spend, output) == 12 &&
                   offsetof(struct haskoin_indexer_scan_spend, spender) == 16 &&
                   offsetof(struct haskoin_indexer_scan_spend, input) == 20,
               "a spend record is 22 bytes with no gap");
_Static_assert(sizeof(struct haskoin_indexer_scan_funding) == 28 &&
                   offsetof(struct haskoin_indexer_scan_funding, tx) == 12 &&
                   offsetof(struct haskoin_indexer_scan_funding, position) == 16 &&
                   offsetof(struct haskoin_indexer_scan_funding, amount) == 20,
               "a funding record is 28 bytes with no gap");
_Static_assert(sizeof(struct haskoin_indexer_scan_history) == 16 &&
                   offsetof(struct haskoin_indexer_scan_history, tx) == 12,
               "a history record is 16 bytes with no gap");
/* The binding reads and writes the arrays of a scan as 17 numbers of the
 * size of a pointer. */
_Static_assert(sizeof(size_t) == sizeof(void *) &&
                   sizeof(struct haskoin_indexer_scan_counts) == 5 * sizeof(size_t) &&
                   sizeof(struct haskoin_indexer_scan_records) == 17 * sizeof(void *) &&
                   offsetof(struct haskoin_indexer_scan_records, capacity) == 7 * sizeof(void *) &&
                   offsetof(struct haskoin_indexer_scan_records, count) == 12 * sizeof(void *),
               "the arrays of a scan are 17 words with no gap");

/* Bytes of a block header. */
#define HEADER_SIZE 80

/* The fewest bytes of a transaction in a block: a version, one input, one
 * output with an empty script and a lock time. 4 + 1 + 41 + 1 + 9 + 4. */
#define SMALLEST_TX 60

/* The fewest bytes of an input: an outpoint, the size of an empty script
 * and a sequence number. 36 + 1 + 4. */
#define SMALLEST_INPUT 41

/* The fewest bytes of an output that has an address: an amount, a size
 * and the shortest witness program, of 4 bytes. 8 + 1 + 4. */
#define SMALLEST_FUNDING 13

/* Bytes of the checksum that follows the undo data of a record. */
#define CHECKSUM_SIZE 32

/* ---- The numbers of the records ---- */

/* Writes a number in "width" bytes, 8 at most, with its least significant
 * byte first: the order of the numbers of the node's files, and of the
 * flat files of the index. */
static void write_little_endian(uint8_t *bytes, uint64_t number, unsigned width)
{
    for (unsigned i = 0; i < width; i++)
        bytes[i] = (uint8_t)(number >> (8 * i));
}

/* Writes a number in "width" bytes, 8 at most, with its most significant
 * byte first: the order of the numbers of a record of a bucket file,
 * which a sort by bytes then sorts as numbers. */
static void write_big_endian(uint8_t *bytes, uint64_t number, unsigned width)
{
    for (unsigned i = 0; i < width; i++)
        bytes[i] = (uint8_t)(number >> (8 * (width - 1 - i)));
}

/* ---- The address key ---- */

/* The flags of a token prefix: a reserved bit, a commitment, a
 * non-fungible token, a fungible amount, and the capability of the
 * non-fungible token in the low four bits. */
#define TOKEN_RESERVED 0x80
#define TOKEN_COMMITMENT 0x40
#define TOKEN_NFT 0x20
#define TOKEN_AMOUNT 0x10
#define TOKEN_CAPABILITY 0x0f

/* The most fungible tokens that an output can hold: 2^63 - 1. */
#define TOKEN_MOST 0x7fffffffffffffffu

/*
 * A compact size at "*at" of a token prefix, in its shortest form, as
 * VarInt of haskoin-core reads it: no bound but 64 bits. Gives 0 when the
 * bytes are cut short or the number is not in its shortest form, else
 * moves "*at" past it and gives 1.
 */
static int token_size(const uint8_t *field, size_t size, size_t *at, uint64_t *number)
{
    if (*at >= size)
        return 0;
    uint8_t first = field[(*at)++];
    unsigned width = first == 0xfd ? 2 : first == 0xfe ? 4 : first == 0xff ? 8 : 0;
    if (width == 0) {
        *number = first;
        return 1;
    }
    if (size - *at < width)
        return 0;
    *number = little_endian(field + *at, width);
    *at += width;
    return *number >= (width == 2 ? 0xfd : width == 4 ? 0x10000 : 0x100000000);
}

/*
 * The bytes of the token prefix at the start of a script field that
 * starts with TOKEN_PREFIX, or 0 when it is not a valid prefix: the
 * header says what is valid. The checks are those of haskoin-core, whose
 * order does not change which fields pass.
 */
static size_t token_prefix_size(const uint8_t *field, size_t size)
{
    /* the byte ef, the category and the flags */
    size_t at = 1 + HASH + 1;
    if (size < at)
        return 0;
    uint8_t flags = field[HASH + 1];
    unsigned capability = flags & TOKEN_CAPABILITY;
    int nft = (flags & TOKEN_NFT) != 0;
    if ((flags & TOKEN_RESERVED) || !(nft || (flags & TOKEN_AMOUNT)) || capability > 2 ||
        (!nft && (capability != 0 || (flags & TOKEN_COMMITMENT))))
        return 0;
    uint64_t number;
    if (flags & TOKEN_COMMITMENT) {
        if (!token_size(field, size, &at, &number) || number == 0 || number > size - at)
            return 0;
        at += number;
    }
    if (flags & TOKEN_AMOUNT) {
        if (!token_size(field, size, &at, &number) || number == 0 || number > TOKEN_MOST)
            return 0;
    }
    return at;
}

/* Finds the script with an address in a script field: the field, or what
 * follows its token prefix, and then moves "*script" and "*size" to it.
 * Gives an enum haskoin_indexer_scan_address_found. */
static int find_address(const uint8_t **script, size_t *size, uint32_t kinds)
{
    if (has_address(*script, *size, kinds))
        return HASKOIN_INDEXER_SCAN_PLAIN_ADDRESS;
    /* Only a script with no address of its own pays for this test: no
     * script that starts with ef has one */
    if ((kinds & HASKOIN_INDEXER_SCAN_TOKENS) && *size > 0 && **script == TOKEN_PREFIX) {
        size_t prefix = token_prefix_size(*script, *size);
        if (prefix > 0 && has_address(*script + prefix, *size - prefix, kinds)) {
            *script += prefix;
            *size -= prefix;
            return HASKOIN_INDEXER_SCAN_TOKEN_ADDRESS;
        }
    }
    return HASKOIN_INDEXER_SCAN_NO_ADDRESS;
}

int haskoin_indexer_scan_address_key(const uint8_t *script, size_t size,
                                     uint32_t kinds, uint8_t key[ADDRESS_KEY])
{
    int found = find_address(&script, &size, kinds);
    if (found != HASKOIN_INDEXER_SCAN_NO_ADDRESS) {
        uint8_t digest[HASKOIN_INDEXER_SHA256_SIZE];
        haskoin_indexer_sha256(digest, script, size);
        memcpy(key, digest, ADDRESS_KEY);
    }
    return found;
}

/* Gives the pair the address key to write in a record: the first 12 bytes
 * of the SHA-256 of a script that has an address. The script can be of a
 * short life: one with an address has fewer than 64 bytes, which the pair
 * copies. */
static void add_key(struct haskoin_indexer_sha256_pair *hashes,
                    const uint8_t *script, size_t size, uint8_t key[ADDRESS_KEY])
{
    struct haskoin_indexer_sha256_message message = {
        .middle = {script, size}, .out = key, .out_size = ADDRESS_KEY};
    haskoin_indexer_sha256_pair_add(hashes, &message);
}

int haskoin_indexer_scan_add_address_key(struct haskoin_indexer_sha256_pair *hashes,
                                         const uint8_t *script, size_t size,
                                         uint32_t kinds, uint8_t key[ADDRESS_KEY])
{
    int found = find_address(&script, &size, kinds);
    if (found != HASKOIN_INDEXER_SCAN_NO_ADDRESS)
        add_key(hashes, script, size, key);
    return found;
}

/* Whether the script of a spent output has an address, which a script that
 * pays to a public key has not. Moves the script to its part with the
 * address, as find_address does. */
static int spent_has_address(struct spent_output *spent, uint32_t kinds)
{
    if (spent->script == NULL)
        return 0;
    if (spent->form >= FORM_WHOLE)
        return find_address(&spent->script, &spent->size, kinds) !=
               HASKOIN_INDEXER_SCAN_NO_ADDRESS;
    return spent->form < FORM_PUBLIC_KEY;
}

/* ---- The records ---- */

/* A script that has an address: 42 bytes at most, for a witness program of
 * 40 bytes (has_address). */
struct address_script {
    size_t size;
    uint8_t bytes[42];
};

/*
 * What a scan with records adds to the walk of a block: the cursor of its
 * undo data, the arrays of the records, and what the records of the
 * transaction at the cursor need.
 */
struct emitter {
    /* The undo data of the block: the outputs that its inputs spend, in
     * the order of the inputs. It shares the refusal of the block. */
    struct cursor undo;
    /* 0 for a block with no undo record, which must have a coinbase
     * only: nothing is then read from the undo data */
    int has_undo;
    struct haskoin_indexer_scan_records *out;
    /* writes the keys of the records */
    struct haskoin_indexer_sha256_pair *hashes;
    /* enum haskoin_indexer_scan_address_kinds */
    uint32_t kinds;
    /* the height of the block */
    uint32_t height;
    /* the number of the transaction at the cursor */
    uint32_t tx;
    /* the count of the outputs of the block before the transaction at the
     * cursor */
    uint32_t first_output;
    /* The transaction at the cursor is the first of its block: its input
     * spends nothing, and the undo data has no entry for it. */
    int coinbase;
    /* the sum of the amounts that the transaction at the cursor spends */
    uint64_t spent;
    /* the count of the history records of the transaction at the cursor */
    uint32_t history_count;
    /* The scripts of the last of them: script N at N modulo the length. The
     * records cannot be compared, as the walk ends before their keys are
     * written. */
    struct address_script last_scripts[HASKOIN_INDEXER_SCAN_REPEATS];
    /* the count of undo entries of a group, 0 for no group */
    uint32_t group_size;
    /* the first entry of the group of undo entries that the scan is in,
     * or NULL before the first */
    const uint8_t *group;
};

/* Whether an array with "count" records of "capacity" has room for one
 * more. Refuses the block when it has not: haskoin_indexer_scan_records
 * asks for the room of a whole block before it scans it, so this guards
 * against a mistake in that room, and nothing is ever written past a
 * capacity. */
static int has_room(struct cursor *c, size_t count, size_t capacity)
{
    if (count >= capacity)
        refuse(c, HASKOIN_INDEXER_SCAN_NO_ROOM, c->start);
    return ok(c);
}

/* Whether a script with an address is the one of one of the last history
 * records of the transaction at the cursor. */
static int is_repeat(const struct emitter *e, const uint8_t *script, size_t size)
{
    uint32_t end = e->history_count, from = 0;
    if (end > HASKOIN_INDEXER_SCAN_REPEATS)
        from = end - HASKOIN_INDEXER_SCAN_REPEATS;
    /* The last one first: most repeats are of the input before */
    for (uint32_t i = end; i > from; i--) {
        const struct address_script *last =
            &e->last_scripts[(i - 1) % HASKOIN_INDEXER_SCAN_REPEATS];
        if (last->size == size && memcmp(last->bytes, script, size) == 0)
            return 1;
    }
    return 0;
}

/* Keeps the script of a history record that the transaction at the cursor
 * just got, for is_repeat. */
static void keep_script(struct emitter *e, const uint8_t *script, size_t size)
{
    struct address_script *kept =
        &e->last_scripts[e->history_count++ % HASKOIN_INDEXER_SCAN_REPEATS];
    kept->size = size;
    memcpy(kept->bytes, script, size);
}

/*
 * Reads from the undo data the output that the input at "outpoint", of
 * index "input" in its transaction, spends (read_spent). Adds its amount
 * to the amounts that the transaction spends, and writes the spend record
 * of the input, and its history record when the output has an address and
 * the record is no repeat.
 */
static void emit_spend(struct emitter *e, const uint8_t *outpoint, uint32_t input)
{
    struct cursor *c = &e->undo;
    struct haskoin_indexer_scan_records *out = e->out;
    const uint8_t *start = c->at;

    struct spent_output spent;
    read_spent(c, &spent);

    if (spent.height == 0)
        refuse(c, HASKOIN_INDEXER_SCAN_UNDO_NO_HEIGHT, start);
    if (spent.height > e->height)
        refuse(c, HASKOIN_INDEXER_SCAN_UNDO_HEIGHT, start);
    if (spent.amount > UINT64_MAX - e->spent)
        refuse(c, HASKOIN_INDEXER_SCAN_UNDO_AMOUNT, start);
    if (!has_room(c, out->count.spends, out->capacity.spends))
        return;
    e->spent += spent.amount;

    struct haskoin_indexer_scan_spend *spend = &out->spends[out->count.spends++];
    write_big_endian(spend->height, spent.height, sizeof spend->height);
    memcpy(spend->id, outpoint, ID_PREFIX);
    write_big_endian(spend->output, little_endian(outpoint + HASH, 4),
                     sizeof spend->output);
    write_big_endian(spend->spender, e->tx, sizeof spend->spender);
    write_big_endian(spend->input, input, sizeof spend->input);

    if (spent_has_address(&spent, e->kinds) &&
        !is_repeat(e, spent.script, spent.size) &&
        has_room(c, out->count.histories, out->capacity.histories)) {
        struct haskoin_indexer_scan_history *history =
            &out->histories[out->count.histories++];
        add_key(e->hashes, spent.script, spent.size, history->key);
        keep_script(e, spent.script, spent.size);
        write_big_endian(history->tx, e->tx, sizeof history->tx);
    }
}

/* Writes the funding record of output "index" of the transaction at the
 * cursor, when its script has an address, with its index and the mark of
 * the tokens in its amount. The position of the output in its
 * block fits in 32 bits, as the count of the outputs of a block does. */
static void emit_funding(struct cursor *c, struct emitter *e, uint32_t index,
                         uint64_t amount, const uint8_t *script, size_t size)
{
    struct haskoin_indexer_scan_records *out = e->out;
    int found = find_address(&script, &size, e->kinds);
    if (found == HASKOIN_INDEXER_SCAN_NO_ADDRESS ||
        !has_room(c, out->count.fundings, out->capacity.fundings))
        return;
    if (found == HASKOIN_INDEXER_SCAN_TOKEN_ADDRESS)
        amount |= HASKOIN_INDEXER_SCAN_TOKEN_MARK;
    if (index < HASKOIN_INDEXER_SCAN_INDEXES)
        amount |= (uint64_t)(index + 1) << HASKOIN_INDEXER_SCAN_INDEX_SHIFT;
    struct haskoin_indexer_scan_funding *funding =
        &out->fundings[out->count.fundings++];
    add_key(e->hashes, script, size, funding->key);
    write_big_endian(funding->tx, e->tx, sizeof funding->tx);
    write_big_endian(funding->position, e->first_output + index,
                     sizeof funding->position);
    write_big_endian(funding->amount, amount, sizeof funding->amount);
}

/* Writes the place of a transaction that was scanned, whose id comes
 * later. "first_output" is the count of the outputs of its block before
 * it. */
static void emit_tx(struct cursor *c, struct emitter *e,
                    const struct haskoin_indexer_scan_tx *tx,
                    uint32_t first_output)
{
    struct haskoin_indexer_scan_records *out = e->out;
    if (!has_room(c, out->count.txs, out->capacity.txs))
        return;
    struct haskoin_indexer_scan_tx_place *place = &out->tx_places[out->count.txs];
    write_little_endian(place->offset, tx->offset, sizeof place->offset);
    write_little_endian(place->first_output, first_output,
                        sizeof place->first_output);
    out->count.txs++;
}

/* Writes the start of each of the last "count" ids that were written. */
static void emit_id_starts(struct haskoin_indexer_scan_records *out, uint32_t count)
{
    for (size_t i = out->count.txs - count; i < out->count.txs; i++)
        memcpy(out->tx_ids[i].prefix, out->whole_ids[i].id, ID_PREFIX);
}

/* Writes the group of undo entries that the emitter is in, if any: it
 * ends at the cursor of the undo data, which is at the first entry of the
 * next group or at the end of the undo data. */
static void emit_group(struct cursor *c, struct emitter *e)
{
    struct haskoin_indexer_scan_records *out = e->out;
    if (e->group == NULL || !has_room(c, out->count.groups, out->capacity.groups))
        return;
    struct haskoin_indexer_scan_undo_group *group =
        &out->undo_groups[out->count.groups++];
    write_little_endian(group->offset, distance(e->undo.start, e->group),
                        sizeof group->offset);
    write_little_endian(group->crc,
                        haskoin_indexer_crc32c(e->group, distance(e->group, e->undo.at)),
                        sizeof group->crc);
    e->group = NULL;
}

/* The transaction at "index" of its block starts a group of undo entries:
 * its entry, the one at index - 1, is the first of a group. Writes the
 * group before it, and starts the new one at the cursor of the undo
 * data. */
static void start_group(struct cursor *c, struct emitter *e, uint32_t index)
{
    if (e->group_size == 0 || index == 0 || (index - 1) % e->group_size != 0)
        return;
    emit_group(c, e);
    e->group = e->undo.at;
}

/* Adds to "fees" the fee of the transaction at "tx", which spends "spent"
 * and pays "paid": what it spends less what it pays. Refuses a
 * transaction that pays more than it spends, and fees that do not sum in
 * 64 bits. */
static void add_fee(struct cursor *c, const uint8_t *tx, uint64_t spent,
                    uint64_t paid, uint64_t *fees)
{
    if (paid > spent)
        refuse(c, HASKOIN_INDEXER_SCAN_NEGATIVE_FEE, tx);
    else if (spent - paid > UINT64_MAX - *fees)
        refuse(c, HASKOIN_INDEXER_SCAN_AMOUNT, tx);
    else
        *fees += spent - paid;
}

/* ---- A transaction ---- */

/*
 * Steps over the inputs of a transaction, their count first, and gives
 * the count. An input is an outpoint of 36 bytes, a script and a sequence
 * number of 4 bytes.
 *
 * With an emitter, and for a transaction that is not a coinbase, each
 * input takes the output that it spends from the entry of the transaction
 * in the undo data, which must have as many outputs as the transaction
 * has inputs. A count of 0 is not a list of inputs: it is the marker of
 * the extended format, or a transaction that is refused.
 */
static uint32_t skip_inputs(struct cursor *c, struct emitter *e)
{
    uint32_t count = read_compact_size(c);
    int spends = e != NULL && !e->coinbase && count > 0;
    if (spends) {
        const uint8_t *entry = e->undo.at;
        if (read_compact_size(&e->undo) != count)
            refuse(&e->undo, HASKOIN_INDEXER_SCAN_UNDO_INPUT_COUNT, entry);
    }
    for (uint32_t i = 0; i < count && ok(c); i++) {
        const uint8_t *outpoint = take(c, 36);
        uint32_t size;
        take_sized(c, &size);
        take(c, 4);
        if (spends && ok(c))
            emit_spend(e, outpoint, i);
    }
    return ok(c) ? count : 0;
}

/*
 * Steps over the outputs of a transaction, their count first, gives the
 * count and adds their amounts to "amount". An output is an amount of 8
 * bytes and a script.
 *
 * With an emitter, each output whose script has an address gets its
 * funding record.
 */
static uint32_t skip_outputs(struct cursor *c, uint64_t *amount,
                             struct emitter *e)
{
    uint32_t count = read_compact_size(c);
    for (uint32_t i = 0; i < count && ok(c); i++) {
        const uint8_t *start = c->at;
        uint64_t value = read_number(c, 8);
        if (value > UINT64_MAX - *amount)
            refuse(c, HASKOIN_INDEXER_SCAN_AMOUNT, start);
        else
            *amount += value;
        uint32_t size;
        const uint8_t *script = take_sized(c, &size);
        if (e != NULL && script != NULL)
            emit_funding(c, e, i, value, script, size);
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
        for (uint32_t j = 0; j < items && ok(c); j++) {
            uint32_t size;
            take_sized(c, &size);
        }
    }
    return found;
}

/*
 * Walks the transaction at the cursor, as UnserializeTransaction of
 * Bitcoin Core reads it, and finds its parts. Adds the amounts of its
 * outputs to "amount". With an emitter, also writes the records of its
 * inputs and of its outputs. Returns 1, or 0 after a refusal.
 *
 * A transaction is a version, the inputs, the outputs and a lock time.
 * In the extended format of BIP 144, the version is followed by a marker,
 * which is the byte 00 and reads as a count of no input, and by a byte of
 * flags. The inputs and the outputs then follow, and when the flags have
 * bit 0, a witness for each input comes before the lock time.
 */
static int walk_tx(struct cursor *c, struct tx_parts *parts, uint64_t *amount,
                   struct emitter *e)
{
    const uint8_t *start = c->at;
    take(c, 4);
    parts->start = start;
    parts->inputs = c->at;
    uint32_t input_count = skip_inputs(c, e);
    uint32_t output_count = 0;
    uint64_t flags = 0;
    parts->outputs = c->at;
    if (input_count == 0) {
        flags = read_number(c, 1);
        if (flags != 0) {
            parts->inputs = c->at;
            input_count = skip_inputs(c, e);
            parts->outputs = c->at;
            output_count = skip_outputs(c, amount, e);
        }
    } else {
        output_count = skip_outputs(c, amount, e);
    }
    parts->outputs_end = c->at;

    /* Bitcoin Core reads flags of 0 as a transaction with no input and no
     * output, and CheckTransaction refuses it, as it refuses one without
     * an output */
    if (input_count == 0)
        refuse(c, HASKOIN_INDEXER_SCAN_NO_INPUT, start);
    else if (output_count == 0)
        refuse(c, HASKOIN_INDEXER_SCAN_NO_OUTPUT, start);
    parts->witness = NULL;
    if (flags & 1) {
        parts->witness = c->at;
        if (!skip_witness(c, input_count))
            refuse(c, HASKOIN_INDEXER_SCAN_NO_WITNESS, parts->witness);
        flags ^= 1;
    }
    if (flags != 0)
        refuse(c, HASKOIN_INDEXER_SCAN_BAD_FLAGS, parts->inputs - 1);
    parts->lock_time = take(c, 4);
    parts->end = c->at;
    parts->input_count = input_count;
    parts->output_count = output_count;
    return ok(c);
}

int haskoin_indexer_scan_parts(struct cursor *c, struct tx_parts *parts,
                               uint64_t *amount)
{
    return walk_tx(c, parts, amount, NULL);
}

/* Scans the transaction at the cursor (walk_tx) and fills its record, but
 * its id. Returns 1, or 0 after a refusal. */
static int scan_tx(struct cursor *c, const uint8_t *block,
                   struct haskoin_indexer_scan_tx *tx, struct tx_parts *parts,
                   uint64_t *amount, struct emitter *e)
{
    if (!walk_tx(c, parts, amount, e))
        return 0;
    tx->offset = distance(block, parts->start);
    tx->size = distance(parts->start, parts->end);
    tx->base_size = parts_base_size(parts);
    tx->input_count = parts->input_count;
    tx->output_count = parts->output_count;
    return 1;
}

/* Gives the pair the id to write of a transaction: the double hash of the
 * transaction in the format without a witness, which is the bytes of the
 * block but the marker, the flags and the witness. */
static void add_id(struct haskoin_indexer_sha256_pair *hashes,
                   const struct tx_parts *parts, uint8_t id[HASH])
{
    struct haskoin_indexer_sha256_message message = {
        .first = {parts->start, 4},
        .middle = {parts->inputs, distance(parts->inputs, parts->outputs_end)},
        .last = {parts->lock_time, 4},
        .twice = 1,
        .out = id,
        .out_size = HASH};
    haskoin_indexer_sha256_pair_add(hashes, &message);
}

/* ---- The merkle root ---- */

/*
 * The merkle tree of a block, built in the memory of a few hashes, as the
 * count of ids can pass a million.
 *
 * A node of the tree is the double hash of its two children, and the
 * leaves are the ids. After "count" ids, pending[L] holds the root of a
 * whole subtree of 2^L ids for each bit L of "count" that is set, and the
 * other entries hold nothing. Adding an id is adding 1 to that binary
 * number, where a carry hashes two subtrees into one. A count of 32 bits
 * needs 32 entries.
 *
 * The parents of one level do not need each other, so a pair can hash them
 * two at once: the ids are taken 16 at a time, as a subtree whose root is
 * then added as one node. The few ids that are left are added alone.
 */
#define SUBTREE_LEVEL 4
#define SUBTREE (1 << SUBTREE_LEVEL)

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

/* Adds the root of the next 2^level ids of the block to the tree, whose
 * count of ids must be a multiple of 2^level. "node" is changed. A block
 * of fewer than 2^32 bytes has fewer than 2^32 transactions, so the level
 * stays below 32. */
static void merkle_add(struct merkle *m, uint8_t node[HASH], unsigned level)
{
    uint32_t added = (uint32_t)1 << level;
    for (; m->count >> level & 1; level++)
        merkle_join(m, m->pending[level], node);
    memcpy(m->pending[level], node, HASH);
    m->count += added;
}

/* Replaces nodes[0] with the root of the nodes, by levels. A parent is
 * written over nodes that are no longer needed: messages of one length end
 * in the order in which the pair got them. */
static void merkle_subtree(struct merkle *m,
                           struct haskoin_indexer_sha256_pair *hashes,
                           uint8_t nodes[SUBTREE][HASH])
{
    for (unsigned parents = SUBTREE / 2; parents > 0; parents /= 2) {
        for (unsigned i = 0; i < parents; i++) {
            const uint8_t *children = nodes[2 * i];
            m->mutated |= memcmp(children, children + HASH, HASH) == 0;
            struct haskoin_indexer_sha256_message message = {
                .middle = {children, 2 * HASH},
                .twice = 1,
                .out = nodes[i],
                .out_size = HASH};
            haskoin_indexer_sha256_pair_add(hashes, &message);
        }
        haskoin_indexer_sha256_pair_finish(hashes);
    }
}

/* Adds "count" ids to an empty tree. The first is at "ids", and each next
 * one "stride" bytes after. The pair must have no message. */
static void merkle_add_ids(struct merkle *m,
                           struct haskoin_indexer_sha256_pair *hashes,
                           const uint8_t *ids, size_t stride, uint32_t count)
{
    uint8_t nodes[SUBTREE][HASH];
    while (m->count < count) {
        uint32_t taken = count - m->count < SUBTREE ? 1 : SUBTREE;
        for (uint32_t i = 0; i < taken; i++, ids += stride)
            memcpy(nodes[i], ids, HASH);
        if (taken == SUBTREE)
            merkle_subtree(m, hashes, nodes);
        merkle_add(m, nodes[0], taken == SUBTREE ? SUBTREE_LEVEL : 0);
    }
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
 * one at least.
 *
 * For the scan of the ids, "txs" has room for that many records and there
 * is no emitter. For the scan with records, "txs" is NULL and the emitter
 * has the undo data of the block, an entry for each transaction but the
 * first, and "first_tx" is the number of the first transaction, with
 * numbers of 32 bits left for the others. The caller takes back the
 * records of a block that is refused.
 *
 * "hashes" is the pair of the hashes of the block. It can have a message
 * of the caller, whose hash is written when this returns: the pair then
 * has no message, also for a block that is refused.
 *
 * A block is a header of 80 bytes, the count of its transactions and the
 * transactions. The counts of the result fit in 32 bits: every input,
 * output and transaction that is counted was stepped over, and takes more
 * than one byte of a block of fewer than 2^32 bytes.
 */
static void scan_block(const uint8_t *block, uint32_t size, uint32_t tx_count,
                       struct haskoin_indexer_scan_tx *txs, struct emitter *e,
                       uint32_t first_tx,
                       struct haskoin_indexer_sha256_pair *hashes,
                       struct haskoin_indexer_scan_block *result)
{
    struct refusal refusal = {HASKOIN_INDEXER_SCAN_OK, 0};
    struct cursor c = {block,
                       block + size,
                       block,
                       HASKOIN_INDEXER_SCAN_TRUNCATED,
                       HASKOIN_INDEXER_SCAN_BAD_SIZE,
                       &refusal};
    struct merkle tree = {.count = 0, .mutated = 0};
    uint64_t amount = 0, minted = 0, fees = 0;
    uint32_t base_size, witness_tx_count = 0, input_count = 0, output_count = 0;

    take(&c, HEADER_SIZE);
    const uint8_t *count_start = c.at;
    uint32_t count = read_compact_size(&c);
    if (count != tx_count)
        refuse(&c, HASKOIN_INDEXER_SCAN_TX_COUNT, count_start);
    if (e != NULL) {
        e->undo.refusal = &refusal;
        const uint8_t *entries = e->undo.at;
        uint32_t entry_count = e->has_undo ? read_compact_size(&e->undo) : 0;
        if (entry_count != tx_count - 1)
            refuse(&e->undo, HASKOIN_INDEXER_SCAN_UNDO_TX_COUNT, entries);
    }
    base_size = distance(block, c.at);
    /* Where the ids go: in the whole ids of the records, or in "txs" */
    uint8_t *ids = e != NULL ? e->out->whole_ids[e->out->count.txs].id : txs->id;
    size_t stride = e != NULL ? sizeof *e->out->whole_ids : sizeof *txs;
    for (uint32_t i = 0; i < tx_count && ok(&c); i++) {
        struct haskoin_indexer_scan_tx scanned;
        struct haskoin_indexer_scan_tx *tx = txs != NULL ? &txs[i] : &scanned;
        struct tx_parts parts;
        uint64_t before = amount;
        if (e != NULL) {
            e->tx = first_tx + i;
            e->first_output = output_count;
            e->coinbase = i == 0;
            e->spent = 0;
            e->history_count = 0;
            start_group(&c, e, i);
        }
        if (!scan_tx(&c, block, tx, &parts, &amount, e))
            break;
        if (i == 0)
            minted = amount;
        if (e != NULL) {
            if (!e->coinbase)
                add_fee(&c, block + tx->offset, e->spent, amount - before,
                        &fees);
            emit_tx(&c, e, tx, output_count);
        }
        /* The scan with records has checked the room of the id */
        if (ok(&c))
            add_id(hashes, &parts, ids + i * stride);
        base_size += tx->base_size;
        witness_tx_count += tx->base_size != tx->size;
        input_count += tx->input_count;
        output_count += tx->output_count;
    }
    haskoin_indexer_sha256_pair_finish(hashes);
    if (c.at != c.end)
        refuse(&c, HASKOIN_INDEXER_SCAN_TRAILING, c.at);
    if (e != NULL && e->undo.at != e->undo.end)
        refuse(&e->undo, HASKOIN_INDEXER_SCAN_UNDO_TRAILING, e->undo.at);
    /* The last group ends with the undo data */
    if (e != NULL && ok(&c))
        emit_group(&c, e);
    if (!ok(&c)) {
        refuse_block(result, refusal.status, refusal.at);
        return;
    }

    if (e != NULL)
        emit_id_starts(e->out, tx_count);
    merkle_add_ids(&tree, hashes, ids, stride, tx_count);
    merkle_root(&tree, result->merkle_root);
    if (tree.mutated) {
        refuse_block(result, HASKOIN_INDEXER_SCAN_MUTATED, size);
        return;
    }
    result->amount = amount;
    result->minted = minted;
    result->fees = fees;
    result->base_size = base_size;
    result->tx_count = tx_count;
    result->witness_tx_count = witness_tx_count;
    result->input_count = input_count;
    result->output_count = output_count;
    result->spend_count = 0;
    result->funding_count = 0;
    result->history_count = 0;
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
    struct haskoin_indexer_sha256_pair hashes;
    haskoin_indexer_sha256_pair_init(&hashes);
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
                       txs + first, NULL, 0, &hashes, &blocks[i]);
        else
            refuse_block(&blocks[i], status, 0);
        refused += blocks[i].status != HASKOIN_INDEXER_SCAN_OK;
    }
    return refused;
}

uint32_t haskoin_indexer_scan_tx(const uint8_t *bytes, uint32_t size,
                                 struct haskoin_indexer_scan_tx *tx,
                                 uint32_t *stopped_at)
{
    *stopped_at = 0;
    /* Keeps a NULL buffer out of pointer arithmetic */
    if (size == 0)
        return HASKOIN_INDEXER_SCAN_TRUNCATED;
    struct refusal refusal = {HASKOIN_INDEXER_SCAN_OK, 0};
    struct cursor c = {bytes,
                       bytes + size,
                       bytes,
                       HASKOIN_INDEXER_SCAN_TRUNCATED,
                       HASKOIN_INDEXER_SCAN_BAD_SIZE,
                       &refusal};
    /* The amounts of the outputs, which must sum in 64 bits */
    uint64_t amount = 0;
    struct tx_parts parts;
    if (scan_tx(&c, bytes, tx, &parts, &amount, NULL)) {
        struct haskoin_indexer_sha256_pair hashes;
        haskoin_indexer_sha256_pair_init(&hashes);
        add_id(&hashes, &parts, tx->id);
        haskoin_indexer_sha256_pair_finish(&hashes);
    }
    if (ok(&c) && c.at != c.end)
        refuse(&c, HASKOIN_INDEXER_SCAN_TRAILING, c.at);
    *stopped_at = refusal.at;
    return refusal.status;
}

/* ---- The scan with records ---- */

void haskoin_indexer_scan_room(uint32_t block_size,
                               struct haskoin_indexer_scan_counts *room)
{
    room->txs = block_size / SMALLEST_TX;
    room->spends = block_size / SMALLEST_INPUT;
    room->fundings = block_size / SMALLEST_FUNDING;
    /* A history record is the one of an input */
    room->histories = block_size / SMALLEST_INPUT;
    /* A group has the entry of a transaction at least */
    room->groups = block_size / SMALLEST_TX;
}

/* Whether each array has the room left that a block of this size can
 * need. */
static int fits(const struct haskoin_indexer_scan_records *records,
                uint32_t block_size)
{
    struct haskoin_indexer_scan_counts room;
    haskoin_indexer_scan_room(block_size, &room);
    const struct haskoin_indexer_scan_counts *capacity = &records->capacity,
                                             *count = &records->count;
    /* A count is never above its capacity */
    return room.txs <= capacity->txs - count->txs &&
           room.spends <= capacity->spends - count->spends &&
           room.fundings <= capacity->fundings - count->fundings &&
           room.histories <= capacity->histories - count->histories &&
           room.groups <= capacity->groups - count->groups;
}

/* Why a job cannot be scanned in buffers of these sizes, or
 * HASKOIN_INDEXER_SCAN_OK. */
static uint32_t job_status(const struct haskoin_indexer_scan_job *job,
                           size_t block_size, size_t undo_size)
{
    uint32_t status = place_status(&job->block, block_size);
    if (status != HASKOIN_INDEXER_SCAN_OK)
        return status;
    /* A count that no block of this size has would ask for room that no
     * array has, and the scan of the file would never go past it */
    if (job->block.tx_count > job->block.size / SMALLEST_TX)
        return HASKOIN_INDEXER_SCAN_TX_COUNT;
    /* The largest number of 32 bits is kept free */
    if (job->block.tx_count > UINT32_MAX - job->first_tx)
        return HASKOIN_INDEXER_SCAN_TX_NUMBER;
    if (job->has_undo &&
        (job->undo_offset > undo_size ||
         undo_size - job->undo_offset < CHECKSUM_SIZE ||
         job->undo_size > undo_size - job->undo_offset - CHECKSUM_SIZE))
        return HASKOIN_INDEXER_SCAN_UNDO_OUTSIDE;
    return HASKOIN_INDEXER_SCAN_OK;
}

/* Gives the pair the checksum to compute of "size" bytes of undo data: the
 * double SHA-256 of the hash of the block before, then the undo data. */
static void add_checksum(struct haskoin_indexer_sha256_pair *hashes,
                         const uint8_t previous[HASH], const uint8_t *undo,
                         uint32_t size, uint8_t checksum[CHECKSUM_SIZE])
{
    struct haskoin_indexer_sha256_message message = {.first = {previous, HASH},
                                                     .middle = {undo, size},
                                                     .twice = 1,
                                                     .out = checksum,
                                                     .out_size = CHECKSUM_SIZE};
    haskoin_indexer_sha256_pair_add(hashes, &message);
}

/* Scans the block of a job that job_status accepted, with its undo
 * record, into arrays that have the room of the block left. A block that
 * is refused leaves the counts of the arrays as they were.
 *
 * The checksum of the undo record is hashed beside the ids and the keys,
 * so it is known only after the walk, which trusts no byte of the undo
 * data. A wrong checksum is then the reason that is given, whatever else
 * the walk refused. */
static void scan_job(const uint8_t *block_data, const uint8_t *undo_data,
                     const struct haskoin_indexer_scan_job *job,
                     uint32_t kinds, uint32_t group_size,
                     struct haskoin_indexer_scan_records *records,
                     struct haskoin_indexer_scan_block *result)
{
    const uint8_t *block = block_data + job->block.offset;
    /* A block with no undo record has undo data of no byte, at a place
     * that is never read */
    const uint8_t *undo = job->has_undo ? undo_data + job->undo_offset : block;
    uint32_t undo_size = job->has_undo ? job->undo_size : 0;
    uint8_t checksum[CHECKSUM_SIZE];
    struct haskoin_indexer_sha256_pair hashes;
    haskoin_indexer_sha256_pair_init(&hashes);
    if (job->has_undo)
        add_checksum(&hashes, job->previous, undo, undo_size, checksum);

    struct haskoin_indexer_scan_counts before = records->count;
    struct emitter e = {.undo = {undo,
                                 undo + undo_size,
                                 undo,
                                 HASKOIN_INDEXER_SCAN_UNDO_TRUNCATED,
                                 HASKOIN_INDEXER_SCAN_UNDO_BAD_NUMBER,
                                 NULL},
                        .has_undo = job->has_undo != 0,
                        .out = records,
                        .hashes = &hashes,
                        .kinds = kinds,
                        .height = job->height,
                        .group_size = group_size,
                        .group = NULL};
    scan_block(block, job->block.size, job->block.tx_count, NULL, &e,
               job->first_tx, &hashes, result);
    if (job->has_undo && memcmp(checksum, undo + undo_size, CHECKSUM_SIZE) != 0)
        refuse_block(result, HASKOIN_INDEXER_SCAN_UNDO_CHECKSUM, 0);
    if (result->status == HASKOIN_INDEXER_SCAN_OK &&
        memcmp(result->merkle_root, job->merkle_root, HASH) != 0)
        refuse_block(result, HASKOIN_INDEXER_SCAN_ROOT, job->block.size);
    if (result->status != HASKOIN_INDEXER_SCAN_OK) {
        records->count = before;
        return;
    }
    result->spend_count = (uint32_t)(records->count.spends - before.spends);
    result->funding_count = (uint32_t)(records->count.fundings - before.fundings);
    result->history_count = (uint32_t)(records->count.histories - before.histories);
}

size_t haskoin_indexer_scan_records(
    const uint8_t *block_data, size_t block_size,
    const uint8_t *undo_data, size_t undo_size,
    const struct haskoin_indexer_scan_job *jobs, size_t job_count,
    uint32_t kinds, uint32_t group_size,
    struct haskoin_indexer_scan_records *records,
    struct haskoin_indexer_scan_block *results)
{
    memset(&records->count, 0, sizeof records->count);
    for (size_t i = 0; i < job_count; i++) {
        uint32_t status = job_status(&jobs[i], block_size, undo_size);
        if (status == HASKOIN_INDEXER_SCAN_OK && !fits(records, jobs[i].block.size))
            status = HASKOIN_INDEXER_SCAN_NO_ROOM;
        if (status == HASKOIN_INDEXER_SCAN_OK)
            scan_job(block_data, undo_data, &jobs[i], kinds, group_size,
                     records, &results[i]);
        else
            refuse_block(&results[i], status, 0);
        /* The caller empties the arrays and gives this job again */
        if (results[i].status == HASKOIN_INDEXER_SCAN_NO_ROOM)
            return i;
    }
    return job_count;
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
