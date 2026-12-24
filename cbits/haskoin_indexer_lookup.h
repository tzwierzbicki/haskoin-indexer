/*
 * The lookup kernel of haskoin-indexer: finds the record of a key in the
 * sorted files of the index, and in sorted records in memory.
 *
 * Why: every small question of a wallet looks up a key: a balance the key
 * of its address, in two files and in two arrays of the tip layer, and a
 * transaction the first bytes of its id. A lookup in Haskell took a buffer
 * of 4,096 bytes for each page that it read, which the runtime allocates
 * under the lock of its storage, and walked the records of the page a
 * value at a time. Here the page is read into the stack of the call, and
 * only what the question wants leaves it.
 *
 * A sorted file is the one of Sediment.Run: blocks of 4,096 bytes at most,
 * but for a block whose records have one key, and a table in memory with an
 * entry for each block: its first key, then the offset of the block in 6
 * bytes, most significant first.
 *
 * The keys are the first bytes of hashes, evenly spread, so the place of a
 * key among sorted keys is guessed from its value (interpolation): 4 to 5
 * looks at the 12 million entries of the address file of mainnet, where
 * halving takes 23, most of them in memory that no cache holds. Keys that
 * are not evenly spread cost a halving after a few guesses, and never a
 * wrong answer.
 *
 * What these functions do not decide. A page that is not in the memory of
 * the system gives HASKOIN_INDEXER_COLD, with the read noted: the caller
 * waits for it with others and asks again (haskoin_indexer_cold.h). A file
 * of another size, a record that is not one, and a file system that cannot
 * say what is in memory give HASKOIN_INDEXER_LOOKUP_UNDECIDED: the caller
 * then asks its own path, which names what is damaged
 * (Haskoin.Indexer.Files.Address.Lookup and Haskoin.Indexer.Files.Txids).
 * So a call never waits for a drive, and there is one place for the words
 * of each defect.
 *
 * No byte outside the page or the table is read, whatever they hold. No
 * function allocates memory or keeps a state.
 *
 * Haskoin.Indexer.Kernel.Lookup is the Haskell binding.
 */

#ifndef HASKOIN_INDEXER_LOOKUP_H
#define HASKOIN_INDEXER_LOOKUP_H

#include <stddef.h>
#include <stdint.h>

#include "haskoin_indexer_cold.h"

/* The most bytes of a block of several keys: Sediment.Run.blockSize. */
#define HASKOIN_INDEXER_LOOKUP_BLOCK 4096

/* Bytes of an address key, and of the start of an id with its number. */
#define HASKOIN_INDEXER_LOOKUP_ADDRESS_KEY 12
#define HASKOIN_INDEXER_LOOKUP_ID_KEY 8
#define HASKOIN_INDEXER_LOOKUP_ID_RECORD 12

/* What a lookup answers, when it is not a count. */
#define HASKOIN_INDEXER_LOOKUP_UNDECIDED (-1)
#define HASKOIN_INDEXER_LOOKUP_ABSENT 0
#define HASKOIN_INDEXER_LOOKUP_FOUND 1

/*
 * Reads up to "size" bytes at the place "at" of a file into "buffer", from
 * the memory of the system only, and gives their count, -1 when the first
 * one is not there, or -2 when the system cannot say: sediment_cached_read
 * of the library sediment. A parameter, so that a check gives a file of its
 * own.
 */
typedef haskoin_indexer_cached_read haskoin_indexer_lookup_read;

/*
 * The rank of the first of "count" sorted records whose key is not below
 * the key sought, or, with "above", is above it: "count" when there is
 * none. A record has "stride" bytes, and its key is its first "key_size",
 * 8 at least.
 */
size_t haskoin_indexer_lookup_rank(const uint8_t *records, size_t count,
                                   size_t stride, const uint8_t *key,
                                   size_t key_size, int above);

/*
 * The start of a record of an address, and where the record is: the
 * fields of Haskoin.Indexer.Files.Address.Record.Start, whose head has the
 * layout of a record.
 */
struct haskoin_indexer_lookup_start {
    /* bytes of the record */
    uint64_t size;
    uint64_t tx_count;
    uint64_t unspent_count;
    uint64_t received;
    uint64_t balance;
    uint64_t spent_count;
    uint64_t spent_amount;
    /* offsets in the record */
    uint64_t unspent_at;
    uint64_t spent_at;
    uint64_t directory_at;
    uint64_t history_at;
    /* the offset of the record in the file */
    uint64_t place;
    /* bytes of the record that the call wrote, from its first one */
    uint64_t held;
};

/*
 * Finds the record of an address in a sorted file of addresses, whose
 * table "keys" has "blocks" entries and whose records end at "end".
 * "recent" is 1 for the recent file, whose records have more fields.
 *
 * FOUND fills "start", and writes to "record" the first bytes of the
 * record, those that its block holds and "room" of them at most: "record"
 * may be NULL when "room" is 0. ABSENT when the file has no record of the
 * key. HASKOIN_INDEXER_COLD fills "cold" alone, which may be the memory of
 * the answer.
 */
int haskoin_indexer_lookup_address(const uint8_t *keys, size_t blocks,
                                   uint64_t end,
                                   haskoin_indexer_lookup_read read, int fd,
                                   int recent, const uint8_t *key,
                                   struct haskoin_indexer_lookup_start *start,
                                   uint8_t *record, size_t room,
                                   struct haskoin_indexer_cold_read *cold);

/*
 * Finds the transactions whose id starts with 8 bytes in a sorted file of
 * ids: gives their count, and writes their numbers in the order of the
 * file, rising. UNDECIDED too when there are more than "room".
 * HASKOIN_INDEXER_COLD fills "cold" alone, which may be the memory of the
 * answer.
 */
int haskoin_indexer_lookup_ids(const uint8_t *keys, size_t blocks,
                               uint64_t end, haskoin_indexer_lookup_read read,
                               int fd, const uint8_t *key, uint32_t *numbers,
                               size_t room,
                               struct haskoin_indexer_cold_read *cold);

#endif
