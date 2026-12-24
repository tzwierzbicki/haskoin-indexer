/*
 * The hex kernel of haskoin-indexer: writes hashes as the JSON of the
 * answers shows them, in hex, last byte first, each between quotes.
 *
 * Why: a block of 10,000 transactions lists 10,000 ids. Each written byte
 * by byte in Haskell, from a value of its own on the heap, took most of
 * the time of the answer. The ids are 32 bytes each, one after the other,
 * in the table of ids and in the tip layer, so one call writes the list.
 *
 * The contract. "to" has room for HASKOIN_INDEXER_HEX_ITEM bytes for each
 * hash, less one, and nothing is written past them. "hashes" has 32 bytes
 * for each. Neither needs an alignment.
 */

#ifndef HASKOIN_INDEXER_HEX_H
#define HASKOIN_INDEXER_HEX_H

#include <stddef.h>
#include <stdint.h>

/* The bytes of an item of a list: 64 of hex, two quotes and a comma. */
#define HASKOIN_INDEXER_HEX_ITEM 67

/* The implementations. They write the same bytes. */
enum haskoin_indexer_hex_impl {
    /* two digits at a time from a table, on any processor */
    HASKOIN_INDEXER_HEX_PORTABLE = 0,
    /* 16 bytes at a time, on x86-64 with SSSE3 */
    HASKOIN_INDEXER_HEX_SSSE3 = 1
};

/* Writes "count" hashes with a comma between two of them, with one
 * implementation. 0, and nothing is written, when this processor cannot
 * run it, else 1. */
int haskoin_indexer_hex_list_with(int impl, uint8_t *to,
                                  const uint8_t *hashes, size_t count);

/* The same with the fastest implementation of this processor. */
void haskoin_indexer_hex_list(uint8_t *to, const uint8_t *hashes,
                              size_t count);

#endif
