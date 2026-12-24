/*
 * The checksum of Bech32 and Bech32m (BIP 173, BIP 350), for the C files
 * that write and read SegWit addresses: haskoin_indexer_json.c and
 * haskoin_indexer_segwit.c. A private header: only the C files of this
 * folder include it.
 *
 * Why: BIP 173 takes one group of five bits at a time into the checksum,
 * and each step waits for the one before: 64 steps for an address of a
 * witness program of 32 bytes. The checksum is the remainder of a division,
 * so what six steps make of it is the sum (exclusive or) of what they make
 * of each of its six groups, and a table gives these six at once. The groups
 * that the six steps take are added as they are. An address of 32 bytes is
 * so written in 62 ns in place of 150, and one of 20 bytes in 41 ns in
 * place of 101. The reader takes one group at a time all the same: its other
 * work fills the time between two steps, and six at a time gained nothing.
 */

#ifndef HASKOIN_INDEXER_BECH32_H
#define HASKOIN_INDEXER_BECH32_H

#include <stddef.h>
#include <stdint.h>

/* What the checksum of a whole address comes to, in Bech32 and in Bech32m. */
#define BECH32 1u
#define BECH32M 0x2bc830a3u

/* The groups of a checksum. */
#define BECH32_GROUPS 6

/* What a group of the checksum becomes after six steps: the row is the place
 * of the group, 0 for the last one, and the column its value. The first row
 * is also what the group that leaves the checksum adds in one step: the
 * generator of BIP 173 times each value. The check of the reader compares
 * the rows with the steps. */
static const uint32_t bech32_ahead[6][32] = {
    {
        0x00000000, 0x3b6a57b2, 0x26508e6d, 0x1d3ad9df, 0x1ea119fa, 0x25cb4e48,
        0x38f19797, 0x039bc025, 0x3d4233dd, 0x0628646f, 0x1b12bdb0, 0x2078ea02,
        0x23e32a27, 0x18897d95, 0x05b3a44a, 0x3ed9f3f8, 0x2a1462b3, 0x117e3501,
        0x0c44ecde, 0x372ebb6c, 0x34b57b49, 0x0fdf2cfb, 0x12e5f524, 0x298fa296,
        0x1756516e, 0x2c3c06dc, 0x3106df03, 0x0a6c88b1, 0x09f74894, 0x329d1f26,
        0x2fa7c6f9, 0x14cd914b,
    },
    {
        0x00000000, 0x1fd7e966, 0x3d3f76cc, 0x22e89faa, 0x2afaccb8, 0x352d25de,
        0x17c5ba74, 0x08125312, 0x07e1bd59, 0x1836543f, 0x3adecb95, 0x250922f3,
        0x2d1b71e1, 0x32cc9887, 0x1024072d, 0x0ff3ee4b, 0x0d537a9b, 0x128493fd,
        0x306c0c57, 0x2fbbe531, 0x27a9b623, 0x387e5f45, 0x1a96c0ef, 0x05412989,
        0x0ab2c7c2, 0x15652ea4, 0x378db10e, 0x285a5868, 0x20480b7a, 0x3f9fe21c,
        0x1d777db6, 0x02a094d0,
    },
    {
        0x00000000, 0x0424df38, 0x08491f79, 0x0c6dc041, 0x1086bbfb, 0x14a264c3,
        0x18cfa482, 0x1ceb7bba, 0x210d72ff, 0x2529adc7, 0x29446d86, 0x2d60b2be,
        0x318bc904, 0x35af163c, 0x39c2d67d, 0x3de60945, 0x129ec4f7, 0x16ba1bcf,
        0x1ad7db8e, 0x1ef304b6, 0x02187f0c, 0x063ca034, 0x0a516075, 0x0e75bf4d,
        0x3393b608, 0x37b76930, 0x3bdaa971, 0x3ffe7649, 0x23150df3, 0x2731d2cb,
        0x2b5c128a, 0x2f78cdb2,
    },
    {
        0x00000000, 0x22cb696d, 0x1782f6da, 0x35499fb7, 0x2d954cbd, 0x0f5e25d0,
        0x3a17ba67, 0x18dcd30a, 0x0bba3d53, 0x2971543e, 0x1c38cb89, 0x3ef3a2e4,
        0x262f71ee, 0x04e41883, 0x31ad8734, 0x1366ee59, 0x15f0fa8f, 0x373b93e2,
        0x02720c55, 0x20b96538, 0x3865b632, 0x1aaedf5f, 0x2fe740e8, 0x0d2c2985,
        0x1e4ac7dc, 0x3c81aeb1, 0x09c83106, 0x2b03586b, 0x33df8b61, 0x1114e20c,
        0x245d7dbb, 0x069614d6,
    },
    {
        0x00000000, 0x081318a1, 0x10263142, 0x183529e3, 0x204c6284, 0x285f7a25,
        0x306a53c6, 0x38794b67, 0x128ce428, 0x1a9ffc89, 0x02aad56a, 0x0ab9cdcb,
        0x32c086ac, 0x3ad39e0d, 0x22e6b7ee, 0x2af5af4f, 0x250dec50, 0x2d1ef4f1,
        0x352bdd12, 0x3d38c5b3, 0x05418ed4, 0x0d529675, 0x1567bf96, 0x1d74a737,
        0x37810878, 0x3f9210d9, 0x27a7393a, 0x2fb4219b, 0x17cd6afc, 0x1fde725d,
        0x07eb5bbe, 0x0ff8431f,
    },
    {
        0x00000000, 0x1cc20dda, 0x39841b9d, 0x25461647, 0x23983233, 0x3f5a3fe9,
        0x1a1c29ae, 0x06de2474, 0x17b4e16f, 0x0b76ecb5, 0x2e30faf2, 0x32f2f728,
        0x342cd35c, 0x28eede86, 0x0da8c8c1, 0x116ac51b, 0x2df966de, 0x313b6b04,
        0x147d7d43, 0x08bf7099, 0x0e6154ed, 0x12a35937, 0x37e54f70, 0x2b2742aa,
        0x3a4d87b1, 0x268f8a6b, 0x03c99c2c, 0x1f0b91f6, 0x19d5b582, 0x0517b858,
        0x2051ae1f, 0x3c93a3c5,
    },
};

