/*
 * A check of the address file of the first build, which shares no code
 * with the indexer. It reads the files by their documented layouts:
 *
 *   INDEX/blocks.dat             180 bytes for each block; the number of
 *                                its first transaction at byte 104, the
 *                                counts of its transactions and outputs at
 *                                108 and 112, the number of its first
 *                                output at 120, least significant byte
 *                                first
 *   BUILD/spenders/unspent       bit N modulo 8 of byte N / 8 is set when
 *                                no input spends output number N
 *   BUILD/scan/fundings/B.dat    chunks, by the layout at the head of
 *                                cbits/haskoin_indexer_chunk.h, of records
 *                                of 28 bytes: key 12, transaction 4, position
 *                                in the block 4, amount 8, most
 *                                significant byte first; bits 51 to 61
 *                                of the amount are the index of the
 *                                output in its transaction plus one, or 0
 *                                past the first 2,047; on Bitcoin Cash
 *                                bit 62 of the amount marks an output
 *                                that holds tokens, and stays in the
 *                                unspent outputs of the address file
 *   BUILD/scan/histories/B.dat   chunks too, of records of 16 bytes: key
 *                                12, transaction 4
 *   INDEX/addresses              the records of Files/Address/Record.hs
 *   INDEX/addresses.keys         18 bytes for each block of 4,096 bytes:
 *                                first key 12, offset 6
 *
 * Three passes:
 *
 *   1. The address file alone: the keys rise strictly, each record is
 *      whole, the table of first keys is the one that the rule of the
 *      blocks gives, and the sums of the starts of the records.
 *   2. A plain pass over the funding records of each bucket file, in the
 *      order of the file: the sum of the amounts, the count of the
 *      outputs with tokens, and with the bits the count and the sum of
 *      the outputs that are unspent.
 *   3. Each bucket sorted here, and every record of the address file
 *      compared with what the records of its bucket give: its counts, its
 *      sums, its unspent outputs and its whole history.
 *
 * It needs the bucket files of step 2: run it before a step 4 that
 * deletes them. For mainnet it reads 260 GB and takes 6 minutes and
 * 30 GB of memory with 16 threads: each thread holds a bucket twice.
 *
 * Build: cc -O2 -fopenmp -o addresses_check bench/check/addresses_check.c
 * Usage: OMP_NUM_THREADS=16 addresses_check INDEX BUILD [OUTPUT ...]: each
 * OUTPUT is the number of an output that a later transaction replaced,
 * which is then not unspent. For mainnet: 172980 173166. Prints its
 * counts and its sums, and exits with 0 when nothing differs.
 */

#define _GNU_SOURCE
#include <dirent.h>
#include <fcntl.h>
#include <inttypes.h>
#include <omp.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

static long failures = 0;

#define FAIL(...)                                                            \
    do {                                                                     \
        long n_ = __atomic_add_fetch(&failures, 1, __ATOMIC_RELAXED);        \
        if (n_ <= 40) {                                                      \
            fprintf(stderr, "FAIL ");                                        \
            fprintf(stderr, __VA_ARGS__);                                    \
            fprintf(stderr, "\n");                                           \
        }                                                                    \
    } while (0)

static void die(const char *what, const char *path)
{
    fprintf(stderr, "%s: %s\n", what, path);
    exit(2);
}

static uint8_t *read_file(const char *path, size_t *size)
{
    int fd = open(path, O_RDONLY);
    struct stat st;
    if (fd < 0 || fstat(fd, &st) != 0)
        die("cannot open", path);
    uint8_t *bytes = malloc((size_t)st.st_size + 1);
    if (bytes == NULL)
        die("no memory for", path);
    size_t got = 0;
    while (got < (size_t)st.st_size) {
        ssize_t n = read(fd, bytes + got, (size_t)st.st_size - got);
        if (n <= 0)
            die("cannot read", path);
        got += (size_t)n;
    }
    close(fd);
    *size = got;
    return bytes;
}

