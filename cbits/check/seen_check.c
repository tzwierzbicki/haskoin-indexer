/*
 * A check of the coder of the seen set, for run.sh, which compiles it with
 * the address and undefined-behaviour sanitizers. At every width from 6 to
 * 12 bytes it codes sorted fingerprints of many densities, from one alone
 * to runs whose gaps need a parameter of nearly the whole width, with
 * duplicates among them, and output room of one block at a time or of
 * many; it decodes each block and compares the fingerprints with those
 * that went in, each once. It merges arrays that share fingerprints. And
 * it gives the decoder damaged blocks, each of which must be refused with
 * its status. Each array lies at the very end of its own allocation, so
 * that an access past its end is caught.
 *
 * Prints what failed, then the count of failures, and exits with 1 when
 * there is one.
 */

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "haskoin_indexer_seen.h"

#define BLOCK HASKOIN_INDEXER_SEEN_BLOCK
#define HEADER HASKOIN_INDEXER_SEEN_HEADER

__extension__ typedef unsigned __int128 u128;

static int failures = 0;

static void fail(const char *what, unsigned width, size_t count)
{
    if (failures++ < 20)
        printf("FAIL %s: width %u, %zu fingerprints\n", what, width, count);
}

/* splitmix64: a fixed sequence of numbers that look random */
static uint64_t seed = 0x243f6a8885a308d3u;

static uint64_t next_random(void)
{
    uint64_t z = (seed += 0x9e3779b97f4a7c15u);
    z = (z ^ (z >> 30)) * 0xbf58476d1ce4e5b9u;
    z = (z ^ (z >> 27)) * 0x94d049bb133111ebu;
    return z ^ (z >> 31);
}

/* "size" bytes at the end of an allocation of exactly that many, so that
 * a read or a write past them is caught. Free with release. */
static uint8_t *at_end(size_t size, void **allocation)
{
    uint8_t *memory = malloc(size > 0 ? size : 1);
    if (!memory) {
        printf("no memory\n");
        exit(2);
    }
    *allocation = memory;
    return memory + (size > 0 ? 0 : 1);
}

static u128 load(const uint8_t *bytes, unsigned width)
{
    u128 value = 0;
    for (unsigned i = 0; i < width; i++)
        value = value << 8 | bytes[i];
    return value;
}

static void store(uint8_t *bytes, unsigned width, u128 value)
{
    for (unsigned i = width; i-- > 0;) {
        bytes[i] = (uint8_t)value;
        value >>= 8;
    }
}

static int compare_u128(const void *a, const void *b)
{
    u128 x = *(const u128 *)a, y = *(const u128 *)b;
    return x < y ? -1 : x > y;
}

/*
 * "count" fingerprints of "width" bytes, in order, with duplicates: each
 * a random number below 2^(8 * width - spread_bits) shifted up, so that a
 * larger spread makes them denser, as a fold of few keys is sparse and a
 * merged run dense.
 */
static uint8_t *sorted_fingerprints(unsigned width, size_t count,
                                    unsigned dense_bits, void **allocation)
{
    u128 *values = malloc((count > 0 ? count : 1) * sizeof(u128));
    unsigned bits = 8 * width;
    for (size_t i = 0; i < count; i++) {
        u128 value = (u128)next_random() << 64 | next_random();
        value &= ((u128)1 << bits) - 1;
        value >>= dense_bits;
        /* one fingerprint in eight repeats the one before */
        if (i > 0 && next_random() % 8 == 0)
            value = values[i - 1];
        values[i] = value;
    }
    qsort(values, count, sizeof(u128), compare_u128);
    uint8_t *bytes = at_end(count * width, allocation);
    for (size_t i = 0; i < count; i++)
        store(bytes + i * width, width, values[i]);
    free(values);
    return bytes;
}

/* The fingerprints once each: the count left in place. */
static size_t distinct(uint8_t *bytes, unsigned width, size_t count)
{
    size_t kept = 0;
    for (size_t i = 0; i < count; i++)
        if (kept == 0 || memcmp(bytes + i * width, bytes + (kept - 1) * width, width) != 0)
            memmove(bytes + kept++ * width, bytes + i * width, width);
    return kept;
}

