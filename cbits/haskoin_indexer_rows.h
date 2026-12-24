/*
 * The row kernel of haskoin-indexer: the rows of a page of an address, its
 * transactions or its unspent outputs, merged, ordered and written as JSON.
 *
 * Why: a page has up to 200,000 rows, and a wallet asks for the unspent
 * outputs of 100 addresses in one question. A row in Haskell was a record,
 * its hash, a cell of a list and the steps of a builder, some 3 kB of
 * garbage for a row of 300 bytes of JSON, and a third of the time went to
 * the collector. Here a row is 64 bytes in one array, and its JSON is
 * written straight into the buffer that the server sends.
 *
 * The contract. A page is made in four steps:
 *
 *   - haskoin_indexer_rows_merge joins the unspent outputs of several
 *     addresses, each newest first as the address file holds them, into
 *     one list in that order: by falling transaction number, then by
 *     rising position in the block. It stops at a count, so that a page
 *     of the newest outputs of busy addresses does not merge them all.
 *   - haskoin_indexer_rows_fill_txs and haskoin_indexer_rows_fill_outputs
 *     fill a row for each transaction or output: its id from the table of
 *     ids, a file, and its block from the table of blocks, in memory. They
 *     read only what is in the memory of the system. When an id is not
 *     there, they note the reads of all the rows left, for the caller to
 *     wait for them together (haskoin_indexer_cold.h). They stop at the
 *     first row that they do not decide. The caller then fills these rows
 *     itself, and names each defect ("Haskoin.Indexer.Settled.Rows").
 *   - haskoin_indexer_rows_order puts the outputs of each transaction in
 *     the order of haskoin-store.
 *   - haskoin_indexer_rows_txs and haskoin_indexer_rows_unspent write the
 *     rows as JSON, each with a comma before it: a page is cut into
 *     chunks that several threads write, and the caller puts the brackets
 *     around them.
 *
 * What is the same for every output of an address, its text and the hex of
 * its script, is made once by the caller, as two pieces of JSON for each
 * address, and copied into each row.
 *
 * The bytes are those of the encoders of Haskoin.Indexer.Web.Json, which
 * the tests compare. The code is plain C11 for any processor: the hex is
 * written 8 digits at a time on numbers of 64 bits, with no table and no
 * instruction to look for at run time. No function allocates memory, but
 * for what qsort of the C library takes, or keeps a state.
 *
 * Haskoin.Indexer.Kernel.Rows is the Haskell binding.
 */

#ifndef HASKOIN_INDEXER_ROWS_H
#define HASKOIN_INDEXER_ROWS_H

#include <stddef.h>
#include <stdint.h>

#include "haskoin_indexer_lookup.h"

/* A row, in the byte order of the processor: it never leaves the memory.
 * A transaction of a history has the id, the height, the position and the
 * number only. */
struct haskoin_indexer_rows_row {
    /* the id, in the byte order of the hash */
    uint8_t id[32];
    /* the amount in satoshis, with no mark */
    uint64_t amount;
    /* the height of the block, and the index of the transaction in it */
    uint32_t height;
    uint32_t position;
    /* the index of the output in its transaction */
    uint32_t index;
    /* the rank of its address among those of the question */
    uint32_t owner;
    /* the number of the transaction in the chain */
    uint32_t tx;
    /* 1 for an output that holds tokens, or 0 */
    uint32_t tokens;
};

/* A list that haskoin_indexer_rows_merge reads: where its next output is
 * and where it ends, for the kernel alone. */
struct haskoin_indexer_rows_cursor {
    uint64_t key;
    uint64_t at;
    uint64_t end;
    uint64_t owner;
};

/* The settled chain, as the rows take their facts from it. The pointers are
 * those of the table of blocks in memory (Haskoin.Indexer.Files.Blocks,
 * which says how the search works). */
struct haskoin_indexer_rows_chain {
    /* the number of the first transaction of each block, by height */
    const uint32_t *first_txs;
    /* the height of the block of the first number of each run of
     * 2^run_bits transaction numbers, then the height of the last block */
    const uint32_t *runs;
    /* the records of the blocks, as blocks.dat has them */
    const uint8_t *entries;
    uint32_t blocks;
    uint32_t run_bits;
    /* the count of the settled transactions */
    uint32_t txs;
    /* 1 for a network whose outputs can hold tokens, or 0 */
    uint32_t tokens;
};

