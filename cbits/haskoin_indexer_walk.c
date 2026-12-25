/*
 * The walk of a block read through REST, and of its spent outputs.
 * haskoin_indexer_walk.h says what it does, what it refuses and why.
 *
 * The walk follows the walk in Haskell that it replaces
 * (Haskoin.Indexer.Wallet.Rest.Reference) step by step, so that both
 * refuse the same bytes for the same reason. A place is a count of bytes
 * from the start of the buffer. Each read tests its bound first, in a
 * form that cannot overflow: a buffer has fewer than 2^32 bytes, and a
 * place is never past the end that it is tested against, but the start
 * of a transaction, which compact_at tests against its end first.
 */

#include <string.h>

#include "haskoin_indexer_sha256.h"
#include "haskoin_indexer_walk.h"

/* The layout that the Haskell binding reads and writes, field by field. */
_Static_assert(sizeof(struct haskoin_indexer_walk_output) == 32 &&
                   offsetof(struct haskoin_indexer_walk_output, script_at) == 8 &&
                   offsetof(struct haskoin_indexer_walk_output, script_size) == 12 &&
                   offsetof(struct haskoin_indexer_walk_output, key) == 16 &&
                   offsetof(struct haskoin_indexer_walk_output, found) == 28,
               "an output is 32 bytes with no gap");
_Static_assert(sizeof(struct haskoin_indexer_walk_input) == 40 &&
                   offsetof(struct haskoin_indexer_walk_input, outpoint_at) == 32,
               "an input is 40 bytes with no gap");

/* The largest size that Bitcoin Core reads as a compact size: MAX_SIZE. */
#define MAX_COMPACT_SIZE 0x02000000u

/* Bytes of the fields that the walk steps over. */
#define VERSION 4
/* the marker and the flag of a transaction with a witness (BIP 144) */
#define MARKER_AND_FLAG 2
#define OUTPOINT 36
#define SEQUENCE 4
#define AMOUNT 8

/* A little-endian number of "width" bytes, 8 at most, read byte by byte:
 * right for any byte order and any alignment. */
static uint64_t little_endian(const uint8_t *bytes, unsigned width)
{
    uint64_t number = 0;
    for (unsigned i = 0; i < width; i++)
        number |= (uint64_t)bytes[i] << (8 * i);
    return number;
}

/*
 * The compact size at "at", when it ends at "end" or before, is in its
 * shortest form and is not above MAX_SIZE: writes it to "number" and the
 * place after it to "next", and gives 1. Else gives 0 and writes nothing.
 * "next" may be "at" itself.
 */
static int compact_at(const uint8_t *bytes, size_t end, size_t at, size_t *number,
                      size_t *next)
{
    if (at >= end)
        return 0;
    unsigned width;
    uint64_t least;
    switch (bytes[at]) {
    case 0xfd:
        width = 2;
        least = 0xfd;
        break;
    case 0xfe:
        width = 4;
        least = 0x10000;
        break;
    case 0xff:
        width = 8;
        least = 0x100000000;
        break;
    default:
        *number = bytes[at];
        *next = at + 1;
        return 1;
    }
    if (end - at - 1 < width)
        return 0;
    uint64_t count = little_endian(bytes + at + 1, width);
    if (count < least || count > MAX_COMPACT_SIZE)
        return 0;
    *number = (size_t)count;
    *next = at + 1 + width;
    return 1;
}

/*
 * The output at "at", which must not be past "end": "end - at" is the
 * room left, and a place past the end would make it wrap. Every caller
 * gives a place that a compact_at or an output_at that passed gave, or a
 * sum that it tested against "end". When the output ends at "end" or
 * before, writes the place after it to "next", and its record to
 * "record" unless that is NULL, and gives 1. Else gives 0. The record is
 * copied whole, its padding of 0 too, so "record" needs no alignment. Its
 * key is 0 until "hashes" writes it.
 */
