/*
 * A settled transaction by its id. haskoin_indexer_fetch.h says why and how
 * to use it.
 */

#include <string.h>

#include "haskoin_indexer_crc32c.h"
#include "haskoin_indexer_fetch.h"
#include "haskoin_indexer_files.h"

#define UNDECIDED HASKOIN_INDEXER_FETCH_UNDECIDED
#define ABSENT HASKOIN_INDEXER_FETCH_ABSENT
#define DONE HASKOIN_INDEXER_FETCH_DONE
#define FULL HASKOIN_INDEXER_FETCH_FULL
#define BYTES HASKOIN_INDEXER_FETCH_BYTES
#define OUTPUTS HASKOIN_INDEXER_FETCH_OUTPUTS

/* The ids that one read takes: a page of the system. */
#define NEAR_IDS 128

typedef struct haskoin_indexer_fetch_index index_t;
typedef struct haskoin_indexer_fetch_place place_t;

_Static_assert(sizeof(void *) == 8 && sizeof(index_t) == 29 * 8 &&
                   offsetof(index_t, blocks) == 8 * 8 &&
                   offsetof(index_t, block_count) == 12 * 8 &&
                   offsetof(index_t, txs) == 19 * 8 &&
                   offsetof(index_t, read) == 23 * 8 &&
                   offsetof(index_t, rules) == 25 * 8,
               "the binding writes an index as 29 words");
_Static_assert(sizeof(place_t) == 25 * 8 && offsetof(place_t, cold_count) == 12 * 8,
               "the binding reads 25 words");

/* Reads bytes of a file, all of them or not at all: those that are not in
 * memory are noted in the place. */
static int read_all(const index_t *index, place_t *place, int64_t file,
                    void *out, size_t size, uint64_t at)
{
    int64_t got = index->read((int)file, out, size, at);
    if (got == (int64_t)size)
        return 1;
    if (place->cold_count < HASKOIN_INDEXER_FETCH_COLD_READS)
        place->cold_count += (uint64_t)haskoin_indexer_cold_note(
            &place->cold[place->cold_count], index->read, got, file, at, size);
    return 0;
}

/* What a call that found no answer gives. */
static int unanswered(const place_t *place)
{
    return place->cold_count > 0 ? HASKOIN_INDEXER_FETCH_COLD : UNDECIDED;
}

/* The same from a file of the node, unmasked. */
static int read_node(const index_t *index, place_t *place, int file,
                     uint8_t *out, size_t size, uint64_t at)
{
    if (!read_all(index, place, file, out, size, at))
        return 0;
    haskoin_indexer_scan_unmask(out, size, index->key, at);
    return 1;
}

/* The number of the one settled transaction whose id starts as this one:
 * DONE, ABSENT, COLD, or UNDECIDED for several. */
static int number_of(const index_t *index, const uint8_t *id, place_t *place,
                     uint32_t *number)
{
    int found = 0;
    for (int kind = 0; kind < 2; kind++) {
        const struct haskoin_indexer_fetch_ids *ids = &index->ids[kind];
        uint32_t numbers[1];
        if (ids->file < 0)
            continue;
        int count = haskoin_indexer_lookup_ids(
            ids->keys, ids->blocks, ids->end, index->read, (int)ids->file, id,
            numbers, 1, &place->cold[place->cold_count]);
        if (count == HASKOIN_INDEXER_COLD) {
            /* The other file is asked too: both are then read at once */
            place->cold_count++;
            continue;
        }
        if (count < 0 || (found += count) > 1)
            return UNDECIDED;
        if (count == 1)
            *number = numbers[0];
    }
    return place->cold_count > 0 ? HASKOIN_INDEXER_FETCH_COLD
           : found == 1          ? DONE
                                 : ABSENT;
}

/* The height of the block of a settled transaction: heightOfTx of
 * Haskoin.Indexer.Files.Blocks. 0 when the tables have none. */
static int height_of(const index_t *index, uint32_t number, uint64_t *height)
{
    uint64_t run = number >> index->run_bits;
    if (run + 1 >= index->run_count)
        return 0;
    uint64_t low = index->runs[run], high = (uint64_t)index->runs[run + 1] + 1;
    if (high > index->block_count || low >= high)
        return 0;
    while (high - low > 1) {
        uint64_t middle = low + (high - low) / 2;
        if (index->first_txs[middle] <= number)
            low = middle;
        else
            high = middle;
    }
    *height = low;
    return 1;
}

