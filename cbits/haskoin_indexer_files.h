/*
 * The records of the flat files of the index, as a kernel that answers a
 * question reads them: blocks.dat, txs.dat, spenders.dat, ids.dat and
 * undo-groups.dat. A private header: only the C files of this folder
 * include it.
 *
 * Why: the formats belong to Haskell, which writes them and says in the
 * head of each module of Haskoin.Indexer.Files what they are and why. The
 * fetch of a transaction (haskoin_indexer_fetch.c) reads five of them in
 * one call, and the rows of a page (haskoin_indexer_rows.c) two, so all that
 * C knows of them is here, in one place, and
 * Haskoin.Indexer.Settled.CachedTxsSpec compares it with the readers in
 * Haskell on every transaction of the regtest chains of both nodes. The
 * two sorted files are in haskoin_indexer_lookup.c.
 *
 * Every number has its least significant byte first. Each function reads
 * the bytes of one record, which the caller has whole.
 */

#ifndef HASKOIN_INDEXER_FILES_H
#define HASKOIN_INDEXER_FILES_H

#include <stdint.h>

#include "haskoin_indexer_parse.h"

/* Bytes of a record of each file. */
enum files_record {
    FILES_BLOCK = 180,
    FILES_TX = 8,
    FILES_SPENDER = 6,
    FILES_ID = 32,
    FILES_UNDO_GROUP = 8,
};

/* Where bytes are in the node's files. */
struct files_place {
    uint32_t file;
    uint32_t offset;
    uint32_t size;
};

/* What a question about a transaction needs of its block: a part of
 * Haskoin.Indexer.Files.Blocks.BlockEntry. */
struct files_block {
    uint32_t time;
    struct files_place block;
    /* a size of 0 for a block that has no undo data */
    struct files_place undo;
    uint32_t first_tx;
    uint32_t tx_count;
    uint32_t output_count;
    uint64_t first_output;
};

static inline uint32_t files_number(const uint8_t *at)
{
    return (uint32_t)little_endian(at, 4);
}

static inline struct files_place files_place_at(const uint8_t *at)
{
    struct files_place place = {files_number(at), files_number(at + 4),
                                files_number(at + 8)};
    return place;
}

/* A record of blocks.dat. The header of the block is its first 80 bytes,
 * and holds the time at its byte 68. */
static inline struct files_block files_block_at(const uint8_t *at)
{
    struct files_block block = {
        .time = files_number(at + 68),
        .block = files_place_at(at + 80),
        .undo = files_place_at(at + 92),
        .first_tx = files_number(at + 104),
        .tx_count = files_number(at + 108),
        .output_count = files_number(at + 112),
        .first_output = little_endian(at + 120, 8),
    };
    return block;
}

/* A record of txs.dat: where a transaction starts in its block, and the
 * position of its first output among those of the block. */
struct files_tx {
    uint32_t offset;
    uint32_t first_output;
};

static inline struct files_tx files_tx_at(const uint8_t *at)
{
    struct files_tx tx = {files_number(at), files_number(at + 4)};
    return tx;
}

/* A record of spenders.dat: the number of the transaction that spends an
 * output, and the index of its input. A number that is not below the count
 * of the settled transactions is no spender. */
struct files_spender {
    uint32_t tx;
    uint32_t input;
};

static inline struct files_spender files_spender_at(const uint8_t *at)
{
    struct files_spender spender = {files_number(at),
                                    (uint32_t)little_endian(at + 4, 2)};
    return spender;
}

/* A record of undo-groups.dat: where a group of undo entries starts in the
 * undo data of its block, and the CRC-32C of its bytes. */
struct files_undo_group {
    uint32_t offset;
    uint32_t crc;
};

static inline struct files_undo_group files_undo_group_at(const uint8_t *at)
{
    struct files_undo_group group = {files_number(at), files_number(at + 4)};
    return group;
}

#endif
