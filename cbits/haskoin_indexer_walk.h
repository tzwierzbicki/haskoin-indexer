/*
 * The walk of a block that wallet mode read through the REST interface of
 * its node: the record of each output of the block, the place of the
 * outpoint of each input, and the record of each output that the block
 * spends, from the answer of /rest/spenttxouts.
 *
 * Why: wallet mode needs, for each output of a block and for each output
 * that the block spends, its amount, the place of its script field and its
 * address key. A walk in Haskell, which called the scanner kernel once
 * for the key of each script, took 108 ns and allocated about 1 kB for
 * each output or input of a block of Bitcoin mainnet. These functions
 * walk a whole block, or all its spent outputs, in one call, and compute
 * the keys with haskoin_indexer_scan_add_address_key, by the rules of the
 * whole index. They allocate nothing, and took 48 ns for each output or
 * input, 36 of which were the SHA-256 of the script for its key, before
 * they hashed two scripts at once (docs/design/wallet/rest.md).
 *
 * Haskoin.Indexer.Wallet.Rest.Block is the binding. The walk in Haskell
 * that they replace is Haskoin.Indexer.Wallet.Rest.Reference: the tests
 * demand the same records and the same refusals from both.
 *
 * What is trusted. The scanner has checked the bytes of the block, and
 * the merkle root of their ids, before the walk, and gives the place, the
 * sizes and the counts of each transaction. Nothing has checked the spent
 * outputs. So no function reads outside the bytes that it is given or
 * writes outside the room of the arrays that it is given, whatever the
 * bytes and the records of the transactions are: each tests a bound
 * before it reads, as the walk in Haskell does. A refusal says why, in
 * the order of the walk in Haskell, which the binding gives the same
 * words.
 *
 * The forms. A compact size is read as ReadCompactSize of Bitcoin Core
 * reads it: refused when it is not in its shortest form or is above
 * 33,554,432 (MAX_SIZE). An output, in a transaction and in the spent
 * outputs alike, is its amount in 8 bytes, least significant first, then
 * its script field, a compact size and its bytes. The answer of
 * /rest/spenttxouts is a compact size, the count of the transactions of
 * the block, then for each, coinbase included, the count of its spent
 * outputs and the outputs (test/data/rest/README.md).
 *
 * A place in a record has 4 bytes, so the bytes of a block and of the
 * spent outputs must have fewer than 2^32: more are refused before any
 * read (HASKOIN_INDEXER_WALK_TOO_LARGE).
 *
 * Several threads can walk at once, each with arrays of its own. No
 * function keeps a state or allocates.
 */

#ifndef HASKOIN_INDEXER_WALK_H
#define HASKOIN_INDEXER_WALK_H

#include <stddef.h>
#include <stdint.h>

#include "haskoin_indexer_scan.h"

/*
 * An output: of a transaction of the block, or one that an input of the
 * block spends. 32 bytes, with no gap between the fields: the layout of
 * the Storable instance of BlockOutput, which other code of wallet mode
 * reads byte by byte.
 */
struct haskoin_indexer_walk_output {
    /* the amount, in satoshis */
    uint64_t value;
    /* the place of the script field in the bytes that it was read from:
     * of the block, or of the spent outputs */
    uint32_t script_at;
    /* the size of the script field, token prefix included */
    uint32_t script_size;
    /* the address key of the script, or 12 bytes of 0 when it has none */
    uint8_t key[HASKOIN_INDEXER_SCAN_ADDRESS_KEY];
    /* what haskoin_indexer_scan_address_key gave: enum
     * haskoin_indexer_scan_address_found */
    uint8_t found;
    /* 0 */
    uint8_t zero[3];
};

/*
 * An input after the coinbase. 40 bytes, with no gap: the layout of the
 * Storable instance of BlockInput.
 */
struct haskoin_indexer_walk_input {
    /* the output that it spends */
    struct haskoin_indexer_walk_output spent;
    /* the place of its outpoint, 36 bytes, in the bytes of the block */
    uint32_t outpoint_at;
    /* 0 */
    uint32_t zero;
};

/*
 * Why a walk stops. Each of the walk in Haskell has its own words, which
 * the binding gives: they are in the comments.
 */
