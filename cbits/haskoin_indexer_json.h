/*
 * The JSON of confirmed transactions, written from the bytes of the
 * node's files.
 *
 * Why: a client asks for whole transactions, up to all those of a block.
 * An answer made of values decodes each transaction, builds a value for
 * each input, output and script, and writes the JSON from them: for a
 * block of 9.5 MB of JSON that was 82 MiB of values, a third of the time
 * in the garbage collector. All that the JSON says is in the bytes
 * already, or beside them: the transaction in its block, its entry of the
 * undo data for what its inputs spend, and the inputs that spend its
 * outputs. The writer goes over these bytes twice and makes nothing else.
 *
 * What it writes is, byte for byte, what the encoder in Haskell writes
 * (transactionJson of Haskoin.Indexer.Web.Json), which is the JSON of
 * Haskoin Store. The encoder stays, as the reference of the tests and for
 * what this writer leaves to it: see HASKOIN_INDEXER_JSON_OTHER.
 *
 * It reads transactions, spent outputs and the kinds of script with the
 * code of the scanner (haskoin_indexer_parse.h), so it has the rules of
 * the scanner. It hashes no transaction: the caller has the id from the
 * scan that checked the bytes.
 *
 * The functions use no memory but that of the caller and their stack, and
 * keep no state: several threads can write parts of one run at once. All
 * pointers are plain memory, so that a caller in C can use them too.
 *
 * Haskoin.Indexer.Kernel.Json is the Haskell binding.
 */

#ifndef HASKOIN_INDEXER_JSON_H
#define HASKOIN_INDEXER_JSON_H

#include <stddef.h>
#include <stdint.h>

#include "haskoin_indexer_scan.h"

/* The longest prefix of the addresses of a network. */
#define HASKOIN_INDEXER_JSON_PREFIX 25

/* How a network writes its addresses: 32 bytes. */
struct haskoin_indexer_json_rules {
    /* enum haskoin_indexer_scan_address_kinds: which scripts have an
     * address. With HASKOIN_INDEXER_SCAN_TOKENS the network is one of
     * Bitcoin Cash: its addresses are CashAddr, and each input and output
     * has a field "token". Without it, a key hash and a script hash are
     * in Base58Check, and a witness program in Bech32 or Bech32m. */
    uint32_t kinds;
    /* the first byte of a key hash and of a script hash in Base58Check */
    uint8_t key_version;
    uint8_t script_version;
    /* the prefix of Bech32 or of CashAddr, in lowercase, without the "1"
     * or the ":" after it */
    uint8_t prefix_size;
    char prefix[HASKOIN_INDEXER_JSON_PREFIX];
};

/* The input that spends an output: 40 bytes. */
struct haskoin_indexer_json_spender {
    /* the id of its transaction, in the order of the hash */
    uint8_t id[HASKOIN_INDEXER_SCAN_HASH];
    /* its index in its transaction */
    uint32_t input;
    /* 0 for an output that nothing spends: the other fields are then not
     * read */
    uint32_t spent;
};

/* Transactions of one block that follow each other in it, with all that
 * their JSON says. An answer about one transaction is a run of one. */
struct haskoin_indexer_json_run {
    /* the bytes that hold the transactions, and their count */
    const uint8_t *bytes;
    size_t size;
    /* the undo data, or a part of it, with no checksum */
    const uint8_t *undo;
    size_t undo_size;
    /* The record of each transaction, from a scan of the bytes: the
     * offset and the size are checked against "size" here, the id is
     * written as it is. */
    const struct haskoin_indexer_scan_tx *txs;
    /* Where the entry of each transaction starts in the undo data, and
     * where the last one ends at most: count + 1 numbers. The first
     * transaction of a block has no entry, and its number is not read. */
    const uint32_t *undo_starts;
    /* the count of outputs of the run before each transaction, and of the
     * whole run: count + 1 numbers */
    const uint32_t *first_outputs;
    /* the spender of each output of the run */
    const struct haskoin_indexer_json_spender *spenders;
    /* the count of transactions */
    uint32_t count;
    /* the index in its block of the first transaction */
    uint32_t first_position;
    /* of the block */
    uint32_t height;
    uint32_t time;
};

/* Why the writer stopped. */
enum haskoin_indexer_json_status {
    /* every transaction that was asked is written */
    HASKOIN_INDEXER_JSON_DONE = 0,
    /* the next transaction may need more bytes than are left */
    HASKOIN_INDEXER_JSON_FULL = 1,
    /*
     * The next transaction is for the encoder in Haskell. It has a script
     * field with tokens (CashTokens), or it spends a public key of 65
     * bytes, which the undo data keeps without its y: both are rare, and
     * need code that haskoin-core and libsecp256k1 have. Or its bytes,
     * its entry of the undo data and its record do not fit together: the
     * other path then finds what is wrong and says it.
     */
    HASKOIN_INDEXER_JSON_OTHER = 2,
};

/* Where the writer is. */
struct haskoin_indexer_json_progress {
    /* in: the bytes of the buffer that are taken. out: the same, with
     * those of the transactions that were written. */
    size_t used;
    /* After HASKOIN_INDEXER_JSON_FULL: the most bytes that the next
     * transaction needs. */
    size_t needed;
    /* in: the rank in the run of the first transaction to write. out: of
     * the first that is not written. */
    uint32_t next;
};

/*
 * Writes the JSON objects of the transactions of a run, from "next" of
 * the progress up to the rank "end", which is not above the count of the
 * run, into a buffer of "capacity" bytes, each after a comma: whoever
 * writes a list drops the first one. Stops before the first transaction
 * that it cannot write, and gives why.
 *
 * Every offset and every count is checked before it is used, but the
 * arrays of the run must have the sizes that the count gives, and
 * "spenders" as many records as the last number of "first_outputs".
 */
uint32_t haskoin_indexer_json_write(
    const struct haskoin_indexer_json_rules *rules,
    const struct haskoin_indexer_json_run *run, uint32_t end, uint8_t *out, size_t capacity,
    struct haskoin_indexer_json_progress *progress);

/*
 * Writes the address of a script between quotes, at most
 * HASKOIN_INDEXER_JSON_ADDRESS bytes, or null for a script that has none,
 * and gives the count of bytes. It is what the writer above puts in the
 * field "address", for the tests and for other writers. The script holds
 * no tokens.
 */
#define HASKOIN_INDEXER_JSON_ADDRESS 128
size_t haskoin_indexer_json_address(
    const struct haskoin_indexer_json_rules *rules, const uint8_t *script,
    size_t size, uint8_t out[HASKOIN_INDEXER_JSON_ADDRESS]);

#endif
