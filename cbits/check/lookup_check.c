/*
 * A check of the lookup kernel, for run.sh, which compiles it with the
 * address and undefined-behaviour sanitizers.
 *
 *   - The rank of a key among sorted records, against a walk of all of
 *     them: evenly spread keys, keys that are all in one place, and
 *     records of equal keys.
 *   - Files of addresses and of ids made here, with the table of their
 *     blocks: every key of a file, and keys that it does not have. When
 *     nothing is in memory, the read of the block of the key is noted.
 *   - The same files with a few bytes changed, in the records and in the
 *     table: any answer, and no access outside the memory. A file that is
 *     shorter than its table says is undecided.
 *
 * The table, the file and the room of the answer are each an allocation of
 * its exact size, so that an access outside one is caught.
 *
 * Prints what failed and exits with 1, or exits with 0.
 */

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "haskoin_indexer_lookup.h"

#define ROOM 1024

static int failures = 0;

static void fail(const char *what, size_t which)
{
    if (failures++ < 20)
        printf("FAIL %s: %zu\n", what, which);
}

/* splitmix64: a fixed sequence of numbers that look random */
static uint64_t seed = 0x9216d5d98979fb1bu;

static uint64_t next_random(void)
{
    uint64_t z = (seed += 0x9e3779b97f4a7c15u);
    z = (z ^ (z >> 30)) * 0xbf58476d1ce4e5b9u;
    z = (z ^ (z >> 27)) * 0x94d049bb133111ebu;
    return z ^ (z >> 31);
}

/* An allocation of exactly "size" bytes, to be freed with free(). */
static void *exact(size_t size)
{
    void *memory = malloc(size + (size == 0));
    if (memory == NULL) {
        printf("no memory\n");
        exit(1);
    }
    return memory;
}

static void put(uint8_t *at, size_t size, uint64_t number)
{
    for (size_t i = 0; i < size; i++)
        at[i] = (uint8_t)(number >> (8 * (size - 1 - i)));
}

/* The one file that the kernel reads here */
static const uint8_t *file_bytes;
static size_t file_size;

static int64_t read_file(int fd, void *buffer, size_t size, uint64_t at)
{
    (void)fd;
    if (at > file_size)
        return 0;
    size_t left = file_size - (size_t)at, got = size < left ? size : left;
    memcpy(buffer, file_bytes + at, got);
    return (int64_t)got;
}

static int64_t read_nothing(int fd, void *buffer, size_t size, uint64_t at)
{
    (void)fd, (void)buffer, (void)size, (void)at;
    return -1;
}

static int by_bytes(const void *a, const void *b)
{
    return memcmp(a, b, 12);
}

/* The rank among "count" records of 12 bytes, keys of 12 bytes and of 8 */
static void check_rank(size_t count, int spread)
{
    uint8_t *records = exact(12 * count);
    for (size_t i = 0; i < count; i++) {
        /* spread over all numbers, in a corner of them, or few keys */
        uint64_t key = next_random();
        key = spread == 0 ? key : spread == 1 ? key >> 40 : key % 5;
        put(records + 12 * i, 8, key);
        put(records + 12 * i + 8, 4, next_random() % 3);
    }
    qsort(records, count, 12, by_bytes);
    for (size_t t = 0; t < 40; t++) {
        uint8_t *key = exact(12);
        if (count > 0 && t % 2 == 0) {
            memcpy(key, records + 12 * (next_random() % count), 12);
        } else {
            put(key, 8, spread == 0 ? next_random() : next_random() % 9);
            put(key + 8, 4, next_random() % 4);
        }
        for (size_t size = 8; size <= 12; size += 4)
            for (int above = 0; above <= 1; above++) {
                size_t rank = 0;
                while (rank < count &&
                       memcmp(records + 12 * rank, key, size) < above)
                    rank++;
                if (haskoin_indexer_lookup_rank(records, count, 12, key, size,
                                                above) != rank)
                    fail("rank", count);
            }
        free(key);
    }
    free(records);
}

/* Writes a number of variable length, and gives its size. */
static size_t put_number(uint8_t *at, uint64_t number)
{
    size_t size = 1;
    for (uint64_t rest = number >> 7; rest > 0; rest >>= 7)
        size++;
    for (size_t i = 0; i < size; i++)
        at[i] = (uint8_t)((number >> (7 * (size - 1 - i)) & 0x7f) |
                          (i + 1 < size ? 0x80 : 0));
    return size;
}

/* A sorted file and its table */
struct made {
    uint8_t *file, *keys;
    size_t size, blocks, records;
    size_t *places;
};

static void free_made(struct made *made)
{
    free(made->file);
    free(made->keys);
    free(made->places);
}

/* Cuts the records into blocks of 4,096 bytes at most, one record at
 * least, and copies all to memory of the exact size. */
