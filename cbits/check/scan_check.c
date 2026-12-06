/*
 * A check of the scanner kernel, for run.sh, which compiles it with the
 * address and undefined-behaviour sanitizers. It scans the 250 blocks of
 * the regtest data of test/data/regtest, then damaged copies of them: cut
 * at a byte, and with a byte changed. It does so with both scans: the scan
 * of the ids, and the scan with records, which also reads the undo record
 * of each block, whole, cut and changed. It also scans each transaction
 * alone, whole, cut, changed and with a byte after it.
 *
 * What it proves is that the scanner reads and writes nothing outside its
 * buffers, whatever the bytes. So every block, every undo record and
 * every array of records is an allocation of its exact size, which the
 * address sanitizer guards on both sides. That the results are right is
 * the matter of the Haskell tests, which compare them with the node and
 * with the reference. Here a whole block must give the merkle root of its
 * header, a block that is cut must be refused as cut, and the records of
 * any block that is accepted must lie inside it, one after the other. The
 * scans cut the undo entries into groups of GROUP_SIZE, so that block 131,
 * with 255 entries, has many groups and a last one that is not full.
 *
 * The regtest data is found from the place of this file, so the check
 * runs from any folder.
 *
 * Prints what failed and exits with 1, or exits with 0.
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "haskoin_indexer_crc32c.h"
#include "haskoin_indexer_scan.h"
#include "haskoin_indexer_sha256.h"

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

/* The undo entries of a group, for every scan with records. */
#define GROUP_SIZE 3

typedef struct haskoin_indexer_scan_place place_t;
typedef struct haskoin_indexer_scan_tx tx_t;
typedef struct haskoin_indexer_scan_block block_t;
typedef struct haskoin_indexer_scan_job job_t;
typedef struct haskoin_indexer_scan_records records_t;
typedef struct haskoin_indexer_scan_counts counts_t;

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

/* ---- One transaction alone ---- */

/* The scan of a copy of "size" bytes of a transaction, the byte at "at"
 * changed by "change", in an allocation of the exact size, with one byte
 * more when "extra" is 1. */
static uint32_t scan_tx_copy(const uint8_t *bytes, size_t size, size_t at,
                             uint8_t change, int extra, tx_t *tx,
                             uint32_t *stopped_at)
{
    uint8_t *copy = exact(size + extra);
    memcpy(copy, bytes, size);
    if (extra)
        copy[size] = 0;
    if (change != 0)
        copy[at] ^= change;
    uint32_t status = haskoin_indexer_scan_tx(copy, (uint32_t)(size + extra),
                                              tx, stopped_at);
    free(copy);
    return status;
}

/* Each transaction of a whole block, scanned alone: the record of the
 * block's scan, at offset 0. Then refused as cut at each byte, refused
 * for a byte after its lock time, and, with a byte changed, refused at a
 * place inside it or accepted with its size. */
