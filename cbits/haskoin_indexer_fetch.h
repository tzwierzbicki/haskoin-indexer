/*
 * The fetch kernel of haskoin-indexer: a settled transaction by its id,
 * from the pages of the files that are in memory to the JSON or the raw
 * bytes of the answer.
 *
 * Why: a transaction of an answer takes about 7 reads that depend on each
 * other: its number in the file of ids, its place in txs.dat, its bytes in
 * the node's block file, the group of its undo entry in undo-groups.dat,
 * the group in the node's undo file, the spenders of its outputs in
 * spenders.dat, and their ids in ids.dat. Each read costs 0.4 us in the
 * system. In Haskell, each also took a buffer, a value for each record, and
 * a call: 11 us and 30 KiB of garbage a transaction, of which the JSON was
 * 1 us. Here the bytes are read into the stack of the call, and only the
 * answer leaves it.
 *
 * There are two calls, because the files of the node are not the index's:
 * Haskell keeps them open (Haskoin.Indexer.Node.OpenFiles). It does not
 * look whether one was deleted or replaced since: the checks below prove
 * the bytes that are read, whichever file they come from. The first call
 * finds where the transaction is and names the two files, Haskell opens
 * them, and the second call reads them. Between the two, Haskell also looks whether the
 * tip layer or the mempool spends an output of the transaction.
 *
 * What these functions do not decide. They make every check that the path
 * in Haskell makes on what it reads (Haskoin.Indexer.Settled.Txs and
 * Haskoin.Indexer.Settled.FullTxs): the places inside their block, the
 * bytes one whole transaction with the id asked and the count of outputs of
 * the index, the CRC of the undo group, an undo entry of one output for
 * each input. Whatever fails one, a file system that cannot say what is in
 * memory, two transactions with the same start of id, a transaction larger
 * than the bounds below, and one that the writer of the JSON leaves to the
 * encoder all give HASKOIN_INDEXER_FETCH_UNDECIDED. The path in Haskell then
 * answers, and it names what is damaged.
 *
 * A page that is not in memory gives HASKOIN_INDEXER_FETCH_COLD, with the
 * reads noted in the place: the caller waits for them with those of other
 * transactions, and calls again (haskoin_indexer_cold.h). The second call
 * notes together all the reads that do not depend on each other: with
 * nothing in memory, a transaction takes 4 waits for its 7 reads.
 *
 * So a call never waits for a drive, and takes 1 to 6 us, some tens at the
 * bounds: Haskell calls these functions "unsafe". No number read from a
 * file is used before it is compared with a bound. No function allocates
 * memory or keeps a state; the stack of a call is below 48 KiB.
 *
 * Haskoin.Indexer.Kernel.Fetch is the Haskell binding.
 */

#ifndef HASKOIN_INDEXER_FETCH_H
#define HASKOIN_INDEXER_FETCH_H

#include <stddef.h>
#include <stdint.h>

#include "haskoin_indexer_json.h"
#include "haskoin_indexer_lookup.h"

/* The largest transaction and the largest group of undo entries that are
 * made JSON here, in bytes, and the most outputs: of the transactions of
 * testnet4, 1 in 200 is above one of them. */
#define HASKOIN_INDEXER_FETCH_BYTES 16384
#define HASKOIN_INDEXER_FETCH_OUTPUTS 128

/* The most cold reads that a call notes: the transaction, the record of its
 * undo group and its spenders; or the undo group and the ids of its
 * spenders, which most often lie in few places. */
#define HASKOIN_INDEXER_FETCH_COLD_READS 4

/* A sorted file of ids, as haskoin_indexer_lookup_ids takes it. */
struct haskoin_indexer_fetch_ids {
    const uint8_t *keys;
    uint64_t blocks;
    uint64_t end;
    /* below 0 when there is no such file */
    int64_t file;
};

/* An open index: what a fetch reads, all of it words of 8 bytes. The
 * memory and the descriptors are the caller's, and stay while a call
 * runs. */
