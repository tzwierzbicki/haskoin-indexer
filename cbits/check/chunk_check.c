/*
 * A check of the chunk kernel, for run.sh, which compiles it with the
 * address and undefined-behaviour sanitizers. For each kind of record, it
 * makes records whose numbers are near each other, at a limit of the
 * layout or anything, and
 *
 *   - encodes them, and decodes the chunks to the same records;
 *   - decodes one and two chunks from bytes that end anywhere, and to
 *     memory that has room for fewer records: only whole chunks that fit
 *     are read;
 *   - decodes a chunk with a bit changed, which must be refused;
 *   - decodes a chunk with bytes changed and the checksum made right
 *     again, which may give anything, but reads and writes nothing
 *     outside its memory. Without the right checksum, no check after it
 *     would run.
 *
 * Each array is an allocation of its exact size, so that an access outside
 * one is caught. Prints what failed and exits with 1, or exits with 0.
 */

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "haskoin_indexer_chunk.h"
#include "haskoin_indexer_crc32c.h"

#define ROUNDS 3000
#define MAX_COUNT 40

static const size_t sizes[3] = {22, 28, 16};
static int failures = 0;

static void check(int right, const char *what, int kind, size_t count)
{
    if (!right && failures++ < 20)
        printf("FAIL %s: kind %d, %zu records\n", what, kind, count);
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

/* An allocation of exactly "size" bytes, to be freed with free(). */
static uint8_t *exact(size_t size)
{
    uint8_t *memory = malloc(size + (size == 0));
    if (memory == NULL) {
        printf("no memory\n");
        exit(1);
    }
    return memory;
}

static uint8_t *copy_of(const uint8_t *bytes, size_t size)
{
    uint8_t *copy = exact(size);
    if (size > 0)
        memcpy(copy, bytes, size);
    return copy;
}

/* Records of any bytes, of which many are 0 or ff */
static uint8_t *some_records(size_t size)
{
    uint8_t *records = exact(size);
    unsigned zeros = (unsigned)(next_random() % 10);
    for (size_t i = 0; i < size; i++) {
        uint64_t random = next_random();
        records[i] = random % 10 < zeros ? 0
                     : random % 3 == 0   ? 0xff
                                         : (uint8_t)(random >> 32);
    }
    return records;
}

/* The chunk of the records in memory of its exact size */
static uint8_t *chunk_of(int kind, const uint8_t *records, size_t count,
                         size_t *size)
{
    uint8_t *room = exact(haskoin_indexer_chunk_room(kind, count));
    *size = haskoin_indexer_chunk_encode(kind, records, count, room);
    uint8_t *chunk = copy_of(room, *size);
    free(room);
    return chunk;
}

/* Decodes "size" bytes to room for "capacity" records, both exact. The
 * records are for the caller to free. */
static int decoded(int kind, const uint8_t *bytes, size_t size, size_t capacity,
                   uint8_t **records, size_t *used, size_t *count)
{
    uint8_t *input = copy_of(bytes, size);
    *records = exact(capacity * sizes[kind]);
    int status = haskoin_indexer_chunk_decode(kind, input, size, *records,
                                              capacity, used, count);
    free(input);
    check(*used <= size && *count <= capacity, "the counts of a decoder", kind,
          *count);
    return status;
}

/* Two chunks, one after the other, cut at any byte, with any room */
static void check_whole(int kind, const uint8_t *first, size_t first_count,
                        const uint8_t *second, size_t second_count)
{
    size_t all = (first_count + second_count) * sizes[kind];
    uint8_t *records = exact(all);
    memcpy(records, first, first_count * sizes[kind]);
    memcpy(records + first_count * sizes[kind], second,
           second_count * sizes[kind]);
    size_t a_size, b_size;
    uint8_t *a = chunk_of(kind, first, first_count, &a_size);
    uint8_t *b = chunk_of(kind, second, second_count, &b_size);
    uint8_t *both = exact(a_size + b_size);
    memcpy(both, a, a_size);
    memcpy(both + a_size, b, b_size);

    size_t cut = next_random() % 4 == 0 ? a_size + b_size
                                        : next_random() % (a_size + b_size + 1);
    size_t room = next_random() % 4 == 0
                      ? next_random() % (first_count + second_count + 1)
                      : first_count + second_count;
    size_t used, count, want_used = 0, want = 0;
    if (cut >= a_size && room >= first_count) {
        want_used = a_size;
        want = first_count;
        if (cut == a_size + b_size && room == first_count + second_count) {
            want_used += b_size;
            want += second_count;
        }
    }
    uint8_t *back;
    int status = decoded(kind, both, cut, room, &back, &used, &count);
    check(status == HASKOIN_INDEXER_CHUNK_OK && used == want_used &&
              count == want && memcmp(back, records, want * sizes[kind]) == 0,
          "whole chunks", kind, first_count + second_count);
    free(back);
    free(both);
    free(b);
    free(a);
    free(records);
}

static void check_damaged(int kind, const uint8_t *records, size_t count)
{
    size_t size, used, back_count;
    uint8_t *chunk = chunk_of(kind, records, count, &size), *back;

    size_t bit = next_random() % (8 * size);
    chunk[bit / 8] ^= (uint8_t)(1u << bit % 8);
    int status = decoded(kind, chunk, size, count, &back, &used, &back_count);
    /* A larger size is a chunk whose bytes are not all there, and a larger
     * count one whose records have no room */
    check(back_count == 0 && used == 0 &&
              (status == HASKOIN_INDEXER_CHUNK_DAMAGED || bit < 64),
          "a changed bit", kind, count);
    free(back);
    chunk[bit / 8] ^= (uint8_t)(1u << bit % 8);

    /* Any bytes after the size, under a right checksum. The count is often
     * left as it was, so that the records are read. */
    for (unsigned i = 0; i < 1 + next_random() % 4; i++)
        chunk[(next_random() % 3 == 0 ? 4 : 12) +
              next_random() % (size - 4 - 12)] = (uint8_t)next_random();
    uint32_t crc = haskoin_indexer_crc32c(chunk, size - 4);
    for (unsigned i = 0; i < 4; i++)
        chunk[size - 4 + i] = (uint8_t)(crc >> 8 * i);
    decoded(kind, chunk, size, count + next_random() % 3, &back, &used,
            &back_count);
    free(back);
    free(chunk);
}

int main(void)
{
    for (int round = 0; round < ROUNDS; round++)
        for (int kind = 0; kind < 3; kind++) {
            size_t first = 1 + next_random() % MAX_COUNT;
            size_t second = 1 + next_random() % MAX_COUNT;
            uint8_t *a = some_records(first * sizes[kind]);
            uint8_t *b = some_records(second * sizes[kind]);
            check_whole(kind, a, first, b, second);
            check_damaged(kind, a, first);
            free(a);
            free(b);
        }
    if (failures > 0)
        printf("%d failures\n", failures);
    return failures > 0;
}
