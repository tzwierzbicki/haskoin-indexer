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
 * There are two scans, which share the walk of a block.
 * haskoin_indexer_scan_blocks gives the record of each transaction with
 * its whole id, and reads no undo data. haskoin_indexer_scan_records is
 * the scan of step 2 of the first build: it reads each block with its undo
 * record, which has the outputs that the block spends, and fills seven
 * arrays with what the index is built from. See "The scan with records"
 * below.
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
    /* the amounts of the outputs of the block, or its fees, do not sum in
     * 64 bits */
    HASKOIN_INDEXER_SCAN_AMOUNT = 10,
    /* the place of the block is not inside the buffer */
    HASKOIN_INDEXER_SCAN_OUTSIDE = 11,
    /* the records of the block do not fit in the array of the caller */
    HASKOIN_INDEXER_SCAN_NO_ROOM = 12,

    /* From here to HASKOIN_INDEXER_SCAN_UNDO_AMOUNT, the undo record is
     * what is wrong, and stopped_at is an offset in the undo data. Only
     * haskoin_indexer_scan_records gives these and the statuses after
     * them. */

    /* the place of the undo record, with its checksum, is not inside the
     * buffer of the undo file */
    HASKOIN_INDEXER_SCAN_UNDO_OUTSIDE = 13,
    /* the checksum of the undo record is not the one of its undo data
     * after the hash of the block before: a record that is damaged, or
     * that the node is writing, or the record of another block */
    HASKOIN_INDEXER_SCAN_UNDO_CHECKSUM = 14,
    /* the undo data ends inside a field */
    HASKOIN_INDEXER_SCAN_UNDO_TRUNCATED = 15,
    /* a number of the undo data does not fit in its field, or a compact
     * size is not in its shortest form or is above 33,554,432 */
    HASKOIN_INDEXER_SCAN_UNDO_BAD_NUMBER = 16,
    /* the undo data has not one entry for each transaction but the
     * coinbase, or a block with such transactions has no undo record */
    HASKOIN_INDEXER_SCAN_UNDO_TX_COUNT = 17,
    /* an entry of the undo data has not one output for each input of its
     * transaction */
    HASKOIN_INDEXER_SCAN_UNDO_INPUT_COUNT = 18,
    /* bytes are left after the last entry of the undo data */
    HASKOIN_INDEXER_SCAN_UNDO_TRAILING = 19,
    /* a spent output has a height of 0: undo data that Bitcoin Core wrote
     * before version 0.15, which gives no height for most outputs */
    HASKOIN_INDEXER_SCAN_UNDO_NO_HEIGHT = 20,
    /* a spent output has a height above the one of the block */
    HASKOIN_INDEXER_SCAN_UNDO_HEIGHT = 21,
    /* the amounts of the outputs that a transaction spends do not sum in
     * 64 bits */
    HASKOIN_INDEXER_SCAN_UNDO_AMOUNT = 22,

    /* a transaction pays more than the outputs that it spends */
    HASKOIN_INDEXER_SCAN_NEGATIVE_FEE = 23,
    /* A transaction of the block would have a number above 4,294,967,294.
     * The largest number of 32 bits is kept free, for a caller that needs
     * a value that is no transaction. */
    HASKOIN_INDEXER_SCAN_TX_NUMBER = 24,
    /* The merkle root of the ids is not the one that the caller gave: a
     * byte of a transaction is not the one that the header commits to. */
    HASKOIN_INDEXER_SCAN_ROOT = 25,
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
 * The result for one block. 96 bytes, with no gap between the fields.
 * When status is not HASKOIN_INDEXER_SCAN_OK, every other field but
 * stopped_at is 0, and the block has no record in any array of
 * haskoin_indexer_scan_records. The records of its transactions in the
 * array of haskoin_indexer_scan_blocks then hold nothing of use.
 */