/*
 * Codes the fingerprints with room for "room" blocks at each call, decodes
 * every block, and compares.
 */
static void round_trip(unsigned width, size_t count, unsigned dense_bits,
                       unsigned part_bits, size_t room)
{
    void *input_memory, *blocks_memory, *firsts_memory, *decoded_memory;
    uint8_t *input = sorted_fingerprints(width, count, dense_bits, &input_memory);
    /* At most one block for each fingerprint, and one more */
    size_t most = count + 1;
    uint8_t *blocks = at_end(most * BLOCK, &blocks_memory);
    uint8_t *firsts = at_end(most * width, &firsts_memory);
    struct haskoin_indexer_seen_encoder *encoder =
        malloc(haskoin_indexer_seen_encoder_size());
    if (haskoin_indexer_seen_start(encoder, width, part_bits, count) != 0) {
        fail("start", width, count);
        return;
    }
    size_t made = 0, done = 0;
    while (done < count) {
        size_t taken, space = most - made < room ? most - made : room;
        int64_t written = haskoin_indexer_seen_encode(
            encoder, input + done * width, count - done, blocks + made * BLOCK,
            firsts + made * width, space, &taken);
        if (written < 0 || (written == 0 && taken == 0)) {
            fail("encode", width, count);
            return;
        }
        made += (size_t)written;
        done += taken;
    }
    made += (size_t)haskoin_indexer_seen_finish(encoder, blocks + made * BLOCK,
                                               firsts + made * width);
    free(encoder);

    size_t expected = distinct(input, width, count);
    uint8_t *decoded = at_end(expected * width, &decoded_memory);
    size_t got = 0;
    for (size_t b = 0; b < made; b++) {
        size_t in_block = (size_t)blocks[b * BLOCK] << 8 | blocks[b * BLOCK + 1];
        if (got + in_block > expected) {
            fail("more fingerprints than went in", width, count);
            break;
        }
        int64_t n = haskoin_indexer_seen_decode(blocks + b * BLOCK, firsts + b * width,
                                                width, decoded + got * width,
                                                expected - got);
        if (n != (int64_t)in_block) {
            fail("decode", width, count);
            break;
        }
        got += (size_t)n;
    }
    if (got != expected || memcmp(decoded, input, expected * width) != 0)
        fail("the fingerprints that come out are not those that went in", width, count);
    free(input_memory);
    free(blocks_memory);
    free(firsts_memory);
    free(decoded_memory);
}

/* A block of one gap whose code is given, at the width, to be refused
 * with a status. */
static void refused(const char *what, unsigned width, const uint8_t *block,
                    const uint8_t *first, size_t room, int status)
{
    void *out_memory;
    uint8_t *out = at_end(room * width, &out_memory);
    int64_t got = haskoin_indexer_seen_decode(block, first, width, out, room);
    if (got != -status)
        fail(what, width, room);
    free(out_memory);
}

static void damaged_blocks(unsigned width)
{
    void *block_memory, *first_memory;
    uint8_t *block = at_end(BLOCK, &block_memory);
    uint8_t *first = at_end(width, &first_memory);
    memset(first, 0, width);

    memset(block, 0, BLOCK);
    refused("a count of 0", width, block, first, 4, HASKOIN_INDEXER_SEEN_BAD_COUNT);

    memset(block, 0, BLOCK);
    block[0] = 0xff;
    block[1] = 0xff;
    refused("a count above the most", width, block, first, 70000,
            HASKOIN_INDEXER_SEEN_BAD_COUNT);

    memset(block, 0, BLOCK);
    block[1] = 3;
    refused("no room", width, block, first, 2, HASKOIN_INDEXER_SEEN_NO_ROOM);

    memset(block, 0, BLOCK);
    block[1] = 2;
    block[2] = (uint8_t)(8 * width);
    refused("a parameter of the width", width, block, first, 2,
            HASKOIN_INDEXER_SEEN_BAD_PARAMETER);

    /* Two fingerprints and no bit of 1: the code of the gap never ends */
    memset(block, 0, BLOCK);
    block[1] = 2;
    refused("a code past the end", width, block, first, 2,
            HASKOIN_INDEXER_SEEN_PAST_END);

    /* A bit of 1 at the last bit, and a parameter of 8: no room for the
     * remainder */
    memset(block, 0, BLOCK);
    block[1] = 2;
    block[2] = 8;
    block[BLOCK - 1] = 1;
    refused("a remainder past the end", width, block, first, 2,
            HASKOIN_INDEXER_SEEN_PAST_END);

    /* The largest fingerprint first, then a gap of 0 */
    memset(block, 0, BLOCK);
    block[1] = 2;
    block[HEADER] = 0x80;
    memset(first, 0xff, width);
    refused("a fingerprint past the largest", width, block, first, 2,
            HASKOIN_INDEXER_SEEN_TOO_LARGE);
    memset(first, 0, width);

    /* One fingerprint, and a bit of 1 after it */
    memset(block, 0, BLOCK);
    block[1] = 1;
    block[BLOCK - 1] = 1;
    refused("bits after the codes", width, block, first, 1,
            HASKOIN_INDEXER_SEEN_NOT_ZERO);

    free(block_memory);
    free(first_memory);
}