static struct made cut(const uint8_t *bytes, size_t size, size_t *places,
                       size_t records, size_t key_size)
{
    size_t stride = key_size + 6, blocks = 0, from = 0;
    uint8_t *keys = exact(stride * records);
    for (size_t i = 0; i < records; i++) {
        size_t end = i + 1 < records ? places[i + 1] : size;
        if (i == 0 || end - from > 4096) {
            from = places[i];
            memcpy(keys + stride * blocks, bytes + from, key_size);
            put(keys + stride * blocks++ + key_size, 6, from);
        }
    }
    struct made made = {exact(size), exact(stride * blocks), size, blocks,
                        records, places};
    memcpy(made.file, bytes, size);
    memcpy(made.keys, keys, stride * blocks);
    free(keys);
    return made;
}

/* A file of addresses with even keys, and lists that are not real */
static struct made make_addresses(size_t records, int recent)
{
    uint8_t *bytes = exact(records * 7000);
    size_t *places = exact(records * sizeof *places), size = 0;
    for (size_t i = 0; i < records; i++) {
        uint8_t start[70];
        size_t txs = 1 + next_random() % 3, outputs = next_random() % 3, at = 0;
        if (next_random() % 50 == 0)
            txs = 1500, outputs = 200;
        size_t spent = recent ? next_random() % 3 : 0;
        at += put_number(start + at, txs);
        at += put_number(start + at, outputs);
        at += put_number(start + at, 1000 + i);
        if (outputs > 0)
            at += put_number(start + at, 500 + i);
        if (recent)
            at += put_number(start + at, spent);
        if (spent > 0)
            at += put_number(start + at, 300 + i);
        size_t lists = 16 * (outputs + spent) + (txs > 1024 ? 12 : 0) + txs + 3;
        places[i] = size;
        put(bytes + size, 8, (UINT64_MAX / records) * i);
        put(bytes + size + 8, 4, 2 * i);
        size += 12;
        size += put_number(bytes + size, at + lists);
        memcpy(bytes + size, start, at);
        memset(bytes + size + at, 0x2a, lists);
        size += at + lists;
    }
    struct made made = cut(bytes, size, places, records, 12);
    free(bytes);
    return made;
}

/* The read that the last call missed */
static struct haskoin_indexer_cold_read cold;

static int find_address(const struct made *made, int recent,
                        const uint8_t *key, haskoin_indexer_lookup_read read,
                        struct haskoin_indexer_lookup_start *start)
{
    uint8_t *own = exact(12), *record = exact(ROOM);
    memcpy(own, key, 12);
    file_bytes = made->file;
    file_size = made->size;
    int found = haskoin_indexer_lookup_address(made->keys, made->blocks,
                                               made->size, read, 0, recent,
                                               own, start, record, ROOM, &cold);
    if (found == HASKOIN_INDEXER_LOOKUP_FOUND) {
        if (start->held > ROOM || start->place + start->held > made->size ||
            memcmp(record, made->file + start->place, start->held) != 0)
            fail("bytes of a record", start->place);
        struct haskoin_indexer_lookup_start alone;
        if (haskoin_indexer_lookup_address(made->keys, made->blocks,
                                           made->size, read, 0, recent, own,
                                           &alone, NULL, 0, &cold) != found ||
            alone.place != start->place || alone.held != 0)
            fail("a start with no room", start->place);
    }
    free(own);
    free(record);
    return found;
}

