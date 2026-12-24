/*
 * A check of the hex kernel, for run.sh, which compiles it with the
 * address and undefined-behaviour sanitizers: every byte at each place of
 * a run of each length up to 70, against printf, with the bytes and the
 * characters each in an allocation of its exact size.
 *
 * Prints what failed and exits with 1, or exits with 0.
 */

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "haskoin_indexer_bytes_hex.h"

int main(void)
{
    int failures = 0;
    for (size_t size = 0; size <= 70; size++)
        for (int first = 0; first < 256; first++) {
            uint8_t *bytes = malloc(size + (size == 0));
            uint8_t *hex = malloc(2 * size + (size == 0));
            char expected[2 * 70 + 1] = "";
            if (bytes == NULL || hex == NULL)
                return 1;
            for (size_t i = 0; i < size; i++) {
                bytes[i] = (uint8_t)((size_t)first + 37 * i);
                sprintf(expected + 2 * i, "%02x", bytes[i]);
            }
            haskoin_indexer_bytes_hex(hex, bytes, size);
            if (memcmp(hex, expected, 2 * size) != 0 && failures++ < 20)
                printf("FAIL %zu bytes from %d\n", size, first);
            free(hex);
            free(bytes);
        }
    printf("bytes_hex: %d failures\n", failures);
    return failures > 0;
}
