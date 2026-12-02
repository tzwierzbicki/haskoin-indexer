/*
 * A check of the CRC-32C kernel, for run.sh, which compiles it with the
 * address and undefined-behaviour sanitizers. It computes the CRC of every
 * length from 0 to MAX_SIZE bytes at every alignment, with each
 * implementation the processor can run. Each message lies at the very end
 * of its own allocation, so that a read past its end is caught.
 *
 * The CRCs of the standard messages are written out: "123456789", the
 * check value of every CRC, and the four messages of 32 bytes of RFC 3720,
 * appendix B.4. For the other messages the implementations must agree
 * with each other.
 *
 * Prints what failed and exits with 1, or exits with 0.
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "haskoin_indexer_crc32c.h"

#define MAX_SIZE 300
#define MAX_OFFSET 16

static int failures = 0;

static void fail(const char *what, int impl, size_t size, size_t offset)
{
    if (failures++ < 20)
        printf("FAIL %s: implementation %d, %zu bytes at offset %zu\n", what,
               impl, size, offset);
}

/* A fixed message of "size" bytes, at the end of an allocation of
 * "offset" + "size" bytes. Free it with free(message - offset). */
static uint8_t *message(size_t size, size_t offset)
{
    uint8_t *start = malloc(offset + size + (offset + size == 0));
    uint8_t *m = start + offset;
    uint32_t x = 0x9e3779b9u ^ (uint32_t)size;
    for (size_t i = 0; i < size; i++) {
        x ^= x << 13;
        x ^= x >> 17;
        x ^= x << 5;
        m[i] = (uint8_t)x;
    }
    return m;
}

/* The standard messages and their CRCs. */
static void check_vectors(int impl)
{
    uint8_t zeros[32], ones[32], rising[32], falling[32];
    for (int i = 0; i < 32; i++) {
        zeros[i] = 0;
        ones[i] = 0xff;
        rising[i] = (uint8_t)i;
        falling[i] = (uint8_t)(31 - i);
    }
    struct {
        const char *name;
        const uint8_t *data;
        size_t size;
        uint32_t crc;
    } vectors[] = {
        {"no byte", NULL, 0, 0},
        {"123456789", (const uint8_t *)"123456789", 9, 0xe3069283},
        {"32 zeros", zeros, 32, 0x8a9136aa},
        {"32 bytes ff", ones, 32, 0x62a8ab43},
        {"32 rising bytes", rising, 32, 0x46dd794e},
        {"32 falling bytes", falling, 32, 0x113fdb5c},
    };
    for (size_t i = 0; i < sizeof vectors / sizeof vectors[0]; i++) {
        uint32_t crc = 0;
        if (!haskoin_indexer_crc32c_with(impl, vectors[i].data, vectors[i].size, &crc) ||
            crc != vectors[i].crc)
            fail(vectors[i].name, impl, vectors[i].size, 0);
    }
}

/* Every implementation gives the CRC of the portable one, and so does the
 * function that chooses. */
static void check_message(size_t size, size_t offset)
{
    uint8_t *m = message(size, offset);
    uint32_t portable = 0;
    haskoin_indexer_crc32c_with(HASKOIN_INDEXER_CRC32C_PORTABLE, m, size, &portable);
    for (int impl = 0; impl <= HASKOIN_INDEXER_CRC32C_SSE42; impl++) {
        uint32_t crc = 0;
        if (haskoin_indexer_crc32c_with(impl, m, size, &crc) && crc != portable)
            fail("agrees with the portable one", impl, size, offset);
    }
    if (haskoin_indexer_crc32c(m, size) != portable)
        fail("the fastest agrees with the portable one", -1, size, offset);
    free(m - offset);
}

int main(void)
{
    uint32_t crc = 0;
    if (haskoin_indexer_crc32c_with(99, "x", 1, &crc) != 0)
        fail("an unknown implementation is refused", 99, 1, 0);

    for (int impl = 0; impl <= HASKOIN_INDEXER_CRC32C_SSE42; impl++) {
        if (haskoin_indexer_crc32c_available(impl)) {
            printf("implementation %d: checked\n", impl);
            check_vectors(impl);
        } else {
            printf("implementation %d: this processor cannot run it\n", impl);
        }
    }
    for (size_t size = 0; size <= MAX_SIZE; size++)
        for (size_t offset = 0; offset < MAX_OFFSET; offset++)
            check_message(size, offset);

    printf("crc32c: %d failures\n", failures);
    return failures > 0;
}
