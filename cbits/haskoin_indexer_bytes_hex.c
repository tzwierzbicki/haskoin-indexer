/*
 * Bytes in hex. haskoin_indexer_bytes_hex.h says why and how to use it.
 */

#include "haskoin_indexer_bytes_hex.h"

/* The bytes of one round: the loops of this count become a few vector
 * instructions of any processor, at -O2 of GCC. */
#define ROUND 16

/* The character of a number below 16. */
static inline uint8_t digit(uint8_t half)
{
    return (uint8_t)(half + '0' + (half > 9 ? 'a' - '0' - 10 : 0));
}

void haskoin_indexer_bytes_hex(uint8_t *restrict hex,
                               const uint8_t *restrict bytes, size_t size)
{
    size_t i = 0;
    for (; size - i >= ROUND; i += ROUND) {
        uint8_t halves[2 * ROUND];
        for (size_t at = 0; at < ROUND; at++) {
            halves[2 * at] = bytes[i + at] >> 4;
            halves[2 * at + 1] = bytes[i + at] & 15;
        }
        for (size_t at = 0; at < 2 * ROUND; at++)
            hex[2 * i + at] = digit(halves[at]);
    }
    for (; i < size; i++) {
        hex[2 * i] = digit(bytes[i] >> 4);
        hex[2 * i + 1] = digit(bytes[i] & 15);
    }
}
