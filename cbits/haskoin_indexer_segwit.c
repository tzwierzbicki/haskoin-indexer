/*
 * The witness program of a SegWit address from its text.
 * haskoin_indexer_segwit.h says why and how to use it.
 */

#include "haskoin_indexer_segwit.h"

#define OTHER HASKOIN_INDEXER_SEGWIT_OTHER

/* The most characters of an address, and those of its checksum. */
#define LONGEST 90
#define CHECKSUM 6

/* What the checksum of a whole text comes to, in Bech32 and in Bech32m. */
#define BECH32 1u
#define BECH32M 0x2bc830a3u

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

/* What the 5 bits that leave the checksum add to it: the generator of BIP
 * 173 times each value of 5 bits. */
static const uint32_t generator[32] = {
    0x00000000, 0x3b6a57b2, 0x26508e6d, 0x1d3ad9df, 0x1ea119fa, 0x25cb4e48,
    0x38f19797, 0x039bc025, 0x3d4233dd, 0x0628646f, 0x1b12bdb0, 0x2078ea02,
    0x23e32a27, 0x18897d95, 0x05b3a44a, 0x3ed9f3f8, 0x2a1462b3, 0x117e3501,
    0x0c44ecde, 0x372ebb6c, 0x34b57b49, 0x0fdf2cfb, 0x12e5f524, 0x298fa296,
    0x1756516e, 0x2c3c06dc, 0x3106df03, 0x0a6c88b1, 0x09f74894, 0x329d1f26,
    0x2fa7c6f9, 0x14cd914b,
};

/* Takes the next 5 bits into a checksum. */
static inline uint32_t step(uint32_t checksum, uint32_t value)
{
    return (checksum & 0x1ffffff) << 5 ^ value ^ generator[checksum >> 25];
}

int haskoin_indexer_segwit_read(const uint8_t *text, size_t offset,
                                size_t size, const uint8_t *prefix,
                                size_t prefix_size,
                                uint8_t program[HASKOIN_INDEXER_SEGWIT_PROGRAM])
{
    /* The version, and a program of a byte at least, are 3 characters */
    if (size > LONGEST || size < prefix_size + 1 + 3 + CHECKSUM)
        return OTHER;
    const uint8_t *at = text + offset, *end = at + size;
    uint32_t checksum = 1;
    for (size_t i = 0; i < prefix_size; i++) {
        if (at[i] != prefix[i])
            return OTHER;
        checksum = step(checksum, prefix[i] >> 5);
    }
    checksum = step(checksum, 0);
    for (size_t i = 0; i < prefix_size; i++)
        checksum = step(checksum, prefix[i] & 31);
    at += prefix_size;
    if (*at++ != '1')
        return OTHER;
    uint32_t version = (uint32_t)value_of[*at++] - 1;
    if (version > 16)
        return OTHER;
    checksum = step(checksum, version);

    /* The bits read and not yet written are the low ones of "bits" */
    uint32_t bits = 0;
    unsigned left = 0;
    size_t written = 0;
    for (; at < end - CHECKSUM; at++) {
        uint32_t value = (uint32_t)value_of[*at] - 1;
        if (value > 31)
            return OTHER;
        checksum = step(checksum, value);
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
        checksum = step(checksum, value);
    }
    if (checksum != (version == 0 ? BECH32 : BECH32M))
        return OTHER;
    return (int)(version << 8 | (uint32_t)written);
}