int haskoin_indexer_fetch_place(const index_t *index, const uint8_t id[HASH],
                                place_t *place)
{
    uint32_t number = 0;
    place->cold_count = 0;
    int found = number_of(index, id, place, &number);
    if (found != DONE)
        return found;
    if (number >= index->tx_count || !height_of(index, number, &place->height))
        return UNDECIDED;
    const struct files_block block =
        files_block_at(index->blocks + place->height * FILES_BLOCK);
    if (number < block.first_tx || number - block.first_tx >= block.tx_count)
        return UNDECIDED;
    uint32_t position = number - block.first_tx;

    /* The record of the next transaction of the block says where this one
     * ends, and the block itself for its last one */
    int last = position + 1 == block.tx_count;
    uint8_t records[2 * FILES_TX];
    if (!read_all(index, place, index->txs, records,
                  last ? FILES_TX : 2 * FILES_TX, (uint64_t)number * FILES_TX))
        return unanswered(place);
    struct files_tx start = files_tx_at(records);
    struct files_tx end = {block.block.size, block.output_count};
    if (!last)
        end = files_tx_at(records + FILES_TX);
    if (start.offset >= end.offset || end.offset > block.block.size ||
        start.first_output >= end.first_output)
        return UNDECIDED;

    place->outputs = end.first_output - start.first_output;
    place->first_output = block.first_output + start.first_output;
    place->block_file = block.block.file;
    place->offset = (uint64_t)block.block.offset + start.offset;
    place->size = end.offset - start.offset;
    place->undo_file = block.undo.file;
    place->undo_offset = block.undo.offset;
    place->undo_size = position == 0 ? 0 : block.undo.size;
    place->position = position;
    /* The path in Haskell says that the table of blocks lacks undo data */
    return position > 0 && block.undo.size == 0 ? UNDECIDED : DONE;
}

/* Reads a transaction into memory of its size, and checks that it is the
 * one of the id, with the outputs that the index gives it. */
static int read_tx(const index_t *index, const uint8_t id[HASH],
                   place_t *place, int file, uint8_t *out,
                   struct haskoin_indexer_scan_tx *tx)
{
    uint32_t stopped_at;
    return read_node(index, place, file, out, place->size, place->offset) &&
           haskoin_indexer_scan_tx(out, (uint32_t)place->size, tx,
                                   &stopped_at) == HASKOIN_INDEXER_SCAN_OK &&
           tx->output_count == place->outputs && memcmp(tx->id, id, HASH) == 0;
}

int haskoin_indexer_fetch_raw(const index_t *index, const uint8_t id[HASH],
                              place_t *place, int block_file, uint8_t *out)
{
    struct haskoin_indexer_scan_tx tx;
    place->cold_count = 0;
    return read_tx(index, id, place, block_file, out, &tx) ? DONE
                                                           : unanswered(place);
}

/* Reads the group of undo entries of a transaction that is not a coinbase
 * into "group", of BYTES, checks its CRC, and gives where the entry of the
 * transaction starts in it and where the group ends: groupEntry of
 * Haskoin.Indexer.Settled.FullTxs. */
static int read_undo(const index_t *index, place_t *place, int file,
                     uint8_t *group, uint32_t bounds[2])
{
    const struct files_block block =
        files_block_at(index->blocks + place->height * FILES_BLOCK);
    if (index->group_size == 0)
        return 0;
    uint64_t rank = (place->position - 1) % index->group_size;
    uint64_t in_block = (place->position - 1) / index->group_size;
    int last = in_block == (block.tx_count - 2) / index->group_size;
    uint64_t number = index->first_groups[place->height] + in_block;
    size_t wanted = last ? 1 : 2;
    uint8_t records[2 * FILES_UNDO_GROUP];
    if (number + wanted > index->group_count ||
        !read_all(index, place, index->undo_groups, records,
                  wanted * FILES_UNDO_GROUP, number * FILES_UNDO_GROUP))
        return 0;
    struct files_undo_group start = files_undo_group_at(records);
    uint64_t end = last ? place->undo_size
                        : files_undo_group_at(records + FILES_UNDO_GROUP).offset;
    /* The undo data starts with the count of its entries */
    if (start.offset == 0 || start.offset >= end || end > place->undo_size ||
        end - start.offset > BYTES)
        return 0;
    uint32_t size = (uint32_t)(end - start.offset);
    if (!read_node(index, place, file, group, size,
                   place->undo_offset + start.offset) ||
        haskoin_indexer_crc32c(group, size) != start.crc)
        return 0;

    struct refusal refusal = {HASKOIN_INDEXER_SCAN_OK, 0};
    struct cursor c = {group, group + size, group, HASKOIN_INDEXER_SCAN_TRUNCATED,
                       HASKOIN_INDEXER_SCAN_BAD_SIZE, &refusal};
    for (; rank > 0; rank--) {
        struct spent_output spent;
        for (uint32_t left = read_compact_size(&c); left > 0 && ok(&c); left--)
            read_spent(&c, &spent);
    }
    bounds[0] = distance(group, c.at);
    bounds[1] = size;
    return ok(&c);
}

