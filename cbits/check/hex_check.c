/*
 * A check of the hex kernel, for run.sh, which compiles it with the
 * address and undefined-behaviour sanitizers. Each implementation that
 * the processor can run writes lists of 0 to MAX_COUNT hashes, whose bytes
 * take every value, from and to allocations of the exact size, so that a
 * read or a write out of them is caught. Each list is compared with the
 * one that printf writes, and one hash with its text written out here.
 *
 * Prints what failed and exits with 1, or exits with 0.
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "haskoin_indexer_hex.h"

#define MAX_COUNT 20

static int failures = 0;

/* The list of the hashes as printf writes it, with a byte 0 after it. */
static void expected_list(char *to, const uint8_t *hashes, size_t count)
{
    *to = 0;
    for (size_t i = 0; i < count; i++) {
        to += sprintf(to, i > 0 ? ",\"" : "\"");
        for (int at = 31; at >= 0; at--)
            to += sprintf(to, "%02x", hashes[32 * i + (size_t)at]);
        to += sprintf(to, "\"");
    }
}

static void check_list(int impl, size_t count)
{
    size_t size = count == 0 ? 0 : count * HASKOIN_INDEXER_HEX_ITEM - 1;
    uint8_t *hashes = malloc(32 * count + (count == 0));
    uint8_t *list = malloc(size + (size == 0));
    char *expected = malloc(size + 1);
    for (size_t i = 0; i < 32 * count; i++)
        hashes[i] = (uint8_t)(i * 7 + count);
    expected_list(expected, hashes, count);
    if (!haskoin_indexer_hex_list_with(impl, list, hashes, count) ||
        memcmp(list, expected, size) != 0) {
        printf("FAIL a list of %zu hashes: implementation %d\n", count, impl);
        failures++;
    }
    free(hashes);
    free(list);
    free(expected);
}

/* The hash of the first block of Bitcoin, as a node prints it. */
static void check_first_block(int impl)
{
    static const uint8_t hash[32] = {
        0x6f, 0xe2, 0x8c, 0x0a, 0xb6, 0xf1, 0xb3, 0x72, 0xc1, 0xa6, 0xa2,
        0x46, 0xae, 0x63, 0xf7, 0x4f, 0x93, 0x1e, 0x83, 0x65, 0xe1, 0x5a,
        0x08, 0x9c, 0x68, 0xd6, 0x19, 0x00, 0x00, 0x00, 0x00, 0x00};
    static const char text[] =
        "\"000000000019d6689c085ae165831e934ff763ae46a2a6c172b3f1b60a8ce26f\"";
    uint8_t list[66];
    if (!haskoin_indexer_hex_list_with(impl, list, hash, 1) ||
        memcmp(list, text, sizeof list) != 0) {
        printf("FAIL the first block: implementation %d\n", impl);
        failures++;
    }
}

int main(void)
{
    uint8_t none;
    for (int impl = HASKOIN_INDEXER_HEX_PORTABLE; impl <= HASKOIN_INDEXER_HEX_SSSE3; impl++) {
        if (!haskoin_indexer_hex_list_with(impl, &none, &none, 0)) {
            printf("implementation %d: not on this processor\n", impl);
            continue;
        }
        check_first_block(impl);
        for (size_t count = 0; count <= MAX_COUNT; count++)
            check_list(impl, count);
    }
    if (haskoin_indexer_hex_list_with(2, &none, &none, 0)) {
        printf("FAIL an implementation that is not there was run\n");
        failures++;
    }
    return failures != 0;
}