static void check_alone(const uint8_t *block, size_t size, uint32_t tx_count,
                        int file, size_t offset)
{
    static const uint8_t changes[] = {0x01, 0x80, 0xff};
    block_t result;
    tx_t *txs = scan_copy(block, size, tx_count, 0, 0, &result);
    for (uint32_t i = 0;
         result.status == HASKOIN_INDEXER_SCAN_OK && i < tx_count; i++) {
        const uint8_t *bytes = block + txs[i].offset;
        size_t tx_size = txs[i].size;
        tx_t alone, expected = txs[i];
        uint32_t stopped_at;
        expected.offset = 0;
        if (scan_tx_copy(bytes, tx_size, 0, 0, 0, &alone, &stopped_at) !=
                HASKOIN_INDEXER_SCAN_OK ||
            memcmp(&alone, &expected, sizeof alone) != 0)
            fail("a transaction alone is not the one of its block", file,
                 offset, txs[i].offset);
        if (scan_tx_copy(bytes, tx_size, 0, 0, 1, &alone, &stopped_at) !=
                HASKOIN_INDEXER_SCAN_TRAILING ||
            stopped_at != tx_size)
            fail("a byte after a transaction is not refused", file, offset,
                 txs[i].offset);
        for (size_t at = 0; at < tx_size; at++) {
            if (!chosen(at, tx_size))
                continue;
            if (scan_tx_copy(bytes, at, 0, 0, 0, &alone, &stopped_at) !=
                    HASKOIN_INDEXER_SCAN_TRUNCATED ||
                stopped_at > at)
                fail("a cut transaction is not refused as cut", file, offset,
                     txs[i].offset + at);
            for (size_t c = 0; c < sizeof changes; c++) {
                uint32_t status = scan_tx_copy(bytes, tx_size, at, changes[c],
                                               0, &alone, &stopped_at);
                if (status == HASKOIN_INDEXER_SCAN_OK
                        ? alone.size != tx_size || alone.offset != 0
                        : stopped_at > tx_size)
                    fail("a changed transaction gives a place outside it",
                         file, offset, txs[i].offset + at);
            }
        }
    }
    free(txs);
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

/* ---- The scan with records ---- */

/* Bytes of the checksum that follows the undo data of a record. */
#define CHECKSUM 32

/* The number that these checks give the first transaction of a block. */
#define FIRST_TX 7

/* A block with its undo record. */
struct sample {
    const uint8_t *block;
    size_t block_size;
    uint32_t tx_count;
    /* the undo data, which its checksum follows, or NULL for a block with
     * no undo record */
    const uint8_t *undo;
    size_t undo_size;
};

/* How a sample is damaged before it is scanned. */
struct damage {
    /* the bytes of the block and of the undo data that are kept */
    size_t block_size, undo_size;
    /* The byte "block_at" is changed by "block_change" when it is not 0,
     * and the same for the undo data. */
    size_t block_at, undo_at;
    uint8_t block_change, undo_change;
};

static struct damage no_damage(const struct sample *s)
{
    return (struct damage){s->block_size, s->undo_size, 0, 0, 0, 0};
}

/* Arrays of exactly this capacity, to be freed with free_records. */
static records_t new_records(counts_t capacity)
{
    records_t records;
    records.tx_places = exact(capacity.txs * sizeof *records.tx_places);
    records.tx_ids = exact(capacity.txs * sizeof *records.tx_ids);
    records.whole_ids = exact(capacity.txs * sizeof *records.whole_ids);
    records.spends = exact(capacity.spends * sizeof *records.spends);
    records.fundings = exact(capacity.fundings * sizeof *records.fundings);
    records.histories = exact(capacity.histories * sizeof *records.histories);
    records.undo_groups = exact(capacity.groups * sizeof *records.undo_groups);
    records.capacity = capacity;
    records.count = (counts_t){0, 0, 0, 0, 0};
    return records;
}

static void free_records(records_t *records)
{
    free(records->tx_places);
    free(records->tx_ids);
    free(records->whole_ids);
    free(records->spends);
    free(records->fundings);
    free(records->histories);
    free(records->undo_groups);
}

/* Writes after "size" bytes of undo data the checksum that they have for
 * the block after the one with this hash. */
static void write_checksum(const uint8_t previous[HASH], uint8_t *undo,
                           size_t size)
{
    struct haskoin_indexer_sha256_range ranges[] = {{previous, HASH},
                                                    {undo, size}};
    haskoin_indexer_sha256d_ranges(undo + size, ranges, 2);
}

/* The job of a sample whose block and undo record are alone in their
 * buffers, with these sizes. The height is the largest, so that no spent
 * output is above it. The hash of the block before is at byte 4 of the
 * header, and the merkle root at byte 36. */
static job_t job_of(const struct sample *s, size_t block_size, size_t undo_size)
{
    job_t job = {{0, (uint32_t)block_size, s->tx_count},
                 0,
                 (uint32_t)undo_size,
                 s->undo != NULL,
                 UINT32_MAX,
                 FIRST_TX,
                 {0},
                 {0}};
    memcpy(job.previous, s->block + 4, HASH);
    memcpy(job.merkle_root, s->block + 36, HASH);
    return job;
}

/* Scans a damaged copy of a sample, in allocations of the exact sizes,
 * into arrays of this capacity, to be freed by the caller. Undo data that
 * is damaged gets the checksum of its damaged bytes, so that the scan
 * reads it. Gives what the kernel gives: 1 when it scanned the block. */
static size_t scan_sample(const struct sample *s, struct damage d,
                          counts_t capacity, records_t *records,
                          block_t *result)
{
    uint8_t *block = exact(d.block_size);
    uint8_t *undo = s->undo != NULL ? exact(d.undo_size + CHECKSUM) : NULL;
    memcpy(block, s->block, d.block_size);
    if (d.block_change != 0)
        block[d.block_at] ^= d.block_change;
    if (undo != NULL) {
        memcpy(undo, s->undo, d.undo_size);
        memcpy(undo + d.undo_size, s->undo + s->undo_size, CHECKSUM);
        if (d.undo_change != 0)
            undo[d.undo_at] ^= d.undo_change;
        if (d.undo_change != 0 || d.undo_size != s->undo_size)
            write_checksum(s->block + 4, undo, d.undo_size);
    }
    job_t job = job_of(s, d.block_size, d.undo_size);
    *records = new_records(capacity);
    size_t done = haskoin_indexer_scan_records(
        block, d.block_size, undo, undo != NULL ? d.undo_size + CHECKSUM : 0,
        &job, 1, HASKOIN_INDEXER_SCAN_WITNESS, GROUP_SIZE, records, result);
    free(block);
    free(undo);
    return done;
}

/* A number of 32 bits of a record of a bucket file: its most significant
 * byte is first. */
static uint32_t number(const uint8_t bytes[HASKOIN_INDEXER_SCAN_NUMBER])
{
    return (uint32_t)bytes[0] << 24 | (uint32_t)bytes[1] << 16 |
           (uint32_t)bytes[2] << 8 | bytes[3];
}

/* A number of the place of a transaction: its least significant byte is
 * first. */
static uint32_t place_number(const uint8_t bytes[4])
{
    return (uint32_t)bytes[3] << 24 | (uint32_t)bytes[2] << 16 |
           (uint32_t)bytes[1] << 8 | bytes[0];
}

/* The groups of undo entries of a block that was accepted: one for each
 * GROUP_SIZE entries, each after the one before it and inside the undo
 * data, with the CRC of its bytes. */
static int groups_hold(const records_t *r, const block_t *result,
                       const uint8_t *undo, size_t undo_size)
{
    size_t entries = result->tx_count - 1;
    if (r->count.groups != (entries + GROUP_SIZE - 1) / GROUP_SIZE)
        return 0;
    for (size_t i = 0; i < r->count.groups; i++) {
        uint32_t start = place_number(r->undo_groups[i].offset);
        uint32_t end = i + 1 < r->count.groups
                           ? place_number(r->undo_groups[i + 1].offset)
                           : (uint32_t)undo_size;
        if (start == 0 || start >= end || end > undo_size ||
            place_number(r->undo_groups[i].crc) !=
                haskoin_indexer_crc32c(undo + start, end - start))
            return 0;
    }
    return 1;
}

/* The records of a block that was accepted are within the capacity of
 * their arrays, their counts are those of the result, and each names a
 * transaction of the block. The spend records of a transaction are one
 * for each of its inputs, in their order: their inputs are 0, 1, 2 and
 * so on. */
static int records_hold(const records_t *r, const block_t *result,
                        size_t block_size)
{
    if (r->count.txs > r->capacity.txs || r->count.spends > r->capacity.spends ||
        r->count.fundings > r->capacity.fundings ||
        r->count.histories > r->capacity.histories ||
        r->count.groups > r->capacity.groups)
        return 0;
    if (r->count.txs != result->tx_count ||
        r->count.spends != result->spend_count ||
        r->count.fundings != result->funding_count ||
        r->count.histories != result->history_count ||
        result->spend_count >= result->input_count ||
        result->funding_count > result->output_count ||
        result->history_count > result->spend_count || result->stopped_at != 0)
        return 0;
    uint32_t end = FIRST_TX + result->tx_count;
    for (size_t i = 0; i < r->count.txs; i++)
        if (place_number(r->tx_places[i].offset) >= block_size ||
            place_number(r->tx_places[i].first_output) >= result->output_count)
            return 0;
    for (size_t i = 0; i < r->count.spends; i++) {
        if (number(r->spends[i].spender) <= FIRST_TX ||
            number(r->spends[i].spender) >= end)
            return 0;
        uint32_t input = (uint32_t)r->spends[i].input[0] << 8 | r->spends[i].input[1];
        int same = i > 0 && number(r->spends[i - 1].spender) == number(r->spends[i].spender);
        uint32_t before = same ? (uint32_t)r->spends[i - 1].input[0] << 8 | r->spends[i - 1].input[1] : 0;
        if (input != (same ? before + 1 : 0))
            return 0;
    }
    for (size_t i = 0; i < r->count.fundings; i++)
        if (number(r->fundings[i].tx) < FIRST_TX ||
            number(r->fundings[i].tx) >= end ||
            number(r->fundings[i].position) >= result->output_count)
            return 0;
    for (size_t i = 0; i < r->count.histories; i++)
        if (number(r->histories[i].tx) <= FIRST_TX ||
            number(r->histories[i].tx) >= end)
            return 0;
    return 1;
}

/* The whole ids of a block that was accepted are the ids that the scan of
 * the ids gives its transactions, and each start of an id is the first
 * bytes of its whole id. */
static int ids_hold(const records_t *r, const struct sample *s)
{
    block_t result;
    tx_t *txs = scan_copy(s->block, s->block_size, s->tx_count, 0, 0, &result);
    int held = result.status == HASKOIN_INDEXER_SCAN_OK &&
               r->count.txs == result.tx_count;
    for (size_t i = 0; held && i < r->count.txs; i++)
        held = memcmp(r->whole_ids[i].id, txs[i].id, HASH) == 0 &&
               memcmp(r->tx_ids[i].prefix, txs[i].id,
                      HASKOIN_INDEXER_SCAN_ID_PREFIX) == 0;
    free(txs);
    return held;
}

static int no_record(const records_t *r)
{
    return r->count.txs == 0 && r->count.spends == 0 &&
           r->count.fundings == 0 && r->count.histories == 0 &&
           r->count.groups == 0;
}

/* A whole block with its undo record is accepted, into arrays that have
 * exactly the room of the block, with the ids of the scan of the ids. A
 * block with no undo record is accepted when it has one transaction, and
 * else refused for its undo record. With
 * one record fewer in any one array, the block is not scanned. */
static void check_records_whole(const struct sample *s, int file, size_t offset)
{
    counts_t room;
    records_t records;
    block_t result;
    haskoin_indexer_scan_room((uint32_t)s->block_size, &room);
    size_t done = scan_sample(s, no_damage(s), room, &records, &result);
    if (s->undo == NULL && s->tx_count > 1) {
        if (done != 1 || result.status != HASKOIN_INDEXER_SCAN_UNDO_TX_COUNT ||
            !no_record(&records))
            fail("a block with no undo record is not refused for it", file,
                 offset, result.stopped_at);
    } else if (done != 1 || result.status != HASKOIN_INDEXER_SCAN_OK ||
               !records_hold(&records, &result, s->block_size) ||
               !groups_hold(&records, &result, s->undo, s->undo_size) ||
               !ids_hold(&records, s)) {
        fail("a whole block with its undo record is refused, or its records "
             "are wrong",
             file, offset, result.stopped_at);
    }
    free_records(&records);

    for (int array = 0; array < 5; array++) {
        counts_t less = room;
        size_t *count = array == 0   ? &less.txs
                        : array == 1 ? &less.spends
                        : array == 2 ? &less.fundings
                        : array == 3 ? &less.histories
                                     : &less.groups;
        if (*count == 0)
            continue;
        (*count)--;
        done = scan_sample(s, no_damage(s), less, &records, &result);
        if (done != 0 || result.status != HASKOIN_INDEXER_SCAN_NO_ROOM ||
            !no_record(&records))
            fail("a block is scanned into arrays without its room", file,
                 offset, (size_t)array);
        free_records(&records);
    }
}

/* A sample that is damaged is refused at a place inside it, with no
 * record left, or accepted with records that hold. */
static void check_damaged(const struct sample *s, struct damage d, int file,
                          size_t offset, size_t at)
{
    counts_t room;
    records_t records;
    block_t result;
    haskoin_indexer_scan_room((uint32_t)d.block_size, &room);
    size_t done = scan_sample(s, d, room, &records, &result);
    size_t largest = d.block_size > d.undo_size ? d.block_size : d.undo_size;
    if (done != 1 ||
        (result.status == HASKOIN_INDEXER_SCAN_OK
             ? !records_hold(&records, &result, d.block_size)
             : result.stopped_at > largest || !no_record(&records)))
        fail("a damaged block or undo record gives a place outside it, or "
             "leaves a record",
             file, offset, at);
    free_records(&records);
}

/* Undo data cut at any byte is refused as cut, at a place of what is
 * left. Undo data with any one byte changed, a block with one byte
 * changed and a block that is cut give nothing outside them. */
static void check_records_damage(const struct sample *s, int file,
                                 size_t offset)
{
    static const uint8_t changes[] = {0x01, 0x80, 0xff};
    for (size_t cut = 0; s->undo != NULL && cut < s->undo_size; cut++) {
        counts_t room;
        records_t records;
        block_t result;
        struct damage d = no_damage(s);
        d.undo_size = cut;
        haskoin_indexer_scan_room((uint32_t)s->block_size, &room);
        scan_sample(s, d, room, &records, &result);
        if (result.status != HASKOIN_INDEXER_SCAN_UNDO_TRUNCATED ||
            result.stopped_at > cut || !no_record(&records))
            fail("cut undo data is not refused as cut", file, offset, cut);
        free_records(&records);
    }
    for (size_t at = 0; s->undo != NULL && at < s->undo_size; at++) {
        for (size_t c = 0; c < sizeof changes; c++) {
            struct damage d = no_damage(s);
            d.undo_at = at;
            d.undo_change = changes[c];
            check_damaged(s, d, file, offset, at);
        }
    }
    for (size_t at = 0; at < s->block_size; at++) {
        if (!chosen(at, s->block_size))
            continue;
        struct damage d = no_damage(s);
        d.block_at = at;
        d.block_change = changes[at % sizeof changes];
        check_damaged(s, d, file, offset, at);
        d = no_damage(s);
        d.block_size = at;
        check_damaged(s, d, file, offset, at);
    }
}

/* The undo records of an unmasked undo file: a record is 4 magic bytes,
 * the size of the undo data in 4 bytes, the undo data and its checksum.
 * Writes the place of each undo data and gives their count, at most
 * "most". */
static size_t find_undo(const uint8_t *bytes, size_t size, place_t *places,
                        size_t most)
{
    static const uint8_t magic[] = {0xfa, 0xbf, 0xb5, 0xda};
    size_t count = 0, at = 0;
    while (count < most && at <= size && size - at >= 8 + CHECKSUM &&
           memcmp(bytes + at, magic, 4) == 0) {
        uint32_t undo_size = little_endian(bytes + at + 4, 4);
        places[count].offset = at + 8;
        places[count].size = undo_size;
        places[count].tx_count = 0;
        count++;
        at += 8 + (size_t)undo_size + CHECKSUM;
    }
    return count;
}

/*
 * The undo record of a block among those of the undo file with the same
 * number, or a sample with no undo record.
 *
 * The checksum of a record covers the hash of the block before, so it is
 * right for every block that follows that block: the regtest data has
 * such rivals, and one of them was never connected and has no record. As
 * a caller of the kernel does, this takes the first record with a right
 * checksum that the kernel accepts for the block. main checks that every
 * record of the regtest data finds its block so.
 */
static struct sample sample_of(const uint8_t *block, const place_t *place,
                               const uint8_t *undo_bytes, const place_t *undo,
                               size_t undo_count)
{
    struct sample s = {block, place->size, place->tx_count, NULL, 0};
    for (size_t i = 0; i < undo_count; i++) {
        uint8_t checksum[CHECKSUM];
        struct haskoin_indexer_sha256_range ranges[] = {
            {block + 4, HASH}, {undo_bytes + undo[i].offset, undo[i].size}};
        haskoin_indexer_sha256d_ranges(checksum, ranges, 2);
        if (memcmp(checksum, undo_bytes + undo[i].offset + undo[i].size,
                   CHECKSUM) != 0)
            continue;
        struct sample candidate = s;
        candidate.undo = undo_bytes + undo[i].offset;
        candidate.undo_size = undo[i].size;
        counts_t room;
        records_t records;
        block_t result;
        haskoin_indexer_scan_room((uint32_t)place->size, &room);
        scan_sample(&candidate, no_damage(&candidate), room, &records, &result);
        free_records(&records);
        if (result.status == HASKOIN_INDEXER_SCAN_OK)
            return candidate;
    }
    return s;
}

/* Whether the records of a block that was scanned alone are those of the
 * same block in the arrays of a scan of several blocks, from "first". */
static int same_records(const records_t *alone, const records_t *all,
                        counts_t first)
{
    return memcmp(alone->tx_places, all->tx_places + first.txs,
                  alone->count.txs * sizeof *alone->tx_places) == 0 &&
           memcmp(alone->tx_ids, all->tx_ids + first.txs,
                  alone->count.txs * sizeof *alone->tx_ids) == 0 &&
           memcmp(alone->spends, all->spends + first.spends,
                  alone->count.spends * sizeof *alone->spends) == 0 &&
           memcmp(alone->fundings, all->fundings + first.fundings,
                  alone->count.fundings * sizeof *alone->fundings) == 0 &&
           memcmp(alone->histories, all->histories + first.histories,
                  alone->count.histories * sizeof *alone->histories) == 0 &&
           memcmp(alone->undo_groups, all->undo_groups + first.groups,
                  alone->count.groups * sizeof *alone->undo_groups) == 0;
}

/* All the blocks of a file with their undo records, in the calls that
 * arrays of this capacity need, give what each block gives alone. Gives
 * the count of the calls. */
static size_t check_records_together(const uint8_t *bytes, size_t size,
                                     const uint8_t *undo_bytes,
                                     size_t undo_size, const job_t *jobs,
                                     const struct sample *samples, size_t count,
                                     counts_t capacity, int file)
{
    records_t records = new_records(capacity);
    block_t *results = exact(count * sizeof *results);
    size_t calls = 0;
    for (size_t from = 0; from < count; calls++) {
        size_t done = haskoin_indexer_scan_records(
            bytes, size, undo_bytes, undo_size, jobs + from, count - from,
            HASKOIN_INDEXER_SCAN_WITNESS, GROUP_SIZE, &records, results + from);
        if (done == 0) {
            fail("a block does not fit in arrays with the room of the "
                 "largest block",
                 file, jobs[from].block.offset, 0);
            break;
        }
        counts_t first = {0, 0, 0, 0, 0};
        for (size_t i = from; i < from + done; i++) {
            counts_t room;
            records_t alone;
            block_t result;
            haskoin_indexer_scan_room((uint32_t)samples[i].block_size, &room);
            scan_sample(&samples[i], no_damage(&samples[i]), room, &alone,
                        &result);
            if (memcmp(&result, &results[i], sizeof result) != 0 ||
                !same_records(&alone, &records, first))
                fail("a block scanned with others differs from the block "
                     "alone",
                     file, jobs[i].block.offset, 0);
            first.txs += alone.count.txs;
            first.spends += alone.count.spends;
            first.fundings += alone.count.fundings;
            first.histories += alone.count.histories;
            first.groups += alone.count.groups;
            free_records(&alone);
        }
        if (first.txs != records.count.txs ||
            first.spends != records.count.spends ||
            first.fundings != records.count.fundings ||
            first.histories != records.count.histories ||
            first.groups != records.count.groups)
            fail("the counts of a call are not those of its blocks", file,
                 jobs[from].block.offset, 0);
        from += done;
    }
    free(results);
    free_records(&records);
    return calls;
}

/* The scan with records of one block file and its undo file: each block
 * alone, whole and damaged, then all of them together. Then a block and
 * an undo record whose places are outside the files. Gives the count of
 * the blocks that have an undo record. */
static size_t check_records(const uint8_t *bytes, size_t size,
                          const place_t *places, size_t count, int file,
                          const uint8_t key[KEY])
{
    char name[32];
    size_t undo_size;
    place_t undo[200];
    snprintf(name, sizeof name, "rev%05d.dat", file);
    uint8_t *undo_bytes = read_file(name, &undo_size);
    haskoin_indexer_scan_unmask(undo_bytes, undo_size, key, 0);
    size_t undo_count = find_undo(undo_bytes, undo_size, undo, 200);

    job_t *jobs = exact((count + 2) * sizeof *jobs);
    struct sample *samples = exact(count * sizeof *samples);
    uint32_t largest = 0;
    size_t with_undo = 0;
    for (size_t i = 0; i < count; i++) {
        samples[i] = sample_of(bytes + places[i].offset, &places[i],
                               undo_bytes, undo, undo_count);
        jobs[i] = job_of(&samples[i], places[i].size, samples[i].undo_size);
        jobs[i].block.offset = places[i].offset;
        jobs[i].undo_offset = samples[i].undo != NULL
                                  ? (uint64_t)(samples[i].undo - undo_bytes)
                                  : 0;
        if (places[i].size > largest)
            largest = places[i].size;
        with_undo += samples[i].undo != NULL;
        check_records_whole(&samples[i], file, places[i].offset);
        check_records_damage(&samples[i], file, places[i].offset);
    }

    /* With the room of the largest block, and with room for every record
     * that a file of this size can have: one call */
    counts_t room;
    haskoin_indexer_scan_room(largest, &room);
    check_records_together(bytes, size, undo_bytes, undo_size, jobs, samples,
                           count, room, file);
    haskoin_indexer_scan_room((uint32_t)size, &room);
    if (check_records_together(bytes, size, undo_bytes, undo_size, jobs,
                               samples, count, room, file) != 1)
        fail("a file is not scanned in one call into arrays with its room",
             file, 0, 0);

    /* A block outside its file, and an undo record whose checksum would
     * end one byte after its file */
    records_t records = new_records(room);
    block_t results[2];
    jobs[count] = jobs[0];
    jobs[count].block.offset = size - 100;
    jobs[count].block.size = 101;
    jobs[count + 1] = jobs[0];
    jobs[count + 1].has_undo = 1;
    jobs[count + 1].undo_offset = undo_size - CHECKSUM;
    jobs[count + 1].undo_size = 1;
    size_t done = haskoin_indexer_scan_records(
        bytes, size, undo_bytes, undo_size, jobs + count, 2,
        HASKOIN_INDEXER_SCAN_WITNESS, GROUP_SIZE, &records, results);
    if (done != 2 || results[0].status != HASKOIN_INDEXER_SCAN_OUTSIDE ||
        results[1].status != HASKOIN_INDEXER_SCAN_UNDO_OUTSIDE ||
        !no_record(&records))
        fail("a place outside its file is not refused", file, 0, done);
    /* No job, no buffer and no array */
    records_t none = {NULL, NULL, NULL, NULL, NULL, NULL, NULL, {0, 0, 0, 0, 0}, {9, 9, 9, 9, 9}};
    if (haskoin_indexer_scan_records(NULL, 0, NULL, 0, NULL, 0, 0, GROUP_SIZE,
                                     &none, NULL) != 0 ||
        !no_record(&none))
        fail("a scan of no job does something", file, 0, 0);
    free_records(&records);
    free(samples);
    free(jobs);
    free(undo_bytes);
    return with_undo;
}

/* The address key of scripts of every size from 0 to 45 bytes, each at
 * the very end of its allocation, for each first byte that starts a kind
 * of script: the kernel reads no byte past a script. A script has a key
 * only with the sizes of its kind. */
static void check_address_key(void)
{
    static const uint8_t firsts[] = {0x00, 0x51, 0x60, 0x76, 0xa9, 0xaa, 0x6a};
    static const uint32_t kinds[] = {
        0, HASKOIN_INDEXER_SCAN_WITNESS, HASKOIN_INDEXER_SCAN_SCRIPT32,
        HASKOIN_INDEXER_SCAN_WITNESS | HASKOIN_INDEXER_SCAN_SCRIPT32};
    for (size_t f = 0; f < sizeof firsts; f++) {
        for (size_t size = 0; size <= 45; size++) {
            /* The bytes that each kind wants around its hash, where the
             * size allows: a script that is right at one size is right at
             * no other */
            uint8_t *script = exact(size);
            memset(script, 0x87, size);
            if (size > 0)
                script[0] = firsts[f];
            if (size > 1)
                script[1] = firsts[f] == 0x76   ? 0xa9
                            : firsts[f] == 0xa9 ? 20
                            : firsts[f] == 0xaa ? 32
                                                : (uint8_t)(size - 2);
            if (size > 2 && firsts[f] == 0x76)
                script[2] = 20;
            if (size == 25 && firsts[f] == 0x76) {
                script[23] = 0x88;
                script[24] = 0xac;
            }
            for (size_t k = 0; k < sizeof kinds / sizeof *kinds; k++) {
                uint8_t key[HASKOIN_INDEXER_SCAN_ADDRESS_KEY];
                int witness = (kinds[k] & HASKOIN_INDEXER_SCAN_WITNESS) != 0;
                int want =
                    firsts[f] == 0x76   ? size == 25
                    : firsts[f] == 0xa9 ? size == 23
                    : firsts[f] == 0xaa
                        ? size == 35 &&
                              (kinds[k] & HASKOIN_INDEXER_SCAN_SCRIPT32) != 0
                    : firsts[f] == 0x00 ? witness && (size == 22 || size == 34)
                    : firsts[f] == 0x6a ? 0
                                        : witness && size >= 4 && size <= 42;
                if (haskoin_indexer_scan_address_key(script, size, kinds[k],
                                                     key) != want)
                    fail("the address key of a script", -1, firsts[f], size);
            }
            free(script);
        }
    }
}

/* The script field of an output with tokens: the byte ef, a category of
 * 32 bytes, the rest of a token prefix, then a script that pays to a key
 * hash. Gives its size. */
static size_t token_field(uint8_t field[100], const uint8_t *rest, size_t rest_size)
{
    static const uint8_t key_hash[25] = {0x76, 0xa9, 20, [23] = 0x88, [24] = 0xac};
    field[0] = 0xef;
    memset(field + 1, 0x5a, HASH);
    memcpy(field + 1 + HASH, rest, rest_size);
    memcpy(field + 1 + HASH + rest_size, key_hash, sizeof key_hash);
    return 1 + HASH + rest_size + sizeof key_hash;
}

/* The address key of script fields that start with a token prefix of each
 * kind, whole and cut at every byte, each at the very end of its
 * allocation: the kernel reads no byte past a field. Only a whole field
 * on a network with tokens has a key, which is the key of the script
 * after its prefix. */
static void check_token_key(void)
{
    /* The rests of the prefixes of test/data/bch-regtest/README.md, after
     * the byte ef and the category, each after its count: the last has
     * an amount of 9 bytes */
    static const uint8_t rests[][13] = {
        {1, 0x22},
        {3, 0x62, 0x01, 0xb0},
        {5, 0x60, 0x03, 0xc0, 0xff, 0xee},
        {4, 0x10, 0xfd, 0x58, 0x02},
        {12, 0x71, 0x01, 0x01, 0xff, 0, 0, 0, 0, 1, 0, 0, 0},
    };
    for (size_t r = 0; r < sizeof rests / sizeof *rests; r++) {
        uint8_t whole[100];
        size_t size = token_field(whole, rests[r] + 1, rests[r][0]);
        uint8_t plain[HASKOIN_INDEXER_SCAN_ADDRESS_KEY];
        haskoin_indexer_scan_address_key(whole + size - 25, 25, 0, plain);
        for (size_t cut = 0; cut <= size; cut++) {
            uint8_t *field = exact(cut);
            memcpy(field, whole, cut);
            uint8_t key[HASKOIN_INDEXER_SCAN_ADDRESS_KEY];
            int on_cash = haskoin_indexer_scan_address_key(
                field, cut, HASKOIN_INDEXER_SCAN_SCRIPT32 | HASKOIN_INDEXER_SCAN_TOKENS, key);
            int want = cut == size ? HASKOIN_INDEXER_SCAN_TOKEN_ADDRESS : HASKOIN_INDEXER_SCAN_NO_ADDRESS;
            if (on_cash != want || (want != HASKOIN_INDEXER_SCAN_NO_ADDRESS && memcmp(key, plain, sizeof key) != 0))
                fail("the address key of a script field with tokens", -1, r, cut);
            if (haskoin_indexer_scan_address_key(field, cut, HASKOIN_INDEXER_SCAN_WITNESS, key) !=
                HASKOIN_INDEXER_SCAN_NO_ADDRESS)
                fail("an address key to a script that starts with ef on Bitcoin", -1, r, cut);
            free(field);
        }
    }
    /* A commitment whose length passes the end of the field by one byte */
    uint8_t whole[100];
    size_t size = token_field(whole, (const uint8_t[]){0x60, 28}, 2);
    uint8_t *field = exact(size);
    memcpy(field, whole, size);
    uint8_t key[HASKOIN_INDEXER_SCAN_ADDRESS_KEY];
    if (haskoin_indexer_scan_address_key(field, size, HASKOIN_INDEXER_SCAN_TOKENS, key) !=
        HASKOIN_INDEXER_SCAN_NO_ADDRESS)
        fail("an address key to a commitment longer than its field", -1, size, 0);
    free(field);
}

int main(void)
{
    size_t key_size, blocks = 0, txs = 0, with_undo = 0;
    uint8_t *key = read_file("xor.dat", &key_size);
    if (key_size != KEY) {
        printf("xor.dat has %zu bytes\n", key_size);
        return 1;
    }
    check_unmask(key);
    check_address_key();
    check_token_key();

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
            check_alone(block, places[i].size, places[i].tx_count, file,
                        places[i].offset);
            txs += places[i].tx_count;
        }
        check_together(bytes, size, places, count, file);
        with_undo += check_records(bytes, size, places, count, file, key);
        blocks += count;
        free(bytes);
    }
    free(key);

    /* The regtest data has 250 blocks and 547 transactions */
    if (blocks != 250 || txs != 547)
        fail("the regtest data has not its 250 blocks and 547 transactions",
             -1, blocks, txs);
    /* The 246 blocks that the node connected after the first of the
     * chain, and the stale block of height 50, which the node never
     * connected: it has one transaction, as its rival of the main chain,
     * so the record of the rival, the byte 00 and its checksum for the
     * block before both, is also the record that it would have. */
    if (with_undo != 247)
        fail("the regtest data has not its 247 blocks with an undo record", -1,
             with_undo, 0);
    printf("scan: %zu blocks, %zu transactions, %zu undo records, %d failures\n",
           blocks, txs, with_undo, failures);
    return failures > 0;
}