/* The records of the table of ids that a call holds: those of numbers that
 * follow each other. */
struct near_ids {
    uint32_t first;
    uint32_t count;
    uint8_t ids[NEAR_IDS * FILES_ID];
};

/* Reads the ids of the first of "count" spenders, and of those after it
 * whose numbers are so near that one read takes all: the spenders of a
 * transaction are often transactions of one block. */
static int read_near(const index_t *index, place_t *place,
                     const struct files_spender *spenders, uint32_t count,
                     struct near_ids *near)
{
    uint32_t low = spenders[0].tx, high = low;
    for (uint32_t i = 1; i < count; i++) {
        uint32_t tx = spenders[i].tx;
        if (tx >= index->tx_count)
            continue;
        uint32_t lowest = tx < low ? tx : low, highest = tx > high ? tx : high;
        if (highest - lowest >= NEAR_IDS)
            break;
        low = lowest;
        high = highest;
    }
    near->first = low;
    near->count = high - low + 1;
    return read_all(index, place, index->tx_ids, near->ids,
                    (size_t)near->count * FILES_ID, (uint64_t)low * FILES_ID);
}

/* The settled spenders of the outputs of a transaction, with their ids. Goes
 * on after ids that are not in memory, to note all of them. */
static int read_spenders(const index_t *index, place_t *place,
                         struct haskoin_indexer_json_spender *out)
{
    uint8_t records[OUTPUTS * FILES_SPENDER];
    struct files_spender spenders[OUTPUTS];
    uint32_t count = (uint32_t)place->outputs;
    if (place->first_output > index->output_count ||
        count > index->output_count - place->first_output ||
        !read_all(index, place, index->spenders, records,
                  count * FILES_SPENDER, place->first_output * FILES_SPENDER))
        return 0;
    for (uint32_t i = 0; i < count; i++)
        spenders[i] = files_spender_at(records + i * FILES_SPENDER);

    struct near_ids near;
    int all = 1;
    near.first = near.count = 0;
    for (uint32_t i = 0; i < count; i++) {
        uint32_t tx = spenders[i].tx;
        out[i].spent = tx < index->tx_count;
        if (!out[i].spent)
            continue;
        if (tx < near.first || tx - near.first >= near.count)
            all &= read_near(index, place, spenders + i, count - i, &near);
        if (!all && (place->cold_count == 0 ||
                     place->cold_count == HASKOIN_INDEXER_FETCH_COLD_READS))
            return 0;
        if (!all)
            continue;
        memcpy(out[i].id, near.ids + (size_t)(tx - near.first) * FILES_ID, FILES_ID);
        out[i].input = spenders[i].input;
    }
    return all;
}

int haskoin_indexer_fetch_json(const index_t *index, const uint8_t id[HASH],
                               place_t *place, int block_file, int undo_file,
                               uint8_t *out, uint64_t capacity)
{
    uint8_t bytes[BYTES], undo[BYTES];
    struct haskoin_indexer_scan_tx tx;
    struct haskoin_indexer_json_spender spenders[OUTPUTS];
    uint32_t entry[2] = {0, 0};
    place->cold_count = 0;
    if (place->size > BYTES || place->outputs > OUTPUTS)
        return UNDECIDED;
    /* All three, so that their cold reads are noted together */
    int read = read_tx(index, id, place, block_file, bytes, &tx);
    read &= place->position == 0 || read_undo(index, place, undo_file, undo, entry);
    read &= read_spenders(index, place, spenders);
    if (!read)
        return unanswered(place);

    const uint32_t first_outputs[2] = {0, tx.output_count};
    const struct haskoin_indexer_json_run run = {
        .bytes = bytes,
        .size = place->size,
        .undo = undo,
        .undo_size = entry[1],
        .txs = &tx,
        .undo_starts = entry,
        .first_outputs = first_outputs,
        .spenders = spenders,
        .count = 1,
        .first_position = (uint32_t)place->position,
        .height = (uint32_t)place->height,
        .time = files_block_at(index->blocks + place->height * FILES_BLOCK).time,
    };
    struct haskoin_indexer_json_progress progress = {.used = place->used};
    uint32_t status = haskoin_indexer_json_write(&index->rules, &run, 1, out,
                                                 capacity, &progress);
    place->used = progress.used;
    place->needed = progress.needed;
    return status == HASKOIN_INDEXER_JSON_DONE   ? DONE
           : status == HASKOIN_INDEXER_JSON_FULL ? FULL
                                                 : UNDECIDED;
}
