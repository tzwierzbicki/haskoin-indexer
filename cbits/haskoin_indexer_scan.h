/*
 * The scanner kernel of haskoin-indexer: where each transaction of a block
 * starts and ends, and its id, straight from the bytes of a block file of
 * Bitcoin Core.
 *
 * Why: the first build reads every block of the chain once, about 770 GB
 * and 1.4 billion transactions. For each transaction it needs the place,
 * the sizes, the counts of inputs and outputs, and the id. A decoder that
 * builds a value for each transaction, input and script allocates for all
 * of them. The scanner steps over the fields, and hashes the bytes where
 * they are.
 *
 * What it reads is the format that Bitcoin Core reads a block with
 * (UnserializeTransaction and ReadCompactSize, version 32.1), and it
 * refuses what Bitcoin Core refuses there: a size that is not in its
 * shortest form or is above 33,554,432, a witness flag with no witness on
 * any input, and flags that are not known. It also refuses what the node
 * never writes to a block file because the block is not valid: a block
 * with no transaction, a transaction with no input or no output
 * (CheckTransaction), and a block with equal ids side by side in its
 * merkle tree (CheckBlock, "bad-txns-duplicate"). It refuses bytes after
 * the last transaction, and amounts that do not sum in 64 bits, which no
 * valid block has. Nothing else of the rules of Bitcoin is checked here.
 *
 * The merkle root is computed from the ids and returned, and not compared
 * here. It is the proof of a scan: when it is the root of the header,
 * every id of the block is right, since the header commits to them. The
 * header that deserves this trust is the one of the map of the chain,
 * whose hash linked it to the chain, and the caller has it. The 80 bytes
 * at the start of the block are only stepped over. The root covers the
 * ids, so it does not cover the bytes of a witness.
 *
 * The bytes are not trusted: the node can be writing a block while it is
 * read. Every read is checked against the end of the block, a scan takes a
 * time in proportion to the bytes it is given, and no count read from the
 * bytes is used before the bytes it counts were stepped over. A block
 * that is refused gets a status and the place where the scan stopped.
 *
 * The code is plain C11 for any processor: every number is read byte by
 * byte, so neither the byte order nor the alignment of the block matters.
 * No function allocates memory, keeps a state, or does input or output,
 * so several threads can scan at once, each with buffers of its own.
 *
 * The records are plain fixed-size structures for the caller, and not a
 * format of the index: Haskell alone writes the files of the index.
 * Haskoin.Indexer.Kernel.Scan is the Haskell binding, and
 * Haskoin.Indexer.Scan.Reference is the slow Haskell function that says
 * what the right result is.
 *
 * What comes next, and where it goes: the outpoint of each input, and the
 * amount and a key of the script of each output, are further arrays of
 * records that haskoin_indexer_scan_blocks fills, each with its capacity.
 * In haskoin_indexer_scan.c the inputs and the outputs are stepped over
 * in two functions, which are the only places to change. The totals of
 * inputs and outputs of a block, which this scan gives, are the sizes of
 * those arrays.
 */

#ifndef HASKOIN_INDEXER_SCAN_H
#define HASKOIN_INDEXER_SCAN_H

#include <stddef.h>
#include <stdint.h>

/* Bytes of the id of a transaction and of a merkle root. */
#define HASKOIN_INDEXER_SCAN_HASH 32

/* Bytes of the key of xor.dat. */
#define HASKOIN_INDEXER_SCAN_KEY 8

/* Why a block is refused. */
enum haskoin_indexer_scan_status {
    HASKOIN_INDEXER_SCAN_OK = 0,
    /* the block ends inside a field */
    HASKOIN_INDEXER_SCAN_TRUNCATED = 1,
    /* a compact size is not in its shortest form, or is above 33,554,432 */
    HASKOIN_INDEXER_SCAN_BAD_SIZE = 2,
    /* the count of transactions is 0, or is not the one the caller gave */
    HASKOIN_INDEXER_SCAN_TX_COUNT = 3,
    /* a transaction has no input */
    HASKOIN_INDEXER_SCAN_NO_INPUT = 4,
    /* a transaction has no output */
    HASKOIN_INDEXER_SCAN_NO_OUTPUT = 5,
    /* a transaction has the witness flag and no witness on any input */
    HASKOIN_INDEXER_SCAN_NO_WITNESS = 6,
    /* a transaction has flags that Bitcoin Core does not know */
    HASKOIN_INDEXER_SCAN_BAD_FLAGS = 7,
    /* bytes are left after the last transaction */
    HASKOIN_INDEXER_SCAN_TRAILING = 8,
    /* two equal ids, or two equal nodes, side by side in the merkle tree */
    HASKOIN_INDEXER_SCAN_MUTATED = 9,
    /* the amounts of the outputs do not sum in 64 bits */
    HASKOIN_INDEXER_SCAN_AMOUNT = 10,
    /* the place of the block is not inside the buffer */
    HASKOIN_INDEXER_SCAN_OUTSIDE = 11,
    /* the records of the block do not fit in the array of the caller */
    HASKOIN_INDEXER_SCAN_NO_ROOM = 12,
};