struct haskoin_indexer_scan_block {
    /* the merkle root of the ids, in the byte order of the header */
    uint8_t merkle_root[HASKOIN_INDEXER_SCAN_HASH];
    /* the sum of the amounts of the outputs, in satoshis */
    uint64_t amount;
    /* The sum of the fees of the transactions but the coinbase, in
     * satoshis: for each, the amounts of the outputs that it spends less
     * the amounts of its outputs. 0 from haskoin_indexer_scan_blocks,
     * which does not read the undo data. */
    uint64_t fees;
    /* bytes of the block without the witness data: its weight is
     * 3 * base_size + its size */
    uint32_t base_size;
    uint32_t tx_count;
    /* the transactions that have a witness: those whose size is not
     * their size without the witness */
    uint32_t witness_tx_count;
    /* the inputs of all the transactions, those of the coinbase too */
    uint32_t input_count;
    uint32_t output_count;
    /* The spend, funding and history records of the block. 0 from
     * haskoin_indexer_scan_blocks. The block has tx_count places, starts
     * of ids and whole ids. Its spend records are one for each input but those
     * of its first transaction, which has one input in a block of a
     * chain. */
    uint32_t spend_count;
    uint32_t funding_count;
    uint32_t history_count;
    /* enum haskoin_indexer_scan_status */
    uint32_t status;
    /* When the block is refused: the offset of what is wrong, in the
     * block, or in the undo data for a status that names the undo data.
     * The field that is cut or wrong, in most cases. The transaction that
     * has no input or no output, or that pays more than it spends. The
     * size of the block for HASKOIN_INDEXER_SCAN_MUTATED and
     * HASKOIN_INDEXER_SCAN_ROOT. The count of an
     * entry of the undo data for HASKOIN_INDEXER_SCAN_UNDO_INPUT_COUNT,
     * and the spent output for the statuses of a height and of
     * HASKOIN_INDEXER_SCAN_UNDO_AMOUNT. 0 for a wrong checksum, and when
     * the block was not read: a place outside the buffer, no room for its
     * records, a tx_count that no block of this size has, and numbers of
     * transactions above 32 bits. */
    uint32_t stopped_at;
    /* The part of "amount" that the first transaction pays: what the
     * coinbase mints. haskoin-store leaves it out of the sum of the
     * outputs of a block. */
    uint64_t minted;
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
 * Scans one transaction alone: "size" bytes that must be one whole
 * transaction, as a block holds it, from its version to its lock time.
 * For a reader of the index that takes a transaction from a block file:
 * the scan checks the bytes and gives the id, without a value built for
 * each input and output.
 *
 * Fills "tx", whose offset is 0, and returns HASKOIN_INDEXER_SCAN_OK. Or
 * returns why the bytes are not one transaction, as for a block, with
 * HASKOIN_INDEXER_SCAN_TRAILING for bytes after the lock time, and writes
 * to "stopped_at" the offset of what is wrong: "tx" then holds nothing of
 * use. "bytes" may be NULL when "size" is 0.
 */
uint32_t haskoin_indexer_scan_tx(const uint8_t *bytes, uint32_t size,
                                 struct haskoin_indexer_scan_tx *tx,
                                 uint32_t *stopped_at);

/* ---- The scan with records ---- */

/*
 * Step 2 of the first build. For each block, with its undo record:
 *
 *   - for each transaction, its place (struct haskoin_indexer_scan_tx_place),
 *     the start of its id (struct haskoin_indexer_scan_tx_id) and its whole
 *     id (struct haskoin_indexer_scan_whole_id), in three arrays with the
 *     same indices;
 *   - for each input but the one of the coinbase, a spend record;
 *   - for each output whose script has an address, a funding record;
 *   - for each input but the one of the coinbase that spends an output
 *     whose script has an address, a history record, but for a repeat of
 *     one of the last HASKOIN_INDEXER_SCAN_REPEATS of its transaction;
 *   - for each group of undo entries, where the group starts in the undo
 *     data and the CRC-32C of its bytes (struct
 *     haskoin_indexer_scan_undo_group);
 *   - the totals of the block, with its fees.
 *
 * The undo data has the outputs that a block spends, in the order of its
 * inputs: for each, the height of the block that made it, its amount and
 * its script. So a block is complete by itself, and nothing is looked up
 * in another block.
 *
 * The ids of a block must have the merkle root that the caller gives,
 * from the header of the map of the chain. The scan of the ids leaves
 * that comparison to its caller. This one cannot: the records of a block
 * are in the arrays before its root is known, and a block with a wrong
 * byte must leave none.
 *
 * The undo record is not trusted more than the block. Its checksum must
 * be the one of its data after the hash of the block before, which the
 * caller has from the map of the chain. It must have one entry for each
 * transaction but the coinbase, and each entry one output for each input.
 * A height must be above 0 and not above the one of the block. Each
 * disagreement is a status of its own, since the map can give a block the
 * record of a rival block with the same parent: the caller then tries
 * another record.
 *
 * The format of the undo data is the one of Bitcoin Core 32.1
 * (CBlockUndo, TxInUndoFormatter, ScriptCompression), which
 * Haskoin.Indexer.Node.UndoFiles describes. The short forms of a script
 * are read as far as the address key needs: forms 0 and 1 give the script
 * of a key hash and of a script hash, and forms 2 to 5 are a script that
 * pays to a bare public key, which has no address. So nothing here
 * computes on the curve, and a public key of these forms is not checked.
 *
 * A record is a plain structure with no gap between its fields, and not a
 * format of the index.
 *
 * The places of the transactions are the records of a flat file of the
 * index, read back by their place: their numbers have the least
 * significant byte first, as every number of the node's files has. So
 * have the groups of undo entries, the records of another flat file. The
 * whole ids are the records of a third one, the table of ids, as they
 * are: 32 bytes with no number in them.
 *
 * The entries of the undo data of a block, one for each transaction but
 * the coinbase, are cut into groups of "group_size" entries, from the
 * first: the last group of a block can have fewer. A full transaction of
 * the index reads only the bytes of its group from the undo file, and
 * finds a byte that changed since the build by the CRC of the group
 * (Haskoin.Indexer.Files.UndoGroups). The scan computes the CRC of a
 * group when it has walked its entries, while their bytes are in the
 * cache of the processor. A block whose undo record has a wrong checksum
 * is refused and leaves no group: the CRC covers bytes that were proven
 * right.
 *
 * The spend, funding and history records go to bucket files, and each
 * bucket is sorted later by the sort kernel, which compares keys as
 * unsigned bytes. So every number of these three records is bytes, with
 * its most significant byte first, and each record starts with what it is
 * sorted by: the first 12 bytes of a spend record, the first 16 of a
 * history record and the first 20 of a funding record are a sort key as
 * they are. The chain has 11 billion of these records: a later pass that
 * only turned their bytes would be waste. The router kernel
 * (haskoin_indexer_route.h) puts the records of an array in buckets by
 * the number that their first 4 bytes are: the height of a spend record,
 * and the start of the key of the two others.
 */

/* Bytes of the start of an id that a record keeps. */
#define HASKOIN_INDEXER_SCAN_ID_PREFIX 8

/* Bytes of an address key. */
#define HASKOIN_INDEXER_SCAN_ADDRESS_KEY 12

/*
 * The kinds of script that have an address on a network, besides the two
 * that every network has: a key hash (OP_DUP OP_HASH160, 20 bytes,
 * OP_EQUALVERIFY OP_CHECKSIG) and a script hash (OP_HASH160, 20 bytes,
 * OP_EQUAL). Bits to combine.
 */
enum haskoin_indexer_scan_address_kinds {
    /* A witness program, on a network with SegWit: OP_0 and 20 or 32
     * bytes, or OP_1 to OP_16 and 2 to 40 bytes. */
    HASKOIN_INDEXER_SCAN_WITNESS = 1,
    /* A script hash of 256 bits, on Bitcoin Cash: OP_HASH256, 32 bytes,
     * OP_EQUAL. */
    HASKOIN_INDEXER_SCAN_SCRIPT32 = 2,
    /* The script field of an output that holds tokens, on Bitcoin Cash: a
     * token prefix, then a script of another kind, whose address it has.
     * See haskoin_indexer_scan_address_key. */
    HASKOIN_INDEXER_SCAN_TOKENS = 4,
};

/*
 * What haskoin_indexer_scan_address_key found: no address, an address, or
 * the address of the script after a token prefix.
 */
enum haskoin_indexer_scan_address_found {
    HASKOIN_INDEXER_SCAN_NO_ADDRESS = 0,
    HASKOIN_INDEXER_SCAN_PLAIN_ADDRESS = 1,
    HASKOIN_INDEXER_SCAN_TOKEN_ADDRESS = 2,
};

/*
 * The mark of an output that holds tokens, in the amount of its funding
 * record: bit 62. No amount of a chain has it, as all the coins of
 * Bitcoin and of Bitcoin Cash are below 2^51 satoshis, and it is not bit
 * 63, which step 4 of the first build sets on the records of the unspent
 * outputs (haskoin_indexer_mark.h). The address file keeps it in the
 * amount of each unspent output, so that an answer knows, with no read,
 * which outputs it must read the whole script field of
 * (Haskoin.Indexer.Scan.Tokens).
 */
#define HASKOIN_INDEXER_SCAN_TOKEN_MARK 0x4000000000000000u

/*
 * The index of an output in its transaction, plus one, in bits 51 to 61 of
 * the amount of its funding record, for an index below 2,047, and 0 there
 * for the others. The address file keeps it, so that an answer needs no
 * read for the index of an unspent output (Haskoin.Indexer.Scan.OutputIndex).
 */
#define HASKOIN_INDEXER_SCAN_INDEX_SHIFT 51
#define HASKOIN_INDEXER_SCAN_INDEXES 2047u

/*
 * The address key of the script field of an output: the first 12 bytes
 * of the SHA-256 of the script of its address, when it has an address on
 * a network with these kinds. Writes the key and gives
 * HASKOIN_INDEXER_SCAN_PLAIN_ADDRESS or HASKOIN_INDEXER_SCAN_TOKEN_ADDRESS, or gives
 * HASKOIN_INDEXER_SCAN_NO_ADDRESS and writes nothing.
 *
 * "Has an address" is what haskoin-core 3.0.0 answers
 * (scriptToAddressBS): the script is one of the kinds above, byte for
 * byte, with its hash or program pushed by a direct push. A script that
 * pays to a bare public key has none, nor has a multisig or a data
 * output.
 *
 * On a network with HASKOIN_INDEXER_SCAN_TOKENS, the script field of an
 * output that holds tokens starts with a token prefix (CashTokens): the
 * byte ef, a category of 32 bytes, a byte of flags, then a commitment and
 * an amount when the flags say so. Its address is the one of the script
 * after the prefix, and its key the key of that script: an output with
 * tokens and one without are in the record of the same address, as in
 * haskoin-core and haskoin-store. The prefix is read as haskoin-core reads
 * it (the Serial instance of TokenData of Haskoin.Script.CashToken): the
 * reserved flag 0x80 clear, a fungible amount or a non-fungible token, a
 * capability of 0 to 2 and a commitment only with a non-fungible token,
 * a commitment of 1 byte or more that the field holds, an amount of 1 to
 * 2^63 - 1, and each length and amount a compact size in its shortest
 * form, of any size. A field that starts with ef and has no valid prefix
 * has no address, as before the upgrade of May 2023, when consensus let
 * such fields into the chain; so has the script after a prefix when it
 * starts with ef again. On another network, ef is an opcode like any
 * other, and a script that starts with it has no address.
 *
 * "script" may be NULL when "size" is 0.
 */
int haskoin_indexer_scan_address_key(
    const uint8_t *script, size_t size, uint32_t kinds,
    uint8_t key[HASKOIN_INDEXER_SCAN_ADDRESS_KEY]);

/*
 * The same for a caller with many scripts: gives the script to a pair
 * (haskoin_indexer_sha256.h), which hashes two at once and writes the key
 * later, by haskoin_indexer_sha256_pair_finish at the latest. "script" can
 * go when the call returns, and "key" must stay.
 */
struct haskoin_indexer_sha256_pair;
int haskoin_indexer_scan_add_address_key(
    struct haskoin_indexer_sha256_pair *hashes, const uint8_t *script,
    size_t size, uint32_t kinds,
    uint8_t key[HASKOIN_INDEXER_SCAN_ADDRESS_KEY]);

/*
 * A block to scan with its undo record. 104 bytes, with no gap between
 * the fields. All of it comes from the map of the chain.
 */
struct haskoin_indexer_scan_job {
    /* where the block is in the buffer of the block file, and the count
     * of its transactions */
    struct haskoin_indexer_scan_place block;
    /* the offset of the undo data in the buffer of the undo file */
    uint64_t undo_offset;
    /* bytes of the undo data, without the checksum of 32 bytes that
     * follows it in the buffer */
    uint32_t undo_size;
    /* 0 for a block with no undo record, which the first block of a chain
     * is: it must then have a coinbase only. Else 1. */
    uint32_t has_undo;
    /* the height of the block */
    uint32_t height;
    /* the number of the first transaction of the block: the count of the
     * transactions of the chain before it */
    uint32_t first_tx;
    /* the hash of the block before, in the byte order of a header: the
     * checksum of the undo record covers it */
    uint8_t previous[HASKOIN_INDEXER_SCAN_HASH];
    /* The merkle root of the header of the block, in the byte order of
     * the header. The ids of the block must have this root, or the block
     * is refused: its records are written before the root is known, so
     * the scan compares it, and takes the records back. */
    uint8_t merkle_root[HASKOIN_INDEXER_SCAN_HASH];
};

/*
 * The place of a transaction: the record of the file of transactions of
 * the index, which the first build writes from this array as it is. 8
 * bytes, with no gap between the fields, and each number with its least
 * significant byte first, on any processor.
 */
struct haskoin_indexer_scan_tx_place {
    /* the offset of the first byte of the transaction in its block */
    uint8_t offset[4];
    /* the position of its first output among the outputs of its block:
     * the count of the outputs of the transactions before it */
    uint8_t first_output[4];
};

/* The first 8 bytes of the id of a transaction, in the byte order of the
 * hash, which is the order of an outpoint. 8 bytes. */
struct haskoin_indexer_scan_tx_id {
    uint8_t prefix[HASKOIN_INDEXER_SCAN_ID_PREFIX];
};

/* The whole id of a transaction, in the byte order of the hash: the
 * record of the table of ids of the index, which the first build writes
 * from this array as it is. 32 bytes. The start of the id is its first 8
 * bytes, in an array of its own: a later step of the build reads the
 * starts of the whole chain, 4 times fewer bytes than the whole ids. */
struct haskoin_indexer_scan_whole_id {
    uint8_t id[HASKOIN_INDEXER_SCAN_HASH];
};

/* Bytes of a number of 32 bits in a record of a bucket file. */
#define HASKOIN_INDEXER_SCAN_NUMBER 4

/* Bytes of the index of an input in a spend record. */
#define HASKOIN_INDEXER_SCAN_INPUT 2

/*
 * An input that spends an output: which output, and who spends it. 22
 * bytes, with no gap between the fields, and each number with its most
 * significant byte first. The next step finds the number of the output
 * from the height and the start of the id: the first 12 bytes are its
 * sort key.
 */
struct haskoin_indexer_scan_spend {
    /* The height of the block that made the output, from the undo data:
     * above 0, and at most the height of the block of the input. */
    uint8_t height[HASKOIN_INDEXER_SCAN_NUMBER];
    /* the first 8 bytes of the id of the transaction that made the
     * output, as the outpoint of the input has them */
    uint8_t id[HASKOIN_INDEXER_SCAN_ID_PREFIX];
    /* the index of the output in the transaction that made it */
    uint8_t output[HASKOIN_INDEXER_SCAN_NUMBER];
    /* the number of the transaction of the input */
    uint8_t spender[HASKOIN_INDEXER_SCAN_NUMBER];
    /* The index of the input among the inputs of its transaction. A
     * transaction of a block of the chain has fewer than 24,391 inputs:
     * Bitcoin Core refuses a block with more than 1,000,000 bytes
     * without the witnesses, and an input has 41 of them at least. The
     * index of an input past 65,535 would lose its high bits, in a block
     * that the merkle root then refuses. */
    uint8_t input[HASKOIN_INDEXER_SCAN_INPUT];
};

/*
 * An output that pays to an address. 28 bytes, with no gap between the
 * fields, and each number with its most significant byte first. The first
 * 20 bytes are its sort key: the outputs of an address in the order of
 * the chain.
 */
struct haskoin_indexer_scan_funding {
    uint8_t key[HASKOIN_INDEXER_SCAN_ADDRESS_KEY];
    /* the number of the transaction of the output */
    uint8_t tx[HASKOIN_INDEXER_SCAN_NUMBER];
    /* The position of the output among the outputs of its block: the
     * count of the outputs of the transactions before, plus its index in
     * its transaction. With the number of the first output of the block,
     * it is the number of the output in the chain. */
    uint8_t position[HASKOIN_INDEXER_SCAN_NUMBER];
    /* the amount in satoshis, a number of 64 bits, with
     * HASKOIN_INDEXER_SCAN_TOKEN_MARK when the output holds tokens, and
     * its index at HASKOIN_INDEXER_SCAN_INDEX_SHIFT */
    uint8_t amount[8];
};

/*
 * How many history records of a transaction an input is compared with
 * before it gets one: the last ones. A transaction often spends several
 * outputs of one address, whose records would be the same bytes, and the
 * history of an address holds each transaction once. A record that is not
 * written is not routed, not written to the drive, not read back and not
 * sorted.
 *
 * Only the last ones are compared, so that a transaction of thousands of
 * inputs costs no more an input than another. Step 4 of the first build
 * drops the repeats that are left.
 */
#define HASKOIN_INDEXER_SCAN_REPEATS 8

/*
 * A transaction that spends an output of an address. 16 bytes, with no
 * gap between the fields: the first 16 bytes of a funding record, and a
 * sort key as they are. An address that a transaction spends from with
 * several inputs has one record or more, and fewer than inputs when they
 * are near each other (HASKOIN_INDEXER_SCAN_REPEATS).
 */
struct haskoin_indexer_scan_history {
    uint8_t key[HASKOIN_INDEXER_SCAN_ADDRESS_KEY];
    /* the number of the transaction of the input, with its most
     * significant byte first */
    uint8_t tx[HASKOIN_INDEXER_SCAN_NUMBER];
};

/*
 * A group of undo entries: the record of the flat file of the groups of
 * the index, which the first build writes from this array as it is. 8
 * bytes, with no gap between the fields, and each number with its least
 * significant byte first, on any processor.
 */
struct haskoin_indexer_scan_undo_group {
    /* the offset of the first entry of the group in the undo data of its
     * block, after the count of the entries */
    uint8_t offset[4];
    /* the CRC-32C of the bytes of the group: from its first entry to the
     * first entry of the next group, or to the end of the undo data */
    uint8_t crc[4];
};

/* A count of records for each array of a scan with records. */
struct haskoin_indexer_scan_counts {
    /* the places of the transactions, the starts of their ids and their
     * whole ids */
    size_t txs;
    size_t spends;
    size_t fundings;
    size_t histories;
    size_t groups;
};

/*
 * The arrays that a scan with records fills. 17 fields of the size of a
 * pointer, with no gap between them. tx_places, tx_ids and whole_ids all
 * have room for capacity.txs records. A pointer may be NULL when its
 * capacity is 0.
 */
struct haskoin_indexer_scan_records {
    struct haskoin_indexer_scan_tx_place *tx_places;
    struct haskoin_indexer_scan_tx_id *tx_ids;
    struct haskoin_indexer_scan_whole_id *whole_ids;
    struct haskoin_indexer_scan_spend *spends;
    struct haskoin_indexer_scan_funding *fundings;
    struct haskoin_indexer_scan_history *histories;
    struct haskoin_indexer_scan_undo_group *undo_groups;
    /* the room of each array, from the caller */
    struct haskoin_indexer_scan_counts capacity;
    /* the records that the call wrote to each array */
    struct haskoin_indexer_scan_counts count;
};

/*
 * The most records of each kind that a block of "block_size" bytes can
 * have: the room that haskoin_indexer_scan_records wants before it scans
 * such a block. A transaction takes 60 bytes or more, an input 41, and an
 * output that pays to an address 13: 8 of amount, 1 of size, and a script
 * of 4 bytes or more. A group of undo entries has a transaction at least.
 */
void haskoin_indexer_scan_room(uint32_t block_size,
                               struct haskoin_indexer_scan_counts *room);

/*
 * Scans blocks of one block file with their undo records: step 2 of the
 * first build.
 *
 * "block_data" is the bytes of the block file and "undo_data" those of the
 * undo file with the same number, both unmasked. "kinds" is the kinds of
 * address of the network: enum haskoin_indexer_scan_address_kinds.
 * "group_size" is the count of undo entries of a group, 1 or more; with
 * 0, the scan writes no group.
 *
 * The call sets "records->count" to 0, then scans the jobs in their
 * order. The records of a block follow, in each array, those of the
 * blocks before it that were not refused, and "results" gives the counts
 * of each block. Inside a block, the records of each array are in the
 * order of the transactions, then of their inputs or outputs. A block
 * that is refused leaves no record, and changes nothing for the others.
 *
 * The call stops before the first block for which an array has not the
 * room of haskoin_indexer_scan_room left. It gives that block the status
 * HASKOIN_INDEXER_SCAN_NO_ROOM and returns its index: the count of the
 * jobs that are done, scanned or refused, each with its result. The
 * caller takes the records out of the arrays and calls again with the
 * jobs that are left. When the call returns 0 with jobs to do, the arrays
 * are too small for the first block, whatever they hold. Returns
 * "job_count" when every job is done.
 *
 * The buffers and the arrays must not overlap. No pointer may be NULL
 * unless its size, its count or its capacity is 0.
 */
size_t haskoin_indexer_scan_records(
    const uint8_t *block_data, size_t block_size,
    const uint8_t *undo_data, size_t undo_size,
    const struct haskoin_indexer_scan_job *jobs, size_t job_count,
    uint32_t kinds, uint32_t group_size,
    struct haskoin_indexer_scan_records *records,
    struct haskoin_indexer_scan_block *results);

/* ---- The mask of the files ---- */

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