static void merges(unsigned width, size_t first_count, size_t second_count)
{
    void *a_memory, *b_memory, *out_memory;
    uint8_t *a = sorted_fingerprints(width, first_count, 8 * width - 20, &a_memory);
    uint8_t *b = sorted_fingerprints(width, second_count, 8 * width - 20, &b_memory);
    uint8_t *out = at_end((first_count + second_count) * width, &out_memory);
    int64_t got = haskoin_indexer_seen_merge(width, a, first_count, b, second_count, out);
    if (got < 0) {
        fail("merge", width, first_count + second_count);
        return;
    }
    for (int64_t i = 1; i < got; i++)
        if (load(out + (size_t)i * width, width) <= load(out + (size_t)(i - 1) * width, width))
            fail("a merge out of order", width, first_count + second_count);
    /* Every fingerprint of both is in the merge */
    size_t at = 0;
    for (int side = 0; side < 2; side++) {
        const uint8_t *in = side ? b : a;
        size_t count = side ? second_count : first_count;
        at = 0;
        for (size_t i = 0; i < count; i++) {
            while (at < (size_t)got && memcmp(out + at * width, in + i * width, width) < 0)
                at++;
            if (at == (size_t)got || memcmp(out + at * width, in + i * width, width) != 0) {
                fail("a merge lost a fingerprint", width, first_count + second_count);
                break;
            }
        }
    }
    free(a_memory);
    free(b_memory);
    free(out_memory);
}

int main(void)
{
    static const size_t counts[] = {0, 1, 2, 3, 100, 5000, 40000};
    for (unsigned width = HASKOIN_INDEXER_SEEN_MIN_WIDTH;
         width <= HASKOIN_INDEXER_SEEN_MAX_WIDTH; width++) {
        unsigned bits = 8 * width;
        for (size_t c = 0; c < sizeof counts / sizeof counts[0]; c++) {
            /* Sparse: the whole width. Dense: a few bits left. In between:
             * gaps whose remainders pass 64 bits at the wide widths. */
            unsigned denses[] = {0, bits / 3, bits - 24, bits - 6, bits - 1};
            for (size_t d = 0; d < sizeof denses / sizeof denses[0]; d++) {
                round_trip(width, counts[c], denses[d], 0, 64);
                round_trip(width, counts[c], denses[d], 0, 1);
            }
        }
        /* A count far below the truth, and parts of a range */
        round_trip(width, 20000, 0, 0, 3);
        round_trip(width, 20000, 0, 8, 3);
        round_trip(width, 20000, 0, bits, 3);
        damaged_blocks(width);
        merges(width, 0, 0);
        merges(width, 1, 0);
        merges(width, 0, 7);
        merges(width, 3000, 5000);
    }
    printf("seen: widths %d to %d bytes, %d failures\n", HASKOIN_INDEXER_SEEN_MIN_WIDTH,
           HASKOIN_INDEXER_SEEN_MAX_WIDTH, failures);
    return failures > 0;
}