static void check_addresses(size_t records, int recent)
{
    struct made made = make_addresses(records, recent);
    struct haskoin_indexer_lookup_start start;
    for (size_t i = 0; i < records; i++) {
        uint8_t key[12];
        size_t end = i + 1 < records ? made.places[i + 1] : made.size;
        memcpy(key, made.file + made.places[i], 12);
        if (find_address(&made, recent, key, read_file, &start) !=
                HASKOIN_INDEXER_LOOKUP_FOUND ||
            start.place != made.places[i] || start.size != end - start.place ||
            start.received != 1000 + i ||
            start.balance != (start.unspent_count > 0 ? 500 + i : 0) ||
            start.spent_amount != (start.spent_count > 0 ? 300 + i : 0))
            fail("an address of the file", i);
        /* The keys end with an even number: no key ends with an odd one */
        key[11] |= 1;
        if (find_address(&made, recent, key, read_file, &start) !=
            HASKOIN_INDEXER_LOOKUP_ABSENT)
            fail("an address that the file does not have", i);
        if (find_address(&made, recent, key, read_nothing, &start) !=
                HASKOIN_INDEXER_COLD ||
            cold.size > 4096 || cold.at + cold.size > made.size ||
            cold.at > made.places[i] || made.places[i] >= cold.at + cold.size)
            fail("a page that is not in memory", i);
    }
    /* A file that lost its last byte */
    if (records > 0) {
        uint8_t key[12];
        memcpy(key, made.file + made.places[records - 1], 12);
        struct made shorter = made;
        shorter.file = exact(made.size - 1);
        memcpy(shorter.file, made.file, made.size - 1);
        file_bytes = shorter.file;
        file_size = made.size - 1;
        uint8_t *record = exact(ROOM);
        size_t last = made.size - made.places[records - 1];
        int found = haskoin_indexer_lookup_address(
            made.keys, made.blocks, made.size, read_file, 0, recent, key,
            &start, record, ROOM, &cold);
        if (last <= 4096 && found != HASKOIN_INDEXER_LOOKUP_UNDECIDED)
            fail("a file cut short", records);
        free(record);
        free(shorter.file);
    }
    /* Damage: any answer, inside the memory */
    for (int t = 0; t < 4000 && records > 0; t++) {
        uint8_t key[12];
        memcpy(key, made.file + made.places[next_random() % records], 12);
        size_t at = next_random() % made.size;
        size_t in_keys = next_random() % (18 * made.blocks);
        uint8_t old = made.file[at], old_key = made.keys[in_keys];
        made.file[at] = (uint8_t)next_random();
        if (t % 4 == 0)
            made.keys[in_keys] = (uint8_t)next_random();
        find_address(&made, recent, key, read_file, &start);
        made.file[at] = old;
        made.keys[in_keys] = old_key;
    }
    free_made(&made);
}

/* A file of ids where the id of rank i is that of rank i / "same" */
static void check_ids(size_t records, size_t same)
{
    uint8_t *bytes = exact(12 * records);
    size_t *places = exact(records * sizeof *places);
    for (size_t i = 0; i < records; i++) {
        places[i] = 12 * i;
        put(bytes + 12 * i, 8, (UINT64_MAX / records) * (i - i % same));
        put(bytes + 12 * i + 8, 4, i);
    }
    /* The records of one id are in one block: 336 is a multiple of each
     * "same", and a block has 336 records */
    size_t blocks = (records + 335) / 336;
    uint8_t *keys = exact(14 * blocks), *file = exact(12 * records);
    for (size_t b = 0; b < blocks; b++) {
        memcpy(keys + 14 * b, bytes + 12 * 336 * b, 8);
        put(keys + 14 * b + 8, 6, 12 * 336 * b);
    }
    memcpy(file, bytes, 12 * records);
    file_bytes = file;
    file_size = 12 * records;
    uint32_t *numbers = exact(4 * 4);
    for (size_t i = 0; i < records; i++) {
        size_t first = i - i % same;
        size_t count = records - first < same ? records - first : same;
        int found = haskoin_indexer_lookup_ids(keys, blocks, file_size,
                                               read_file, 0, bytes + 12 * i,
                                               numbers, 4, &cold);
        if (count > 4 ? found != HASKOIN_INDEXER_LOOKUP_UNDECIDED
                      : found != (int)count)
            fail("the count of an id", i);
        for (int n = 0; n < found; n++)
            if (numbers[n] != first + (size_t)n)
                fail("a number of an id", i);
        uint8_t other[8];
        memcpy(other, bytes + 12 * i, 8);
        other[7] ^= 1;
        if (haskoin_indexer_lookup_ids(keys, blocks, file_size, read_file, 0,
                                       other, numbers, 4, &cold) !=
            HASKOIN_INDEXER_LOOKUP_ABSENT)
            fail("an id that the file does not have", i);
    }
    for (int t = 0; t < 4000 && records > 0; t++) {
        size_t at = next_random() % file_size;
        size_t in_keys = next_random() % (14 * blocks);
        uint8_t old = file[at], old_key = keys[in_keys];
        file[at] = (uint8_t)next_random();
        if (t % 4 == 0)
            keys[in_keys] = (uint8_t)next_random();
        haskoin_indexer_lookup_ids(keys, blocks, file_size, read_file, 0,
                                   bytes + 12 * (next_random() % records),
                                   numbers, 4, &cold);
        file[at] = old;
        keys[in_keys] = old_key;
    }
    free(numbers);
    free(file);
    free(keys);
    free(places);
    free(bytes);
}

int main(void)
{
    for (size_t count = 0; count <= 3000; count += 1 + count / 3)
        for (int spread = 0; spread <= 2; spread++)
            check_rank(count, spread);
    for (int recent = 0; recent <= 1; recent++) {
        check_addresses(0, recent);
        check_addresses(1, recent);
        check_addresses(40, recent);
        check_addresses(900, recent);
    }
    check_ids(0, 1);
    check_ids(1, 1);
    check_ids(1500, 1);
    check_ids(1500, 3);
    check_ids(1500, 6);
    printf("lookup: %d failures\n", failures);
    return failures > 0;
}