/* Takes the next group into a checksum. */
static inline uint32_t bech32_step(uint32_t checksum, uint32_t group)
{
    return (checksum & 0x1ffffff) << 5 ^ group ^ bech32_ahead[0][checksum >> 25];
}

/* Takes six groups of zeros into a checksum. Six other groups are then
 * added to it as one number of 30 bits, the first group the highest. */
static inline uint32_t bech32_six(uint32_t checksum)
{
    return bech32_ahead[0][checksum & 31] ^ bech32_ahead[1][checksum >> 5 & 31] ^
           bech32_ahead[2][checksum >> 10 & 31] ^ bech32_ahead[3][checksum >> 15 & 31] ^
           bech32_ahead[4][checksum >> 20 & 31] ^ bech32_ahead[5][checksum >> 25];
}

/* The checksum of the prefix of an address and of the zero after it. */
static inline uint32_t bech32_prefix(const uint8_t *prefix, size_t size)
{
    uint32_t checksum = 1;
    for (size_t i = 0; i < size; i++)
        checksum = bech32_step(checksum, prefix[i] >> 5);
    checksum = bech32_step(checksum, 0);
    for (size_t i = 0; i < size; i++)
        checksum = bech32_step(checksum, prefix[i] & 31);
    return checksum;
}

/* Takes "count" groups into a checksum. */
static inline uint32_t bech32_groups(uint32_t checksum, const uint8_t *groups, size_t count)
{
    const uint8_t *end = groups + count;
    for (; (end - groups) % BECH32_GROUPS != 0; groups++)
        checksum = bech32_step(checksum, *groups);
    for (; groups < end; groups += BECH32_GROUPS)
        checksum = bech32_six(checksum) ^ (uint32_t)groups[0] << 25 ^ (uint32_t)groups[1] << 20 ^
                   (uint32_t)groups[2] << 15 ^ (uint32_t)groups[3] << 10 ^
                   (uint32_t)groups[4] << 5 ^ groups[5];
    return checksum;
}

#endif
