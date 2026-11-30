/*
 * A check of the scanner kernel, for run.sh, which compiles it with the
 * address and undefined-behaviour sanitizers. It scans the 250 blocks of
 * the regtest data of test/data/regtest, then damaged copies of them: cut
 * at a byte, and with a byte changed.
 *
 * What it proves is that the scanner reads and writes nothing outside its
 * buffers, whatever the bytes. So every block and every array of records
 * is an allocation of its exact size, which the address sanitizer guards
 * on both sides. That the results are right is the matter of the Haskell
 * tests, which compare them with the node and with the reference. Here a
 * whole block must give the merkle root of its header, a block that is cut
 * must be refused as cut, and the records of any block that is accepted
 * must lie inside it, one after the other.
 *
 * The regtest data is found from the place of this file, so the check
 * runs from any folder.
 *
 * Prints what failed and exits with 1, or exits with 0.
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "haskoin_indexer_scan.h"

#define HASH HASKOIN_INDEXER_SCAN_HASH
#define KEY HASKOIN_INDEXER_SCAN_KEY

/* The block files of the regtest data. */
#define FILE_COUNT 5

/* Blocks up to this size are damaged at every byte. Larger blocks are
 * damaged at every byte near their two ends, and at one byte in STRIDE in
 * between: the time is in proportion to the square of the size. */
#define SMALL_BLOCK 2000
#define NEAR_END 300
#define STRIDE 53

typedef struct haskoin_indexer_scan_place place_t;
typedef struct haskoin_indexer_scan_tx tx_t;
typedef struct haskoin_indexer_scan_block block_t;

static int failures = 0;

static void fail(const char *what, int file, size_t offset, size_t at)
{
    if (failures++ < 20)
        printf("FAIL %s: file %d, block at offset %zu, byte %zu\n", what,
               file, offset, at);
}

/* An allocation of exactly "size" bytes, so that the address sanitizer
 * sees a read or a write one byte outside. Never NULL. */
static void *exact(size_t size)
{
    void *memory = malloc(size > 0 ? size : 1);
    if (memory == NULL) {
        printf("out of memory\n");
        exit(1);
    }
    return memory;
}

/* The bytes of a file of the regtest data, to be freed by the caller. */
static uint8_t *read_file(const char *name, size_t *size)
{
    static const char here[] = __FILE__;
    const char *slash = strrchr(here, '/');
    char path[4096];
    snprintf(path, sizeof path, "%.*s/../../test/data/regtest/blocks/%s",
             slash ? (int)(slash - here) : 1, slash ? here : ".", name);
    FILE *file = fopen(path, "rb");
    if (file == NULL) {
        printf("cannot open %s\n", path);
        exit(1);
    }
    fseek(file, 0, SEEK_END);
    *size = (size_t)ftell(file);
    fseek(file, 0, SEEK_SET);
    uint8_t *bytes = exact(*size);
    if (fread(bytes, 1, *size, file) != *size) {
        printf("cannot read %s\n", path);
        exit(1);
    }
    fclose(file);
    return bytes;
}

static uint32_t little_endian(const uint8_t *bytes, unsigned width)
{
    uint32_t number = 0;
    for (unsigned i = 0; i < width; i++)
        number |= (uint32_t)bytes[i] << (8 * i);
    return number;
}

/* ---- The mask ---- */

/* The kernel against one byte at a time, on bytes at the very end of an
 * allocation, for every offset in the file from 0 to 16 and every size
 * from 0 to 40. */
static void check_unmask(const uint8_t key[KEY])
{
    for (size_t offset = 0; offset <= 16; offset++) {
        for (size_t size = 0; size <= 40; size++) {
            uint8_t *bytes = exact(size), *want = exact(size);
            for (size_t i = 0; i < size; i++) {
                bytes[i] = (uint8_t)(i * 37 + size);
                want[i] = bytes[i] ^ key[(offset + i) % KEY];
            }
            haskoin_indexer_scan_unmask(bytes, size, key, offset);
            if (memcmp(bytes, want, size) != 0)
                fail("unmask", -1, offset, size);
            free(bytes);
            free(want);
        }
    }
    /* No byte, and no buffer */
    haskoin_indexer_scan_unmask(NULL, 0, key, 3);
}

/* ---- One block ---- */

/* Scans a copy of the first "size" bytes of a block, in allocations of the
 * exact sizes, with the byte "at" changed by "change" when it is not 0.
 * Gives the records, to be freed by the caller. */