/* The most bytes of the JSON of a transaction of a history, its comma
 * included. */
#define HASKOIN_INDEXER_ROWS_TX_BOUND 128

/* The most bytes of the JSON of an unspent output, beside the two pieces
 * of its address and the tail. */
#define HASKOIN_INDEXER_ROWS_UNSPENT_BOUND 152

/*
 * Merges "lists" lists of outputs, given one after the other in three
 * columns: list l is from starts[l] to starts[l + 1], and is newest first.
 * Stops when "wanted" outputs are merged and the next one is of another
 * transaction than the last. Writes the outputs in three columns, and in a
 * fourth one the number of the list of each. Gives how many it wrote:
 * every column has room for all the outputs. "cursors" is room for one
 * cursor a list.
 */
size_t haskoin_indexer_rows_merge(const uint32_t *txs,
                                  const uint32_t *positions,
                                  const uint64_t *amounts,
                                  const uint64_t *starts, size_t lists,
                                  size_t wanted,
                                  struct haskoin_indexer_rows_cursor *cursors,
                                  uint32_t *merged_txs,
                                  uint32_t *merged_positions,
                                  uint64_t *merged_amounts,
                                  uint32_t *merged_owners);

/*
 * Fills the rows of "count" transactions of a history from the rank "from"
 * on, given the numbers of all of them, and gives how many it filled. It
 * stops after some 30 us of reads, so that no collection of the runtime
 * waits long for a call: the caller asks again from the next row, and 0
 * says that the kernel leaves that row to the caller. It leaves a number at
 * or above the count of the settled transactions, and an id that "read"
 * does not give whole. The fields of an output are zero.
 *
 * Below 0, the id of the first row is not in memory, and no row is filled:
 * the call noted so many reads, those of the ids of all the rows left, as
 * struct haskoin_indexer_cold_read from the first of these rows on. Some of
 * them may be in memory.
 *
 * "ids" is a descriptor of the table of ids. Numbers near each other share
 * a read.
 */
int64_t
haskoin_indexer_rows_fill_txs(const struct haskoin_indexer_rows_chain *chain,
                              haskoin_indexer_lookup_read read, int ids,
                              const uint32_t *txs, size_t from, size_t count,
                              struct haskoin_indexer_rows_row *rows);

/*
 * The same for unspent outputs, given their columns: the number of
 * the transaction, the position in the block, the amount with its marks,
 * and the owner. It also leaves an output whose amount does not hold its
 * index (Haskoin.Indexer.Scan.OutputIndex), and one that its block cannot
 * have at that position and with that index.
 */
int64_t haskoin_indexer_rows_fill_outputs(
    const struct haskoin_indexer_rows_chain *chain,
    haskoin_indexer_lookup_read read, int ids, const uint32_t *txs,
    const uint32_t *positions, const uint64_t *amounts,
    const uint32_t *owners, size_t from, size_t count,
    struct haskoin_indexer_rows_row *rows);

/*
 * Puts the outputs of each transaction, which are next to each other, in
 * the order of haskoin-store: by the 4 bytes of their index, the least
 * significant first, so that output 256 comes before output 1.
 */
void haskoin_indexer_rows_order(struct haskoin_indexer_rows_row *rows,
                                size_t count);

/*
 * Writes "count" rows as the transactions of an address, each with a comma
 * before it, and gives the count of bytes, at most
 * HASKOIN_INDEXER_ROWS_TX_BOUND a row.
 */
size_t haskoin_indexer_rows_txs(const struct haskoin_indexer_rows_row *rows,
                                size_t count, uint8_t *out);

/*
 * Writes "count" rows as unspent outputs, each with a comma before it, and
 * gives the count of bytes. The two pieces of address o are the bytes of
 * "texts" from starts[2o] to starts[2o + 1], up to the height of the
 * block, and from there to starts[2o + 2], from the end of the index to
 * the amount. "tail" ends each row, after its amount. A row takes
 * HASKOIN_INDEXER_ROWS_UNSPENT_BOUND bytes at most, beside its two pieces
 * and the tail. The owner of each row is an address of "texts".
 */
size_t haskoin_indexer_rows_unspent(const struct haskoin_indexer_rows_row *rows,
                                    size_t count, const uint8_t *texts,
                                    const uint32_t *starts,
                                    const uint8_t *tail, size_t tail_size,
                                    uint8_t *out);

#endif