/*
 * A block to scan: where it is in the buffer, and the count of its
 * transactions, both from the map of the chain. 16 bytes, with no gap
 * between the fields.
 */
struct haskoin_indexer_scan_place {
    /* the offset of the first byte of the block, its header, in the buffer */
    uint64_t offset;
    /* bytes of the block */
    uint32_t size;
    /* the count of transactions that the block must have */
    uint32_t tx_count;
};

/*
 * One transaction of a block. 52 bytes, with no gap between the fields.
 * The weight of the transaction is 3 * base_size + size.
 */
struct haskoin_indexer_scan_tx {
    /* the id: the double SHA-256 of the transaction without its witness,
     * in the byte order of the hash */
    uint8_t id[HASKOIN_INDEXER_SCAN_HASH];
    /* the offset of the first byte of the transaction in the block */
    uint32_t offset;
    /* bytes of the transaction, as it is in the block */
    uint32_t size;
    /* bytes of the transaction without the marker, the flags and the
     * witness. Equal to size when it has no witness. */
    uint32_t base_size;
    uint32_t input_count;
    uint32_t output_count;
};

/*
 * The result for one block. 64 bytes, with no gap between the fields.
 * When status is not HASKOIN_INDEXER_SCAN_OK, every other field but
 * stopped_at is 0, and the records of the transactions of the block hold
 * nothing of use.
 */
struct haskoin_indexer_scan_block {
    /* the merkle root of the ids, in the byte order of the header */
    uint8_t merkle_root[HASKOIN_INDEXER_SCAN_HASH];
    /* the sum of the amounts of the outputs, in satoshis */
    uint64_t amount;
    /* bytes of the block without the witness data: its weight is
     * 3 * base_size + its size */
    uint32_t base_size;
    uint32_t tx_count;
    /* the inputs of all the transactions, the one of the coinbase too */
    uint32_t input_count;
    uint32_t output_count;
    /* enum haskoin_indexer_scan_status */
    uint32_t status;
    /* When the block is refused: the offset in the block of what is wrong.
     * The field that is cut or wrong, in most cases. The transaction that
     * has no input or no output. The size of the block for
     * HASKOIN_INDEXER_SCAN_MUTATED. 0 when the block was not read: a
     * place outside the buffer or with no room for its records, and a
     * tx_count of 0. */
    uint32_t stopped_at;
};

/*
 * Scans "block_count" blocks of one buffer: the bytes of a block file,
 * unmasked, or of one block.
 *
 * "blocks" has one result for each place, in the order of the places.
 * "txs" has room for "tx_capacity" records. The records of a block are in
 * the order of its transactions, and start after those of the places
 * before it: at the sum of their tx_count. A block whose records do not
 * fit is refused, and so is every block after it.
 *
 * The blocks are independent: a block that is refused changes nothing for
 * the others. Returns the count of blocks that were refused.
 *
 * "txs" and "blocks" must not overlap "data". No pointer may be NULL
 * unless its count is 0.
 */
size_t haskoin_indexer_scan_blocks(
    const uint8_t *data, size_t size,
    const struct haskoin_indexer_scan_place *places, size_t block_count,
    struct haskoin_indexer_scan_tx *txs, size_t tx_capacity,
    struct haskoin_indexer_scan_block *blocks);

/*
 * Unmasks, in place, "size" bytes of a block or undo file: byte N of the
 * file is combined by exclusive or with byte N modulo 8 of the key of
 * xor.dat. "offset" is the place in the file of the first byte. Doing it
 * again masks the bytes again.
 */
void haskoin_indexer_scan_unmask(uint8_t *data, size_t size,
                                 const uint8_t key[HASKOIN_INDEXER_SCAN_KEY],
                                 uint64_t offset);

#endif