static tx_t *scan_copy(const uint8_t *block, size_t size, uint32_t tx_count,
                       size_t at, uint8_t change, block_t *result)
{
    uint8_t *copy = exact(size);
    tx_t *txs = exact(tx_count * sizeof *txs);
    place_t place = {0, (uint32_t)size, tx_count};
    memcpy(copy, block, size);
    if (change != 0)
        copy[at] ^= change;
    haskoin_indexer_scan_blocks(copy, size, &place, 1, txs, tx_count, result);
    free(copy);
    return txs;
}

/* The records of a block that was accepted lie inside the block, one
 * after the other from the end of the count to the end of the block, and
 * the totals of the block are theirs. */
static int records_fit(const tx_t *txs, const block_t *result, size_t size)
{
    uint64_t next = txs[0].offset, base = txs[0].offset;
    uint64_t inputs = 0, outputs = 0;
    for (uint32_t i = 0; i < result->tx_count; i++) {
        if (txs[i].offset != next || txs[i].base_size > txs[i].size ||
            txs[i].input_count == 0 || txs[i].output_count == 0)
            return 0;
        next += txs[i].size;
        base += txs[i].base_size;
        inputs += txs[i].input_count;
        outputs += txs[i].output_count;
    }
    return next == size && base == result->base_size &&
           inputs == result->input_count && outputs == result->output_count &&
           result->stopped_at == 0;
}

/* Whether a block is damaged at this byte: see SMALL_BLOCK. */
static int chosen(size_t at, size_t size)
{
    return size <= SMALL_BLOCK || at < NEAR_END || at + NEAR_END >= size ||
           at % STRIDE == 0;
}

/* A whole block: accepted, with the merkle root of its header, which is
 * at byte 36. Then refused for its count, with one transaction more and
 * one fewer. */
static void check_whole(const uint8_t *block, size_t size, uint32_t tx_count,
                        int file, size_t offset)
{
    block_t result;
    tx_t *txs = scan_copy(block, size, tx_count, 0, 0, &result);
    if (result.status != HASKOIN_INDEXER_SCAN_OK ||
        result.tx_count != tx_count || !records_fit(txs, &result, size))
        fail("a whole block is refused, or its records are wrong", file,
             offset, result.stopped_at);
    else if (memcmp(result.merkle_root, block + 36, HASH) != 0)
        fail("the merkle root is not the one of the header", file, offset, 0);
    free(txs);

    for (uint32_t wrong = tx_count - 1; wrong <= tx_count + 1; wrong += 2) {
        txs = scan_copy(block, size, wrong, 0, 0, &result);
        if (result.status != HASKOIN_INDEXER_SCAN_TX_COUNT)
            fail("a wrong count of transactions is accepted", file, offset,
                 wrong);
        free(txs);
    }
}

/* A block cut at a byte is refused as cut, at a place of what is left. */
static void check_cuts(const uint8_t *block, size_t size, uint32_t tx_count,
                       int file, size_t offset)
{
    for (size_t cut = 0; cut < size; cut++) {
        if (!chosen(cut, size))
            continue;
        block_t result;
        tx_t *txs = scan_copy(block, cut, tx_count, 0, 0, &result);
        if (result.status != HASKOIN_INDEXER_SCAN_TRUNCATED ||
            result.stopped_at > cut)
            fail("a cut block is not refused as cut", file, offset, cut);
        free(txs);
    }
}

/* A block with one byte changed is refused at a place inside it, or
 * accepted with records that lie inside it. */
static void check_changes(const uint8_t *block, size_t size,
                          uint32_t tx_count, int file, size_t offset)
{
    static const uint8_t changes[] = {0x01, 0x80, 0xff};
    for (size_t at = 0; at < size; at++) {
        if (!chosen(at, size))
            continue;
        for (size_t c = 0; c < sizeof changes; c++) {
            block_t result;
            tx_t *txs = scan_copy(block, size, tx_count, at, changes[c],
                                  &result);
            if (result.status == HASKOIN_INDEXER_SCAN_OK
                    ? !records_fit(txs, &result, size)
                    : result.stopped_at > size)
                fail("a changed block gives a place outside it", file, offset,
                     at);
            free(txs);
        }
    }
}

/* ---- A whole file ---- */

/* The blocks of an unmasked block file: a record is 4 magic bytes, the
 * size of the block in 4 bytes, and the block, which has the count of its
 * transactions at byte 80. Gives their count, at most "most". */