static int output_at(const uint8_t *bytes, size_t end, size_t at, uint32_t kinds,
                     struct haskoin_indexer_sha256_pair *hashes,
                     uint8_t *record, size_t *next)
{
    size_t size, script;
    if (end - at < AMOUNT || !compact_at(bytes, end, at + AMOUNT, &size, &script) ||
        size > end - script)
        return 0;
    if (record != NULL) {
        struct haskoin_indexer_walk_output output;
        memset(&output, 0, sizeof output);
        output.value = little_endian(bytes + at, AMOUNT);
        output.script_at = (uint32_t)script;
        output.script_size = (uint32_t)size;
        memcpy(record, &output, sizeof output);
        /* After the copy, which would write over a key that is there */
        record[offsetof(struct haskoin_indexer_walk_output, found)] =
            (uint8_t)haskoin_indexer_scan_add_address_key(
                hashes, bytes + script, size, kinds,
                record + offsetof(struct haskoin_indexer_walk_output, key));
    }
    *next = script + size;
    return 1;
}

/*
 * The one walk of the spent outputs: of their form alone when "hashes" is
 * NULL, or of their records too, whose keys it gives to that pair.
 * "counts" takes the count of the first "count_room" transactions.
 */
static uint32_t walk_spent(const uint8_t *bytes, size_t size, uint32_t kinds,
                           uint32_t *counts, size_t count_room,
                           struct haskoin_indexer_sha256_pair *hashes,
                           uint8_t *records, size_t stride, size_t record_room,
                           size_t *tx_count, size_t *output_count)
{
    *tx_count = 0;
    *output_count = 0;
    if (hashes != NULL && stride < sizeof(struct haskoin_indexer_walk_output))
        return HASKOIN_INDEXER_WALK_STRIDE;
    if (size > UINT32_MAX)
        return HASKOIN_INDEXER_WALK_TOO_LARGE;
    size_t txs, at;
    if (!compact_at(bytes, size, 0, &txs, &at))
        return HASKOIN_INDEXER_WALK_TX_COUNT_CUT;
    if (txs > size)
        return HASKOIN_INDEXER_WALK_TX_COUNT_TOO_LARGE;
    size_t written = 0;
    for (size_t tx = 0; tx < txs; tx++) {
        size_t outs;
        if (!compact_at(bytes, size, at, &outs, &at))
            return HASKOIN_INDEXER_WALK_SPENT_COUNT_CUT;
        if (tx < count_room)
            counts[tx] = (uint32_t)outs;
        for (size_t i = 0; i < outs; i++) {
            uint8_t *record = NULL;
            if (hashes != NULL) {
                if (written == record_room)
                    return HASKOIN_INDEXER_WALK_NO_ROOM;
                record = records + written * stride;
            }
            if (!output_at(bytes, size, at, kinds, hashes, record, &at))
                return HASKOIN_INDEXER_WALK_SPENT_CUT;
            written++;
        }
    }
    if (at != size)
        return HASKOIN_INDEXER_WALK_SPENT_AFTER;
    *tx_count = txs;
    *output_count = written;
    return HASKOIN_INDEXER_WALK_OK;
}

uint32_t haskoin_indexer_walk_spent_form(const uint8_t *bytes, size_t size,
                                         uint32_t *counts, size_t room,
                                         size_t *tx_count, size_t *output_count)
{
    return walk_spent(bytes, size, 0, counts, room, NULL, NULL, 0, 0, tx_count, output_count);
}

uint32_t haskoin_indexer_walk_spent_outputs(const uint8_t *bytes, size_t size,
                                            uint32_t kinds, uint8_t *records,
                                            size_t stride, size_t room)
{
    size_t tx_count, output_count;
    struct haskoin_indexer_sha256_pair hashes;
    haskoin_indexer_sha256_pair_init(&hashes);
    uint32_t status = walk_spent(bytes, size, kinds, NULL, 0, &hashes, records, stride,
                                 room, &tx_count, &output_count);
    haskoin_indexer_sha256_pair_finish(&hashes);
    return status;
}

/* Where the walk of a block writes: the arrays, their room, the count of
 * the records written so far, and the pair that writes their keys. */
