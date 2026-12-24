/*
 * A check of the reader of SegWit addresses, for run.sh, which compiles it
 * with the address and undefined-behaviour sanitizers.
 *
 *   - Examples of BIP 173 and BIP 350: the version and the program.
 *   - The same texts with a character changed, or cut short, and texts of
 *     random characters: not taken, and no access outside the text, the
 *     prefix or the program, each an allocation of its exact size. The
 *     checksum finds each change of up to four characters.
 *   - The table of the checksum: a value of a group six steps ahead, by the
 *     steps of BIP 173.
 *
 * Prints what failed and exits with 1, or exits with 0.
 */

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "haskoin_indexer_bech32.h"
#include "haskoin_indexer_segwit.h"

static int failures = 0;

static void fail(const char *what, const char *text)
{
    if (failures++ < 20)
        printf("FAIL %s: %s\n", what, text);
}

/* Reads "size" characters of a text, after 3 that are not of it. */
static int read_text(const char *text, size_t size, const char *prefix,
                     uint8_t *program)
{
    size_t prefix_size = strlen(prefix);
    uint8_t *own = malloc(size + 3), *own_prefix = malloc(prefix_size);
    uint8_t *room = malloc(HASKOIN_INDEXER_SEGWIT_PROGRAM);
    if (own == NULL || own_prefix == NULL || room == NULL)
        exit(1);
    memset(own, 'x', 3);
    memcpy(own + 3, text, size);
    memcpy(own_prefix, prefix, prefix_size);
    int found = haskoin_indexer_segwit_read(own, 3, size, own_prefix,
                                            prefix_size, room);
    if (found >= 0)
        memcpy(program, room, (size_t)(found & 255));
    free(room);
    free(own_prefix);
    free(own);
    return found;
}

static const struct {
    const char *prefix, *text;
    int version;
    const char *program;
} valid[] = {
    {"bc", "bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4", 0,
     "751e76e8199196d454941c45d1b3a323f1433bd6"},
    {"tb", "tb1qrp33g0q5c5txsp9arysrx4k6zdkfs4nce4xj0gdcccefvpysxf3q0sl5k7",
     0, "1863143c14c5166804bd19203356da136c985678cd4d27a1b8c6329604903262"},
    {"bc",
     "bc1pw508d6qejxtdg4y5r3zarvary0c5xw7kw508d6qejxtdg4y5r3zarvary0c5xw7kt5nd6y",
     1,
     "751e76e8199196d454941c45d1b3a323f1433bd6751e76e8199196d454941c45d1b3a323f1433bd6"},
    {"bc", "bc1sw50qgdz25j", 16, "751e"},
    {"bc", "bc1zw508d6qejxtdg4y5r3zarvaryvaxxpcs", 2,
     "751e76e8199196d454941c45d1b3a323"},
    {"bc", "bc1p0xlxvlhemja6c4dqv22uapctqupfhlxm9h8z3k2e72q4k9hcz7vqzk5jj0",
     1, "79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798"},
};

/* Texts of BIP 173 and BIP 350 that are not addresses, or that the reader
 * leaves to haskoin-core */
static const char *const other[] = {
    "BC1QW508D6QEJXTDG4Y5R3ZARVARY0C5XW7KV8F3T4",
    "tb1qw508d6qejxtdg4y5r3zarvary0c5xw7kxpjzsx",
    "bc1p0xlxvlhemja6c4dqv22uapctqupfhlxm9h8z3k2e72q4k9hcz7vqh2y7hd",
    "bc1p38j9r5y49hruaue7wxjce0updqjuyyx0kh56v8s25huc6995vvpql3jow4",
    "bc1zw508d6qejxtdg4y5r3zarvaryvqyzf3du",
    "bc1gmk9yu",
    "bc1",
    "",
};

/* Six steps of BIP 173 with groups of zeros, as its text gives them. */
static uint32_t six_steps(uint32_t checksum)
{
    static const uint32_t generator[5] = {0x3b6a57b2, 0x26508e6d, 0x1ea119fa,
                                          0x3d4233dd, 0x2a1462b3};
    for (int step = 0; step < 6; step++) {
        uint32_t top = checksum >> 25;
        checksum = (checksum & 0x1ffffff) << 5;
        for (int i = 0; i < 5; i++)
            checksum ^= (top >> i & 1) ? generator[i] : 0;
    }
    return checksum;
}

int main(void)
{
    for (int place = 0; place < 6; place++)
        for (uint32_t value = 0; value < 32; value++)
            if (bech32_ahead[place][value] != six_steps(value << (5 * place)))
                fail("the table of the checksum", "");
    static const char charset[] = "qpzry9x8gf2tvdw0s3jn54khce6mua7l";
    uint8_t program[HASKOIN_INDEXER_SEGWIT_PROGRAM];
    for (size_t i = 0; i < sizeof valid / sizeof *valid; i++) {
        size_t size = strlen(valid[i].text);
        int found = read_text(valid[i].text, size, valid[i].prefix, program);
        char hex[2 * HASKOIN_INDEXER_SEGWIT_PROGRAM + 1] = "";
        for (int b = 0; found >= 0 && b < (found & 255); b++)
            sprintf(hex + 2 * b, "%02x", program[b]);
        if (found >> 8 != valid[i].version || strcmp(hex, valid[i].program) != 0)
            fail("an address", valid[i].text);
        for (size_t at = 0; at < size; at++) {
            char text[100];
            for (int c = 1; c < 256; c++) {
                strcpy(text, valid[i].text);
                if (text[at] == (char)c)
                    continue;
                text[at] = (char)c;
                if (read_text(text, size, valid[i].prefix, program) >= 0)
                    fail("a changed address", text);
            }
            if (read_text(valid[i].text, at, valid[i].prefix, program) >= 0)
                fail("an address cut short", valid[i].text);
        }
    }
    for (size_t i = 0; i < sizeof other / sizeof *other; i++)
        if (read_text(other[i], strlen(other[i]), "bc", program) >= 0)
            fail("a text to leave", other[i]);
    /* Any length: past the longest program and the longest text too */
    srand(1);
    for (size_t size = 0; size < 200; size++)
        for (int t = 0; t < 50; t++) {
            char text[201] = "bc1";
            for (size_t at = 3; at < size; at++)
                text[at] = charset[rand() % 32];
            read_text(text, size, "bc", program);
        }
    printf("segwit: %d failures\n", failures);
    return failures > 0;
}