static size_t find_blocks(const uint8_t *bytes, size_t size, place_t *places,
                          size_t most)
{
    static const uint8_t magic[] = {0xfa, 0xbf, 0xb5, 0xda};
    size_t count = 0, at = 0;
    while (count < most && at <= size && size - at >= 8 + 81 &&
           memcmp(bytes + at, magic, 4) == 0) {
        uint32_t block_size = little_endian(bytes + at + 4, 4);
        const uint8_t *tx_count = bytes + at + 8 + 80;
        places[count].offset = at + 8;
        places[count].size = block_size;
        places[count].tx_count =
            *tx_count == 0xfd ? little_endian(tx_count + 1, 2) : *tx_count;
        count++;
        at += 8 + block_size;
    }
    return count;
}

/* All the blocks of a file in one call give what each block gives alone,
 * also when one more place is outside the file. With room for one record
 * fewer, the last block alone is refused. */
static void check_together(const uint8_t *bytes, size_t size,
                           const place_t *found, size_t count, int file)
{
    size_t tx_total = 0;
    place_t *places = exact((count + 1) * sizeof *places);
    memcpy(places, found, count * sizeof *places);
    places[count] = (place_t){size - 100, 101, 1};
    for (size_t i = 0; i < count; i++)
        tx_total += places[i].tx_count;

    tx_t *txs = exact((tx_total + 1) * sizeof *txs);
    block_t *results = exact((count + 1) * sizeof *results);
    size_t refused = haskoin_indexer_scan_blocks(bytes, size, places,
                                                 count + 1, txs, tx_total + 1,
                                                 results);
    if (refused != 1 || results[count].status != HASKOIN_INDEXER_SCAN_OUTSIDE)
        fail("a place outside the file is not refused alone", file, 0, refused);

    size_t first = 0;
    for (size_t i = 0; i < count; i++) {
        block_t alone;
        tx_t *alone_txs = scan_copy(bytes + places[i].offset, places[i].size,
                                    places[i].tx_count, 0, 0, &alone);
        if (memcmp(&alone, &results[i], sizeof alone) != 0 ||
            memcmp(alone_txs, txs + first,
                   places[i].tx_count * sizeof *txs) != 0)
            fail("a block scanned with others differs from the block alone",
                 file, places[i].offset, 0);
        free(alone_txs);
        first += places[i].tx_count;
    }
    free(txs);

    txs = exact((tx_total - 1) * sizeof *txs);
    refused = haskoin_indexer_scan_blocks(bytes, size, places, count, txs,
                                          tx_total - 1, results);
    if (refused != 1 ||
        results[count - 1].status != HASKOIN_INDEXER_SCAN_NO_ROOM)
        fail("records that do not fit are not refused", file, 0, refused);
    free(txs);
    free(results);
    free(places);
}

int main(void)
{
    size_t key_size, blocks = 0, txs = 0;
    uint8_t *key = read_file("xor.dat", &key_size);
    if (key_size != KEY) {
        printf("xor.dat has %zu bytes\n", key_size);
        return 1;
    }
    check_unmask(key);

    for (int file = 0; file < FILE_COUNT; file++) {
        char name[32];
        size_t size;
        place_t places[200];
        snprintf(name, sizeof name, "blk%05d.dat", file);
        uint8_t *bytes = read_file(name, &size);
        haskoin_indexer_scan_unmask(bytes, size, key, 0);
        size_t count = find_blocks(bytes, size, places, 200);
        for (size_t i = 0; i < count; i++) {
            const uint8_t *block = bytes + places[i].offset;
            check_whole(block, places[i].size, places[i].tx_count, file,
                        places[i].offset);
            check_cuts(block, places[i].size, places[i].tx_count, file,
                       places[i].offset);
            check_changes(block, places[i].size, places[i].tx_count, file,
                          places[i].offset);
            txs += places[i].tx_count;
        }
        check_together(bytes, size, places, count, file);
        blocks += count;
        free(bytes);
    }
    free(key);

    /* The regtest data has 250 blocks and 547 transactions */
    if (blocks != 250 || txs != 547)
        fail("the regtest data has not its 250 blocks and 547 transactions",
             -1, blocks, txs);
    printf("scan: %zu blocks, %zu transactions, %d failures\n", blocks, txs,
           failures);
    return failures > 0;
}