enum haskoin_indexer_walk_refusal {
    HASKOIN_INDEXER_WALK_OK = 0,
    /* Of the spent outputs: "the bytes end inside the count of
     * transactions" */
    HASKOIN_INDEXER_WALK_TX_COUNT_CUT = 1,
    /* "more transactions than bytes" */
    HASKOIN_INDEXER_WALK_TX_COUNT_TOO_LARGE = 2,
    /* "the bytes end inside a count of outputs" */
    HASKOIN_INDEXER_WALK_SPENT_COUNT_CUT = 3,
    /* "the bytes end inside an output" */
    HASKOIN_INDEXER_WALK_SPENT_CUT = 4,
    /* "bytes follow the last transaction" */
    HASKOIN_INDEXER_WALK_SPENT_AFTER = 5,
    /* Of a transaction of the block: "its count of inputs ends past
     * it" */
    HASKOIN_INDEXER_WALK_INPUT_COUNT_CUT = 6,
    /* "another count of inputs than the scan's" */
    HASKOIN_INDEXER_WALK_INPUT_COUNT = 7,
    /* "more inputs than spent outputs": the inputs after the coinbase
     * pass the room of the array of the inputs */
    HASKOIN_INDEXER_WALK_INPUT_ROOM = 8,
    /* "an input ends past it" */
    HASKOIN_INDEXER_WALK_INPUT_CUT = 9,
    /* "another count of outputs than the scan's" */
    HASKOIN_INDEXER_WALK_OUTPUT_COUNT = 10,
    /* "an output ends past it" */
    HASKOIN_INDEXER_WALK_OUTPUT_CUT = 11,
    /* Of both: "more outputs than the array holds". Never, when the room
     * is the count that the scan or the walk of the form gave. */
    HASKOIN_INDEXER_WALK_NO_ROOM = 12,
    /* "the bytes are 4 GiB or more" */
    HASKOIN_INDEXER_WALK_TOO_LARGE = 13,
    /* Of haskoin_indexer_walk_spent_outputs: a stride below the 32 bytes
     * of an output, whose records would overlap and pass the room. A
     * defect of the caller, not of the bytes: the binding raises an
     * error, and has no words for it. */
    HASKOIN_INDEXER_WALK_STRIDE = 14,
};

/*
 * Checks the form of the answer of /rest/spenttxouts, "size" bytes at
 * "bytes": a count of transactions not above the count of bytes, each
 * count of spent outputs, each output whole, and no byte after the last.
 * Computes no key.
 *
 * Writes the count of spent outputs of each of the first "room"
 * transactions to "counts", and gives the count of the transactions in
 * "tx_count" and of all the spent outputs in "output_count": with the
 * room of the transactions that the caller expects, one call gives all
 * that it needs, and a call with no room tells it the count to ask for.
 *
 * Gives HASKOIN_INDEXER_WALK_OK, or the first refusal of the spent
 * outputs, with both counts 0. "bytes" may be NULL when "size" is 0, and
 * "counts" when "room" is 0.
 */
uint32_t haskoin_indexer_walk_spent_form(const uint8_t *bytes, size_t size,
                                         uint32_t *counts, size_t room,
                                         size_t *tx_count,
                                         size_t *output_count);

/*
 * Writes the record of each spent output of the answer of
 * /rest/spenttxouts, with the address key of its script on a network of
 * these kinds (enum haskoin_indexer_scan_address_kinds), in the order of
 * the bytes: the first at "records", each next one "stride" bytes after.
 * Each record starts with a struct haskoin_indexer_walk_output, so the
 * stride is its size, or the size of a struct haskoin_indexer_walk_input
 * to fill the spent outputs of the inputs of a block; the rest of a
 * record is left as it is. Writes "room" records at most: "records" may
 * be NULL when "room" is 0. A stride below the size of a struct
 * haskoin_indexer_walk_output is refused before any read
 * (HASKOIN_INDEXER_WALK_STRIDE).
 *
 * The same walk as haskoin_indexer_walk_spent_form, with the same
 * refusals, and HASKOIN_INDEXER_WALK_NO_ROOM: call it on bytes that the
 * form accepted, with the room of the count that it gave.
 */
uint32_t haskoin_indexer_walk_spent_outputs(const uint8_t *bytes, size_t size,
                                            uint32_t kinds, uint8_t *records,
                                            size_t stride, size_t room);

/*
 * Walks the "tx_count" transactions of a block, "size" bytes at "bytes",
 * whose places, sizes and counts are the records of its scan, "txs"
 * (haskoin_indexer_scan_blocks). Writes the record of each output to
 * "outputs", in the order of the block, "output_room" at most, with the
 * address key of its script on a network of these kinds; and the place
 * of the outpoint of each input of each transaction but the first, the
 * coinbase, to the outpoint_at of "inputs", "input_room" at most. Leaves
 * the spent output of each input as it is, for
 * haskoin_indexer_walk_spent_outputs.
 *
 * The walk steps over the fields that the scan counted and checks no
 * more than the walk in Haskell: a count that ends past its transaction
 * or differs from the scan's, a field that ends past its transaction,
 * more inputs or outputs than the room. The end of a transaction is that
 * of its record, or the end of the bytes when that comes first.
 *
 * Gives HASKOIN_INDEXER_WALK_OK, or the first refusal of a transaction,
 * with its position in "refused_tx" (0 for TOO_LARGE).
 */
uint32_t haskoin_indexer_walk_block(
    const uint8_t *bytes, size_t size, const struct haskoin_indexer_scan_tx *txs,
    size_t tx_count, uint32_t kinds, struct haskoin_indexer_walk_output *outputs,
    size_t output_room, struct haskoin_indexer_walk_input *inputs,
    size_t input_room, size_t *refused_tx);

#endif
