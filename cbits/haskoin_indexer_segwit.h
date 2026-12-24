/*
 * The reader of SegWit addresses of haskoin-indexer: the witness program
 * of an address from its text in Bech32 or Bech32m (BIP 173, BIP 350).
 *
 * Why: a question of 100 balances names 100 addresses of 42 to 62
 * characters, and to read them took a fifth of its time in haskoin-core,
 * which passes over each text twice, and which writes each address again
 * for the answer. This reads a text in one pass, and takes only the text
 * that haskoin-core would write, so that the answer copies it.
 *
 * What it does not take is not refused: a text in capitals, of another
 * form or of another network, or that is no address, gives
 * HASKOIN_INDEXER_SEGWIT_OTHER, and haskoin-core decides
 * (Haskoin.Indexer.Web.AddressText).
 *
 * Haskoin.Indexer.Kernel.SegWit is the Haskell binding.
 */

#ifndef HASKOIN_INDEXER_SEGWIT_H
#define HASKOIN_INDEXER_SEGWIT_H

#include <stddef.h>
#include <stdint.h>

/* The most bytes of a witness program. */
#define HASKOIN_INDEXER_SEGWIT_PROGRAM 40

#define HASKOIN_INDEXER_SEGWIT_OTHER (-1)

/*
 * Reads the address in the "size" bytes from "offset" of "text", of a
 * network whose addresses start with the "prefix_size" bytes of "prefix"
 * and "1", all in small letters. Writes the witness program, which has 40
 * bytes at most, and gives 256 times the witness version plus the count of
 * bytes of the program.
 */
int haskoin_indexer_segwit_read(const uint8_t *text, size_t offset,
                                size_t size, const uint8_t *prefix,
                                size_t prefix_size,
                                uint8_t program[HASKOIN_INDEXER_SEGWIT_PROGRAM]);

#endif
