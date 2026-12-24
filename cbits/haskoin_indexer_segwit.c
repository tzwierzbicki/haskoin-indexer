/*
 * The witness program of a SegWit address from its text.
 * haskoin_indexer_segwit.h says why and how to use it.
 */

#include "haskoin_indexer_bech32.h"
#include "haskoin_indexer_segwit.h"

#define OTHER HASKOIN_INDEXER_SEGWIT_OTHER

/* The most characters of an address. */
#define LONGEST 90

/* One more than the value of a character of the data, and 0 for a
 * character that the data cannot have, "1" and the capitals among them. */
static const uint8_t value_of[256] = {
    ['q'] = 1, ['p'] = 2, ['z'] = 3, ['r'] = 4, ['y'] = 5, ['9'] = 6,
    ['x'] = 7, ['8'] = 8, ['g'] = 9, ['f'] = 10, ['2'] = 11, ['t'] = 12,
    ['v'] = 13, ['d'] = 14, ['w'] = 15, ['0'] = 16, ['s'] = 17, ['3'] = 18,
    ['j'] = 19, ['n'] = 20, ['5'] = 21, ['4'] = 22, ['k'] = 23, ['h'] = 24,
    ['c'] = 25, ['e'] = 26, ['6'] = 27, ['m'] = 28, ['u'] = 29, ['a'] = 30,
    ['7'] = 31, ['l'] = 32,
};

int haskoin_indexer_segwit_read(const uint8_t *text, size_t offset,
                                size_t size, const uint8_t *prefix,
                                size_t prefix_size,
                                uint8_t program[HASKOIN_INDEXER_SEGWIT_PROGRAM])
{
    /* The version, and a program of a byte at least, are 3 characters */
    if (size > LONGEST || size < prefix_size + 1 + 3 + BECH32_GROUPS)
        return OTHER;
    const uint8_t *at = text + offset, *end = at + size;
    for (size_t i = 0; i < prefix_size; i++)
        if (at[i] != prefix[i])
            return OTHER;
    at += prefix_size;
    if (*at++ != '1')
        return OTHER;
    uint32_t version = (uint32_t)value_of[*at++] - 1;
    if (version > 16)
        return OTHER;
    uint32_t checksum = bech32_step(bech32_prefix(prefix, prefix_size), version);

    /* The bits read and not yet written are the low ones of "bits" */
    uint32_t bits = 0;
    unsigned left = 0;
    size_t written = 0;
    for (; at < end - BECH32_GROUPS; at++) {
        uint32_t value = (uint32_t)value_of[*at] - 1;
        if (value > 31)
            return OTHER;
        checksum = bech32_step(checksum, value);
        bits = bits << 5 | value;
        left += 5;
        if (left >= 8) {
            if (written == HASKOIN_INDEXER_SEGWIT_PROGRAM)
                return OTHER;
            left -= 8;
            program[written++] = (uint8_t)(bits >> left);
        }
    }
    /* What is left is padding: under 5 bits, all zero */
    if (left >= 5 || (bits & ((1u << left) - 1)) != 0)
        return OTHER;
    for (; at < end; at++) {
        uint32_t value = (uint32_t)value_of[*at] - 1;
        if (value > 31)
            return OTHER;
        checksum = bech32_step(checksum, value);
    }
    if (checksum != (version == 0 ? BECH32 : BECH32M))
        return OTHER;
    return (int)(version << 8 | (uint32_t)written);
}