static const uint8_t *map_file(const char *path, size_t *size)
{
    int fd = open(path, O_RDONLY);
    struct stat st;
    if (fd < 0 || fstat(fd, &st) != 0)
        die("cannot open", path);
    *size = (size_t)st.st_size;
    if (*size == 0)
        return (const uint8_t *)"";
    void *bytes = mmap(NULL, *size, PROT_READ, MAP_SHARED, fd, 0);
    if (bytes == MAP_FAILED)
        die("cannot map", path);
    close(fd);
    return bytes;
}

static inline uint32_t be32(const uint8_t *p)
{
    return (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 | p[3];
}
static inline uint64_t be64(const uint8_t *p)
{
    return (uint64_t)be32(p) << 32 | be32(p + 4);
}
static inline uint64_t be48(const uint8_t *p)
{
    return (uint64_t)p[0] << 40 | (uint64_t)p[1] << 32 | be32(p + 2);
}
static inline uint32_t le32(const uint8_t *p)
{
    return (uint32_t)p[3] << 24 | (uint32_t)p[2] << 16 | (uint32_t)p[1] << 8 | p[0];
}
static inline uint64_t le64(const uint8_t *p)
{
    return (uint64_t)le32(p + 4) << 32 | le32(p);
}

static void hex12(const uint8_t *key, char *out)
{
    for (int i = 0; i < 12; i++)
        sprintf(out + 2 * i, "%02x", key[i]);
}

/* A number of variable length: groups of 7 bits, the most significant
 * group first, each byte but the last with its top bit set. NULL when the
 * number passes "end", is longer than 10 bytes, or starts with a group of
 * zeros. */
static const uint8_t *vlq(const uint8_t *p, const uint8_t *end, uint64_t *value)
{
    uint64_t x = 0;
    if (p < end && *p == 0x80)
        return NULL;
    for (int i = 0; i < 10; i++) {
        if (p >= end)
            return NULL;
        uint8_t b = *p++;
        x = x << 7 | (b & 0x7f);
        if (!(b & 0x80)) {
            *value = x;
            return p;
        }
    }
    return NULL;
}

/* ---- the chain ---- */

static uint32_t le16(const uint8_t *p)
{
    return (uint32_t)p[1] << 8 | p[0];
}

static void put_be32(uint8_t *p, uint32_t x)
{
    for (int i = 0; i < 4; i++)
        p[i] = (uint8_t)(x >> (24 - 8 * i));
}

/* The records of a bucket file, of funding records (kind 1, 28 bytes) or
 * history records (kind 2, 16 bytes), one after the other: the file is
 * chunks. The checksums are not read. */
static uint8_t *read_records(const char *path, int kind, size_t *count)
{
    size_t size, record_size = kind == 1 ? 28 : 16;
    uint8_t *file = read_file(path, &size);
    *count = 0;
    for (size_t at = 0; at < size; at += le32(file + at)) {
        if (size - at < 17 || le32(file + at) < 17 || le32(file + at) > size - at)
            die("not whole chunks", path);
        *count += le32(file + at + 4);
    }
    uint8_t *records = malloc(*count * record_size + 1), *to = records;
    if (records == NULL)
        die("no memory for", path);
    for (size_t at = 0; at < size; at += le32(file + at)) {
        const uint8_t *chunk = file + at, *p = chunk + 13;
        const uint8_t *end = chunk + le32(chunk) - 4;
        uint32_t width = chunk[12] & 15, tx = 0;
        if (chunk[12] >> 4 != kind)
            die("a chunk of another kind", path);
        for (uint32_t i = 0; i < le32(chunk + 4); i++, to += record_size) {
            uint32_t head = kind == 1 ? *p++ : 0, first = 0;
            for (uint32_t b = 0; b < width; b++)
                first |= (uint32_t)*p++ << 8 * b;
            put_be32(to, le32(chunk + 8) + first);
            memcpy(to + 4, p, 8);
            p += 8;
            uint32_t more = le16(p);
            tx = more == 0xffff ? le32(p + 2) : tx + more;
            p += more == 0xffff ? 6 : 2;
            put_be32(to + 12, tx);
            if (kind == 2)
                continue;
            uint32_t position = le16(p);
            put_be32(to + 16, position == 0xffff ? le32(p + 2) : position);
            p += position == 0xffff ? 6 : 2;
            uint64_t mark = head >> 3, amount = 0;
            if (mark == 31) {
                mark = le16(p);
                p += 2;
            }
            for (uint32_t b = 0; b < (head & 7); b++)
                amount |= (uint64_t)*p++ << 8 * b;
            amount |= mark << 51;
            put_be32(to + 20, (uint32_t)(amount >> 32));
            put_be32(to + 24, (uint32_t)amount);
        }
        if (p != end)
            die("a chunk whose records do not end with it", path);
    }
    free(file);
    return records;
}

static size_t block_count;
static uint32_t *first_tx, *block_outputs;
static uint64_t *first_output;
static uint64_t chain_txs, chain_outputs;
static const uint8_t *bits;
static uint64_t replaced[64];
static int replaced_count;

static void load_chain(const char *index, const char *build)
{
    char path[4096];
    size_t size;
    snprintf(path, sizeof path, "%s/blocks.dat", index);
    uint8_t *table = read_file(path, &size);
    if (size % 180 != 0)
        die("not a multiple of 180 bytes", path);
    block_count = size / 180;
    first_tx = malloc(block_count * sizeof *first_tx);
    block_outputs = malloc(block_count * sizeof *block_outputs);
    first_output = malloc(block_count * sizeof *first_output);
    for (size_t h = 0; h < block_count; h++) {
        const uint8_t *r = table + 180 * h;
        first_tx[h] = le32(r + 104);
        block_outputs[h] = le32(r + 112);
        first_output[h] = le64(r + 120);
        if (first_tx[h] != chain_txs || first_output[h] != chain_outputs)
            die("the numbers of the blocks do not follow each other", path);
        chain_txs += le32(r + 108);
        chain_outputs += block_outputs[h];
    }
    free(table);
    snprintf(path, sizeof path, "%s/spenders/unspent", build);
    bits = map_file(path, &size);
    if (size != (chain_outputs + 7) / 8)
        die("not one bit for each output", path);
}

/* The output number of a funding record, by a search by halves of the
 * block of its transaction. UINT64_MAX when the chain has no such output. */
static uint64_t output_number(uint32_t tx, uint32_t position)
{
    if (tx >= chain_txs)
        return UINT64_MAX;
    size_t low = 0, high = block_count;
    while (high - low > 1) {
        size_t middle = low + (high - low) / 2;
        if (first_tx[middle] <= tx)
            low = middle;
        else
            high = middle;
    }
    if (position >= block_outputs[low])
        return UINT64_MAX;
    return first_output[low] + position;
}

static int bit_of(uint64_t output)
{
    return bits[output / 8] >> (output % 8) & 1;
}

static int is_replaced(uint64_t output)
{
    for (int i = 0; i < replaced_count; i++)
        if (replaced[i] == output)
            return 1;
    return 0;
}

/* ---- a record of the address file ---- */

struct record {
    const uint8_t *key;
    uint64_t size; /* of the whole record */
    uint64_t txs, unspent, received, balance;
    const uint8_t *lists; /* the unspent outputs */
    const uint8_t *end;
};

/* The start of the record at "p". 0 when it is not whole. */
static int parse_start(const uint8_t *p, const uint8_t *file_end, struct record *r)
{
    uint64_t body;
    if (file_end - p < 13)
        return 0;
    r->key = p;
    const uint8_t *q = vlq(p + 12, file_end, &body);
    if (q == NULL || body > (uint64_t)(file_end - q))
        return 0;
    r->end = q + body;
    r->size = (uint64_t)(r->end - p);
    if ((q = vlq(q, r->end, &r->txs)) == NULL)
        return 0;
    if ((q = vlq(q, r->end, &r->unspent)) == NULL)
        return 0;
    if ((q = vlq(q, r->end, &r->received)) == NULL)
        return 0;
    r->balance = 0;
    if (r->unspent > 0 && (q = vlq(q, r->end, &r->balance)) == NULL)
        return 0;
    r->lists = q;
    return r->txs >= 1;
}

/* ---- pass 1: the address file alone ---- */

static const uint8_t *addresses, *keys;
static size_t addresses_size, keys_size, entry_count;
static size_t bucket_count;
static uint64_t *bucket_start, *bucket_end;

struct totals {
    uint64_t addresses, txs, unspent, received, balance;
    uint64_t most_txs, most_unspent, largest;
    uint8_t most_txs_key[12], most_unspent_key[12], largest_key[12];
    uint64_t one_tx, two_txs, over_block;
};

static void add_totals(struct totals *a, const struct totals *b)
{
    a->addresses += b->addresses;
    a->txs += b->txs;
    a->unspent += b->unspent;
    a->received += b->received;
    a->balance += b->balance;
    a->one_tx += b->one_tx;
    a->two_txs += b->two_txs;
    a->over_block += b->over_block;
    if (b->most_txs > a->most_txs) {
        a->most_txs = b->most_txs;
        memcpy(a->most_txs_key, b->most_txs_key, 12);
    }
    if (b->most_unspent > a->most_unspent) {
        a->most_unspent = b->most_unspent;
        memcpy(a->most_unspent_key, b->most_unspent_key, 12);
    }
    if (b->largest > a->largest) {
        a->largest = b->largest;
        memcpy(a->largest_key, b->largest_key, 12);
    }
}

static size_t bucket_of(const uint8_t *key)
{
    return (size_t)((uint64_t)be32(key) * bucket_count >> 32);
}

/* Walks the records from the block of entry "from" to the block of entry
 * "to", which is the end of the file when "to" is the count of the
 * entries. The rule of the blocks: a record starts a block when it is the
 * first of the file, or when it would end more than 4,096 bytes after the
 * start of the block that is open. Each start must be the next entry of
 * the table, and the record at the end of the walk must start a block by
 * the same rule, so the walks together prove the whole table. */
static void walk_range(size_t from, size_t to, struct totals *t, uint8_t *first_key, uint8_t *last_key)
{
    uint64_t at = be48(keys + 18 * from + 12);
    uint64_t stop = to == entry_count ? addresses_size : be48(keys + 18 * to + 12);
    const uint8_t *file_end = addresses + addresses_size;
    uint64_t block_start = at;
    size_t entry = from;
    const uint8_t *before = NULL;
    while (at <= stop && at < addresses_size) {
        struct record r;
        if (!parse_start(addresses + at, file_end, &r)) {
            FAIL("the record at offset %" PRIu64 " is not whole", at);
            return;
        }
        int starts = at == block_start || at + r.size - block_start > 4096;
        if (at == stop) {
            /* The first record of the next walk */
            if (!starts)
                FAIL("entry %zu of the table is at offset %" PRIu64 ", where no block starts", to, at);
            break;
        }
        if (starts) {
            if (entry >= to || be48(keys + 18 * entry + 12) != at || memcmp(keys + 18 * entry, r.key, 12) != 0)
                FAIL("a block starts at offset %" PRIu64 ", which entry %zu of the table does not say", at, entry);
            entry++;
            block_start = at;
        }
        if (before != NULL && memcmp(before, r.key, 12) >= 0)
            FAIL("the key at offset %" PRIu64 " does not rise", at);
        if (before == NULL)
            memcpy(first_key, r.key, 12);
        before = r.key;
        size_t bucket = bucket_of(r.key);
#pragma omp critical(buckets)
        {
            if (at < bucket_start[bucket])
                bucket_start[bucket] = at;
            if (at + r.size > bucket_end[bucket])
                bucket_end[bucket] = at + r.size;
        }
        t->addresses++;
        t->txs += r.txs;
        t->unspent += r.unspent;
        t->received += r.received;
        t->balance += r.balance;
        t->one_tx += r.txs == 1;
        t->two_txs += r.txs == 2;
        t->over_block += r.size > 4096;
        if (r.txs > t->most_txs) {
            t->most_txs = r.txs;
            memcpy(t->most_txs_key, r.key, 12);
        }
        if (r.unspent > t->most_unspent) {
            t->most_unspent = r.unspent;
            memcpy(t->most_unspent_key, r.key, 12);
        }
        if (r.size > t->largest) {
            t->largest = r.size;
            memcpy(t->largest_key, r.key, 12);
        }
        at += r.size;
    }
    if (at != stop)
        FAIL("the walk from entry %zu ends at offset %" PRIu64 " and not at %" PRIu64, from, at, stop);
    if (entry != to)
        FAIL("the walk from entry %zu found %zu blocks and not %zu", from, entry - from, to - from);
    if (before != NULL)
        memcpy(last_key, before, 12);
}

static struct totals pass_file(void)
{
    struct totals total = {0};
    if (keys_size % 18 != 0)
        die("not a multiple of 18 bytes", "addresses.keys");
    entry_count = keys_size / 18;
    if (addresses_size == 0) {
        if (entry_count != 0)
            FAIL("a table for a file without a record");
        return total;
    }
    if (entry_count == 0 || be48(keys + 12) != 0) {
        FAIL("the first entry of the table is not at offset 0");
        return total;
    }
    for (size_t i = 1; i < entry_count; i++)
        if (be48(keys + 18 * i + 12) <= be48(keys + 18 * (i - 1) + 12) ||
            memcmp(keys + 18 * i, keys + 18 * (i - 1), 12) <= 0) {
            FAIL("entry %zu of the table does not rise", i);
            return total;
        }
    size_t ranges = entry_count < 4096 ? 1 : 1024;
    uint8_t *firsts = calloc(ranges, 12), *lasts = calloc(ranges, 12);
    struct totals *parts = calloc(ranges, sizeof *parts);
#pragma omp parallel for schedule(dynamic, 1)
    for (size_t i = 0; i < ranges; i++)
        walk_range(i * entry_count / ranges, (i + 1) * entry_count / ranges, &parts[i], firsts + 12 * i, lasts + 12 * i);
    for (size_t i = 0; i < ranges; i++) {
        add_totals(&total, &parts[i]);
        if (i > 0 && memcmp(lasts + 12 * (i - 1), firsts + 12 * i, 12) >= 0)
            FAIL("the keys do not rise between walks %zu and %zu", i - 1, i);
    }
    free(parts);
    free(firsts);
    free(lasts);
    return total;
}

/* ---- passes 2 and 3: the buckets ---- */

/* The mark of an output that holds tokens in the amount of its funding
 * record: bit 62. Every sum is without it. */
#define TOKEN_MARK (UINT64_C(1) << 62)

/* The index of an output in its transaction plus one, or 0 past the first
 * 2,047 outputs: bits 51 to 61. Every sum is without it. */
#define INDEX_BITS (UINT64_C(2047) << 51)

struct plain {
    uint64_t fundings, histories, amounts, unspent, balance, tokens;
    uint64_t replaced_records, replaced_unspent, replaced_amounts;
    uint64_t addresses, txs, records_unspent, records_received, records_balance;
};

static int by_key_newest(const void *a, const void *b)
{
    const uint8_t *x = a, *y = b;
    int c = memcmp(x, y, 12);
    if (c != 0)
        return c;
    /* the transaction falls, then the position rises */
    c = memcmp(y + 12, x + 12, 4);
    if (c != 0)
        return c;
    return memcmp(x + 16, y + 16, 4);
}

static int by_pair(const void *a, const void *b)
{
    return memcmp(a, b, 16);
}

/* The keys whose counts of records are asked for at the end. */
static uint8_t asked[3][12];
static uint64_t asked_fundings[3], asked_histories[3];

static void check_bucket(const char *build, size_t bucket, struct plain *p)
{
    char path[4096], name[25];
    size_t nf, nh;
    snprintf(path, sizeof path, "%s/scan/fundings/%05zu.dat", build, bucket);
    uint8_t *fundings = read_records(path, 1, &nf);
    snprintf(path, sizeof path, "%s/scan/histories/%05zu.dat", build, bucket);
    uint8_t *histories = read_records(path, 2, &nh);
    p->fundings += nf;
    p->histories += nh;

    /* Pass 2: plain, in the order of the file */
    for (size_t i = 0; i < nf; i++) {
        const uint8_t *r = fundings + 28 * i;
        uint64_t marked = be64(r + 20), amount = marked & ~(TOKEN_MARK | INDEX_BITS);
        uint64_t output = output_number(be32(r + 12), be32(r + 16));
        if (bucket_of(r) != bucket)
            FAIL("a funding record of bucket %zu has a key of another bucket", bucket);
        if (output == UINT64_MAX) {
            FAIL("funding record %zu of bucket %zu names no output of the chain", i, bucket);
            continue;
        }
        if (amount >> 51)
            FAIL("funding record %zu of bucket %zu has an amount of 2^51 or more besides its marks", i, bucket);
        p->amounts += amount;
        p->tokens += (marked & TOKEN_MARK) != 0;
        int unspent = bit_of(output);
        p->unspent += (uint64_t)unspent;
        p->balance += unspent ? amount : 0;
        if (is_replaced(output)) {
            hex12(r, name);
#pragma omp critical(print)
            printf("replaced: output %" PRIu64 " is in a funding record: key %s, transaction %u, position %u, %" PRIu64 " satoshis, bit %d\n",
                   output, name, be32(r + 12), be32(r + 16), amount, unspent);
            p->replaced_records++;
            p->replaced_unspent += (uint64_t)unspent;
            p->replaced_amounts += unspent ? amount : 0;
        }
    }
    for (size_t i = 0; i < nh; i++)
        if (bucket_of(histories + 16 * i) != bucket)
            FAIL("a history record of bucket %zu has a key of another bucket", bucket);
    for (int k = 0; k < 3; k++) {
        if (bucket_of(asked[k]) != bucket)
            continue;
        for (size_t i = 0; i < nf; i++)
            asked_fundings[k] += memcmp(fundings + 28 * i, asked[k], 12) == 0;
        for (size_t i = 0; i < nh; i++)
            asked_histories[k] += memcmp(histories + 16 * i, asked[k], 12) == 0;
    }

    /* Pass 3: what the records give for each key, against the file */
    uint8_t *pairs = malloc(16 * (nf + nh) + 1);
    if (pairs == NULL)
        die("no memory for the pairs of", path);
    for (size_t i = 0; i < nf; i++)
        memcpy(pairs + 16 * i, fundings + 28 * i, 16);
    memcpy(pairs + 16 * nf, histories, 16 * nh);
    free(histories);
    qsort(pairs, nf + nh, 16, by_pair);
    qsort(fundings, nf, 28, by_key_newest);

    size_t fi = 0, pi = 0, np = nf + nh;
    uint64_t at = bucket_start[bucket], stop = bucket_end[bucket];
    const uint8_t *file_end = addresses + addresses_size;
    if (at == UINT64_MAX)
        at = stop = 0;
    while (at < stop) {
        struct record r;
        if (!parse_start(addresses + at, file_end, &r)) {
            FAIL("bucket %zu: the record at offset %" PRIu64 " is not whole", bucket, at);
            break;
        }
        hex12(r.key, name);
        if (fi >= nf || memcmp(fundings + 28 * fi, r.key, 12) != 0) {
            FAIL("bucket %zu: the file has key %s where the funding records give another", bucket, name);
            break;
        }
        if (pi >= np || memcmp(pairs + 16 * pi, r.key, 12) != 0) {
            FAIL("bucket %zu: a history record has a key before %s that no funding record has", bucket, name);
            break;
        }
        /* The funding records of the key: the sums and the unspent
         * outputs, which are already in the order of the record */
        uint64_t received = 0, balance = 0, unspent = 0;
        const uint8_t *out = r.lists;
        int good = 1;
        size_t fj = fi;
        for (; fj < nf && memcmp(fundings + 28 * fj, r.key, 12) == 0; fj++) {
            const uint8_t *f = fundings + 28 * fj;
            if (fj > fi && memcmp(f + 12, f - 28 + 12, 8) == 0)
                FAIL("bucket %zu: two funding records of one output of key %s", bucket, name);
            uint64_t amount = be64(f + 20) & ~(TOKEN_MARK | INDEX_BITS);
            uint64_t output = output_number(be32(f + 12), be32(f + 16));
            received += amount;
            if (output == UINT64_MAX || !bit_of(output) || is_replaced(output))
                continue;
            unspent++;
            balance += amount;
            if (unspent <= r.unspent && (uint64_t)(r.end - out) >= 16 && memcmp(out, f + 12, 16) != 0)
                good = 0;
            out += 16;
        }
        if (!good || unspent != r.unspent || balance != r.balance || received != r.received)
            FAIL("bucket %zu: key %s has %" PRIu64 " unspent outputs, %" PRIu64 " held and %" PRIu64 " received in the file, and %" PRIu64 ", %" PRIu64 " and %" PRIu64 " by its funding records, or its outputs differ",
                 bucket, name, r.unspent, r.balance, r.received, unspent, balance, received);
        /* The history: the transactions of the pairs, once each, newest
         * first, in blocks of 1,024 counted from the oldest */
        size_t pj = pi;
        while (pj < np && memcmp(pairs + 16 * pj, r.key, 12) == 0)
            pj++;
        uint64_t blocks = (r.txs + 1023) / 1024;
        const uint8_t *table = r.lists + 16 * r.unspent;
        const uint8_t *h = table + (blocks > 1 ? 6 * blocks : 0);
        size_t next = pj; /* the pair after the next transaction */
        uint64_t seen = 0;
        good = h <= r.end;
        for (uint64_t b = 0; good && b < blocks; b++) {
            uint64_t length = b == 0 ? (r.txs - 1) % 1024 + 1 : 1024;
            const uint8_t *block = h;
            uint32_t number = 0;
            for (uint64_t i = 0; good && i < length; i++) {
                if (i == 0) {
                    if (r.end - h < 4) {
                        good = 0;
                        break;
                    }
                    number = be32(h);
                    h += 4;
                } else {
                    uint64_t difference;
                    h = vlq(h, r.end, &difference);
                    if (h == NULL || difference == 0 || difference > number) {
                        good = 0;
                        break;
                    }
                    number -= (uint32_t)difference;
                }
                /* the next transaction of the pairs, below the last one */
                if (next == pi) {
                    good = 0;
                    break;
                }
                uint32_t expected = be32(pairs + 16 * (next - 1) + 12);
                while (next > pi && be32(pairs + 16 * (next - 1) + 12) == expected)
                    next--;
                if (number != expected)
                    good = 0;
                seen++;
            }
            if (good && blocks > 1 &&
                (be32(table + 6 * b) != be32(block) || ((uint64_t)table[6 * b + 4] << 8 | table[6 * b + 5]) != (uint64_t)(h - block)))
                good = 0;
        }
        if (!good || h != r.end || next != pi || seen != r.txs)
            FAIL("bucket %zu: key %s has not the history that its records give", bucket, name);
        p->addresses++;
        p->txs += r.txs;
        p->records_unspent += r.unspent;
        p->records_received += r.received;
        p->records_balance += r.balance;
        fi = fj;
        pi = pj;
        at += r.size;
    }
    if (at != stop || fi != nf || pi != np)
        FAIL("bucket %zu: the file and the records do not end together: %zu of %zu funding records and %zu of %zu pairs", bucket, fi, nf, pi, np);
    free(pairs);
    free(fundings);
}

int main(int argc, char **argv)
{
    if (argc < 3) {
        fprintf(stderr, "usage: addresses_check INDEX BUILD [OUTPUT ...]\n");
        return 2;
    }
    const char *index = argv[1], *build = argv[2];
    char path[4096];
    for (int i = 3; i < argc && replaced_count < 64; i++)
        replaced[replaced_count++] = strtoull(argv[i], NULL, 10);
    load_chain(index, build);
    printf("chain: %zu blocks, %" PRIu64 " transactions, %" PRIu64 " outputs\n", block_count, chain_txs, chain_outputs);
    uint64_t set = 0;
    for (uint64_t i = 0; i < chain_outputs; i++)
        set += (uint64_t)bit_of(i);
    printf("chain: %" PRIu64 " outputs that no input spends\n", set);

    snprintf(path, sizeof path, "%s/scan/fundings", build);
    DIR *dir = opendir(path);
    if (dir == NULL)
        die("cannot list", path);
    for (struct dirent *e; (e = readdir(dir)) != NULL;)
        bucket_count += strlen(e->d_name) > 4 && strcmp(e->d_name + strlen(e->d_name) - 4, ".dat") == 0;
    closedir(dir);
    printf("buckets: %zu\n", bucket_count);
    bucket_start = malloc(bucket_count * sizeof *bucket_start);
    bucket_end = calloc(bucket_count, sizeof *bucket_end);
    memset(bucket_start, 0xff, bucket_count * sizeof *bucket_start);

    snprintf(path, sizeof path, "%s/addresses", index);
    addresses = map_file(path, &addresses_size);
    snprintf(path, sizeof path, "%s/addresses.keys", index);
    keys = map_file(path, &keys_size);

    struct totals t = pass_file();
    char name[25];
    printf("file: %zu bytes, table of %zu bytes and %zu entries\n", addresses_size, keys_size, entry_count);
    printf("file: %" PRIu64 " records, keys that rise strictly: %s\n", t.addresses, failures == 0 ? "yes" : "NO");
    printf("file: %" PRIu64 " transactions in the counts of the records\n", t.txs);
    printf("file: %" PRIu64 " unspent outputs in the counts of the records\n", t.unspent);
    printf("file: %" PRIu64 " satoshis received, summed\n", t.received);
    printf("file: %" PRIu64 " satoshis of the balances, summed\n", t.balance);
    printf("file: %" PRIu64 " records of 1 transaction, %" PRIu64 " of 2, %" PRIu64 " records larger than 4,096 bytes\n", t.one_tx, t.two_txs, t.over_block);
    hex12(t.most_txs_key, name);
    printf("file: most transactions of a record: %" PRIu64 ", key %s\n", t.most_txs, name);
    hex12(t.most_unspent_key, name);
    printf("file: most unspent outputs of a record: %" PRIu64 ", key %s\n", t.most_unspent, name);
    hex12(t.largest_key, name);
    printf("file: largest record: %" PRIu64 " bytes, key %s\n", t.largest, name);
    fflush(stdout);
    memcpy(asked[0], t.most_txs_key, 12);
    memcpy(asked[1], t.most_unspent_key, 12);
    memcpy(asked[2], t.largest_key, 12);

    struct plain total = {0};
    uint64_t largest_bucket = 0;
#pragma omp parallel for schedule(dynamic, 1)
    for (size_t b = 0; b < bucket_count; b++) {
        struct plain p = {0};
        check_bucket(build, b, &p);
#pragma omp critical(sum)
        {
            uint64_t *into = (uint64_t *)&total, *from = (uint64_t *)&p;
            for (size_t i = 0; i < sizeof p / sizeof(uint64_t); i++)
                into[i] += from[i];
            if (28 * p.fundings + 16 * p.histories > largest_bucket)
                largest_bucket = 28 * p.fundings + 16 * p.histories;
        }
    }
    printf("buckets: %" PRIu64 " funding records, %" PRIu64 " history records, largest bucket %" PRIu64 " bytes\n", total.fundings, total.histories, largest_bucket);
    printf("plain pass: %" PRIu64 " satoshis, the sum of the amounts of the funding records\n", total.amounts);
    printf("plain pass: %" PRIu64 " funding records of outputs that hold tokens\n", total.tokens);
    printf("plain pass: %" PRIu64 " funding records whose bit is set, %" PRIu64 " satoshis\n", total.unspent, total.balance);
    printf("plain pass: %" PRIu64 " funding records of replaced outputs, %" PRIu64 " with their bit set, %" PRIu64 " satoshis\n", total.replaced_records, total.replaced_unspent, total.replaced_amounts);
    printf("plain pass, less the replaced outputs: %" PRIu64 " unspent outputs, %" PRIu64 " satoshis\n", total.unspent - total.replaced_unspent, total.balance - total.replaced_amounts);
    printf("compared: %" PRIu64 " records with the records of their bucket, %" PRIu64 " transactions of histories\n", total.addresses, total.txs);
    for (int k = 0; k < 3; k++) {
        hex12(asked[k], name);
        printf("key %s: %" PRIu64 " funding records, %" PRIu64 " history records\n", name, asked_fundings[k], asked_histories[k]);
    }
    if (t.received != total.amounts)
        FAIL("the total received of the file is not the sum of the amounts");
    if (t.unspent != total.unspent - total.replaced_unspent)
        FAIL("the unspent outputs of the file are not those of the plain pass");
    if (t.balance != total.balance - total.replaced_amounts)
        FAIL("the balances of the file are not those of the plain pass");
    if (t.addresses != total.addresses || t.txs != total.txs)
        FAIL("the two passes over the file do not count the same records");
    printf("failures: %ld\n", failures);
    return failures != 0;
}