struct written {
    struct haskoin_indexer_sha256_pair hashes;
    struct haskoin_indexer_walk_output *outputs;
    size_t output_room;
    size_t output_count;
    struct haskoin_indexer_walk_input *inputs;
    size_t input_room;
    size_t input_count;
};

/*
 * One transaction of the block, which ends at "end": its count of inputs,
 * each input, whose outpoint it places when the transaction spends
 * outputs, its count of outputs, and each output. "start" may be past
 * "end", which compact_at refuses; every place after it comes from a
 * compact_at that passed or is a sum tested against "end", so the room
 * "end - at" of an input and of an output never wraps.
 */
static uint32_t walk_tx(const uint8_t *bytes, size_t end,
                        const struct haskoin_indexer_scan_tx *tx, size_t start,
                        int spends, uint32_t kinds, struct written *w)
{
    size_t count, at;
    if (!compact_at(bytes, end, start, &count, &at))
        return HASKOIN_INDEXER_WALK_INPUT_COUNT_CUT;
    if (count != tx->input_count)
        return HASKOIN_INDEXER_WALK_INPUT_COUNT;
    if (spends && count > w->input_room - w->input_count)
        return HASKOIN_INDEXER_WALK_INPUT_ROOM;
    for (size_t i = 0; i < count; i++) {
        size_t size, script;
        if (end - at < OUTPOINT ||
            !compact_at(bytes, end, at + OUTPOINT, &size, &script) ||
            size > end - script || SEQUENCE > end - script - size)
            return HASKOIN_INDEXER_WALK_INPUT_CUT;
        if (spends) {
            struct haskoin_indexer_walk_input *input = &w->inputs[w->input_count++];
            input->outpoint_at = (uint32_t)at;
            input->zero = 0;
        }
        at = script + size + SEQUENCE;
    }
    if (!compact_at(bytes, end, at, &count, &at) || count != tx->output_count)
        return HASKOIN_INDEXER_WALK_OUTPUT_COUNT;
    if (count > w->output_room - w->output_count)
        return HASKOIN_INDEXER_WALK_NO_ROOM;
    for (size_t i = 0; i < count; i++) {
        uint8_t *record = (uint8_t *)&w->outputs[w->output_count];
        if (!output_at(bytes, end, at, kinds, &w->hashes, record, &at))
            return HASKOIN_INDEXER_WALK_OUTPUT_CUT;
        w->output_count++;
    }
    return HASKOIN_INDEXER_WALK_OK;
}

uint32_t haskoin_indexer_walk_block(
    const uint8_t *bytes, size_t size, const struct haskoin_indexer_scan_tx *txs,
    size_t tx_count, uint32_t kinds, struct haskoin_indexer_walk_output *outputs,
    size_t output_room, struct haskoin_indexer_walk_input *inputs, size_t input_room,
    size_t *refused_tx)
{
    *refused_tx = 0;
    if (size > UINT32_MAX)
        return HASKOIN_INDEXER_WALK_TOO_LARGE;
    struct written w;
    haskoin_indexer_sha256_pair_init(&w.hashes);
    w.outputs = outputs;
    w.output_room = output_room;
    w.output_count = 0;
    w.inputs = inputs;
    w.input_room = input_room;
    w.input_count = 0;
    for (size_t at = 0; at < tx_count; at++) {
        const struct haskoin_indexer_scan_tx *tx = &txs[at];
        /* The record of a scan of other bytes may reach past these */
        size_t end = (size_t)tx->offset + tx->size;
        if (end > size)
            end = size;
        size_t start = (size_t)tx->offset + VERSION;
        if (tx->size != tx->base_size)
            start += MARKER_AND_FLAG;
        uint32_t status = walk_tx(bytes, end, tx, start, at > 0, kinds, &w);
        if (status != HASKOIN_INDEXER_WALK_OK) {
            *refused_tx = at;
            return status;
        }
    }
    haskoin_indexer_sha256_pair_finish(&w.hashes);
    return HASKOIN_INDEXER_WALK_OK;
}