struct haskoin_indexer_fetch_index {
    /* the base file of ids, and the recent one */
    struct haskoin_indexer_fetch_ids ids[2];
    /* blocks.dat in memory, whole records */
    const uint8_t *blocks;
    /* the number of the first transaction of each block */
    const uint32_t *first_txs;
    /* Where the search for the block of a transaction starts: the height
     * of the block of the first number of each run of 2^run_bits numbers,
     * then the last height (Haskoin.Indexer.Files.Blocks) */
    const uint32_t *runs;
    /* the number of the first undo group of each block */
    const uint32_t *first_groups;
    uint64_t block_count;
    /* of the array "runs" */
    uint64_t run_count;
    uint64_t run_bits;
    /* the settled transactions, outputs and undo groups */
    uint64_t tx_count;
    uint64_t output_count;
    uint64_t group_count;
    /* the entries of an undo group */
    uint64_t group_size;
    /* the descriptors of the flat files */
    int64_t txs;
    int64_t tx_ids;
    int64_t spenders;
    int64_t undo_groups;
    /* the read of all these files, from memory only */
    haskoin_indexer_lookup_read read;
    /* the key of xor.dat, zeros for none */
    uint8_t key[HASKOIN_INDEXER_SCAN_KEY];
    /* how the network writes its addresses */
    struct haskoin_indexer_json_rules rules;
};

/* Where a transaction is: words of 8 bytes. */
struct haskoin_indexer_fetch_place {
    /* the count of its outputs, and the number of the first */
    uint64_t outputs;
    uint64_t first_output;
    /* its place in a block file of the node */
    uint64_t block_file;
    uint64_t offset;
    uint64_t size;
    /* The undo data of its block in an undo file of the node. A size of 0
     * for a coinbase, which spends nothing: no file is then to open. */
    uint64_t undo_file;
    uint64_t undo_offset;
    uint64_t undo_size;
    /* its block, and its index in it */
    uint64_t height;
    uint64_t position;
    /* in and out of haskoin_indexer_fetch_json: the bytes of the buffer
     * that are taken. */
    uint64_t used;
    /* out of haskoin_indexer_fetch_json, after FULL: the bytes that the
     * JSON may need */
    uint64_t needed;
    /* after COLD: the reads whose bytes are not in memory. Those that find
     * no room here are noted by the next call. */
    uint64_t cold_count;
    struct haskoin_indexer_cold_read cold[HASKOIN_INDEXER_FETCH_COLD_READS];
};

/* What a call answers. */
enum haskoin_indexer_fetch_status {
    HASKOIN_INDEXER_FETCH_COLD = HASKOIN_INDEXER_COLD,
    HASKOIN_INDEXER_FETCH_UNDECIDED = -1,
    /* no settled transaction has the id */
    HASKOIN_INDEXER_FETCH_ABSENT = 0,
    HASKOIN_INDEXER_FETCH_DONE = 1,
    /* the buffer has less room left than the JSON may need */
    HASKOIN_INDEXER_FETCH_FULL = 2,
};

/* Finds where the settled transaction of an id is: UNDECIDED, COLD, ABSENT,
 * or DONE with "place" filled up to the position. That it has the whole
 * id is checked by the two functions below, on its bytes. */
int haskoin_indexer_fetch_place(
    const struct haskoin_indexer_fetch_index *index,
    const uint8_t id[HASKOIN_INDEXER_SCAN_HASH],
    struct haskoin_indexer_fetch_place *place);

/* Reads the transaction of an id at its place, from the open block file,
 * into "out", which has room for its size: DONE, COLD or UNDECIDED. */
int haskoin_indexer_fetch_raw(
    const struct haskoin_indexer_fetch_index *index,
    const uint8_t id[HASKOIN_INDEXER_SCAN_HASH],
    struct haskoin_indexer_fetch_place *place, int block_file, uint8_t *out);

/* Writes the JSON of the transaction of an id at its place, after a comma,
 * as haskoin_indexer_json_write writes it, into a buffer of "capacity"
 * bytes from the place's "used" on: DONE, FULL, COLD or UNDECIDED. Only the
 * settled spenders of its outputs are in it. "undo_file" is not read for a
 * coinbase. */
int haskoin_indexer_fetch_json(
    const struct haskoin_indexer_fetch_index *index,
    const uint8_t id[HASKOIN_INDEXER_SCAN_HASH],
    struct haskoin_indexer_fetch_place *place, int block_file, int undo_file,
    uint8_t *out, uint64_t capacity);

#endif
