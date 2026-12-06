/*
 * A check of the totals of an index against Bitcoin Core, which shares no
 * code with the indexer: the unspent outputs that the index describes at
 * a height must be the set of unspent outputs that the node holds at that
 * height. It also checks an index of Bitcoin Cash against Bitcoin Cash
 * Node: see "On Bitcoin Cash" below.
 *
 * A node with coinstatsindex=1 gives the totals of its set at a height:
 *
 *   bitcoin-cli gettxoutsetinfo none HEIGHT
 *
 * "bestblock" is the hash of the block at HEIGHT, "txouts" and
 * "total_amount" the count and the amount of the outputs in the set after
 * that block, "total_unspendable_amount" the amount that never entered
 * the set up to that block, and "block_info" the amounts of that one
 * block. This program computes the same numbers from the node's block
 * files and the spenders of the index. It prints its checks first, then
 * the numbers, one on each line after "The numbers of gettxoutsetinfo",
 * with the name of the field of the node: block_info.unspendables.bip30
 * is the field bip30 of unspendables of block_info.
 *
 * What the node never stores (Bitcoin Core 32.1: CScript::IsUnspendable,
 * CCoinsViewCache::AddCoin, CoinStatsIndex::CustomAppend):
 *
 *   scripts            an output whose script starts with OP_RETURN, or
 *                      is longer than 10,000 bytes
 *   genesis_block      the coinbase of the first block, which the node
 *                      never connects: the subsidy of that block
 *   bip30              a coinbase that a later coinbase with the same id
 *                      replaced before anything spent it: the subsidy of
 *                      its block. The node names two blocks of mainnet,
 *                      91,722 and 91,812. This program finds them from
 *                      the ids of the coinbases of the chain.
 *   unclaimed_rewards  the subsidy and the fees of a block that its
 *                      coinbase does not claim
 *
 * An output is in the set at HEIGHT when it is in a block up to HEIGHT,
 * is none of the above, and spenders.dat gives it no spender, or a
 * spender after the last transaction of the block at HEIGHT. The four
 * kinds and the amount of the set add up to the subsidies of all the
 * blocks.
 *
 * What is independent of the indexer, and what is not:
 *
 *   - The chain is mapped here: the start of every record of the block
 *     files, the hash of each header, and the headers linked back from
 *     the block that the manifest names to a block with no parent. The
 *     hash at HEIGHT must be "bestblock" of the node.
 *   - Each block of the chain is parsed here, and the merkle root of the
 *     ids of its transactions must be the one of its header. So every
 *     amount and every script summed here is the one that the chain
 *     commits to.
 *   - The rules above, the search of the replaced coinbases, the rule of
 *     the addresses and the sums are written here.
 *   - INDEX/spenders.dat is what is under test.
 *   - INDEX/blocks.dat gives the number of the first transaction and of
 *     the first output of each block, so that a block is counted before
 *     the blocks before it are. After the pass, both are checked against
 *     the counts of the parse from the first block on. Its counts, its
 *     sums of outputs and its fees, which the indexer took from the undo
 *     data, are compared with the parse and with the amounts that
 *     spenders.dat says each block spends.
 *   - INDEX/addresses gives the sum of the balances of its records: the
 *     amount of the set less the outputs with no address. "Has an
 *     address" is the rule of haskoin-core (scriptToAddressBS) on a
 *     network with SegWit: a key hash, a script hash, or a witness
 *     program of version 0 (20 or 32 bytes) or 1 to 16 (2 to 40 bytes),
 *     each pushed by a direct push.
 *
 * On Bitcoin Cash, which the option --cash names:
 *
 *   - Bitcoin Cash Node writes the magic bytes of Bitcoin at the start of
 *     each record of its block files (diskMagic of its chainparams.cpp,
 *     v29.2.0): those of mainnet and of regtest are the ones of Bitcoin
 *     Core, so the files do not tell the chain.
 *   - Bitcoin Cash Node has no coinstatsindex: "bitcoin-cli
 *     gettxoutsetinfo" gives the set at its best block only, so the index
 *     must be built with that block as its best block, and only "txouts"
 *     and "total_amount" compare. The node has no xor.dat.
 *   - The script field of an output that holds tokens is a token prefix
 *     (CashTokens), then the locking script. The prefix is read here as
 *     haskoin-core reads it (Haskoin.Script.CashToken); Bitcoin Cash Node
 *     reads it the same way (token::OutputData of src/primitives/token.h
 *     of v29.2.0), and keeps a field whose prefix it cannot read whole as
 *     its locking script (token::UnwrapScriptPubKey).
 *   - What is unspendable is the locking script (CTxOut::scriptPubKey,
 *     with the tokens apart): it starts with OP_RETURN, or is longer than
 *     10,000 bytes.
 *   - "Has an address" is the rule of haskoin-core on a network with
 *     CashAddr: a key hash, a script hash of 20 bytes or of 32 bytes
 *     (OP_HASH256 <32 bytes> OP_EQUAL), and no witness program; for an
 *     output with tokens, the address of the locking script.
 *
 * Usage: totals_check [--cash] BLOCKS INDEX [HEIGHT]
 *
 *   --cash  the node is Bitcoin Cash Node: see "On Bitcoin Cash"
 *   BLOCKS  the blocks folder of the node: blk*.dat and xor.dat, if the
 *           node writes one, read only. The undo files are not read.
 *   INDEX   a folder of the index with its manifest
 *   HEIGHT  the height of the check, the height of the manifest when left
 *           out. The address file is summed only at that height, and only
 *           in an index with no recent files.
 *
 * Exits with 0 when every check passes, 1 when one fails, 2 when it
 * cannot run. For mainnet at height 978,084 it reads the 787 GB of the
 * block files of the chain, 24 GB of spenders and 49 GB of addresses:
 * 3 to 5 minutes with 12 threads on the machine it was written on.
 * OMP_NUM_THREADS sets the count of threads. It holds a block file for
 * each thread and about 300 bytes for each block of the files. It maps
 * spenders.dat and the address file: the system counts their pages in
 * its resident memory, and takes them back when it needs the room.
 *
 * A spender comes after the block of its output, or in that block, but
 * is never the transaction of the output. In a block of Bitcoin it comes
 * after the transaction of the output. A block of Bitcoin Cash since
 * November 2018 has its transactions in the order of their ids, and may
 * spend an output of a transaction after the spender. The files of both
 * chains have the same magic bytes on mainnet and on regtest, so this
 * program cannot tell which rule holds: it fails on a spender that no
 * chain allows, and prints the count of the spenders before their output
 * in its block, which must be 0 on Bitcoin.
 *
 * A change of one record of spenders.dat shows: an output with no
 * spender where it has one changes the totals, and the block that spends
 * it has one input more than its spent outputs, fees that are not those
 * of blocks.dat, and a coinbase that claims more than it may. A spender
 * moved to a transaction of another block leaves the totals as they are,
 * and shows in both blocks.
 *
 * Build: cc -O2 -fopenmp -o totals_check bench/check/totals_check.c -lcrypto
 * (OpenSSL 3, for SHA-256.)
 */

#define _GNU_SOURCE
#include <fcntl.h>
#include <inttypes.h>
#include <omp.h>
#include <openssl/evp.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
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

static void die(const char *what, const char *detail)
{
    fprintf(stderr, "%s: %s\n", what, detail);
    exit(2);
}

static void *allocate(size_t size)
{
    void *p = calloc(1, size == 0 ? 1 : size);
    if (p == NULL)
        die("no memory", "calloc");
    return p;
}

static double seconds(void)
{
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (double)t.tv_sec + (double)t.tv_nsec / 1e9;
}

/* ---- numbers, hashes and files ---- */

static inline uint32_t le32(const uint8_t *p)
{
    return (uint32_t)p[3] << 24 | (uint32_t)p[2] << 16 | (uint32_t)p[1] << 8 | p[0];
}
static inline uint64_t le64(const uint8_t *p)
{
    return (uint64_t)le32(p + 4) << 32 | le32(p);
}
static inline uint64_t be48(const uint8_t *p)
{
    uint64_t x = 0;
    for (int i = 0; i < 6; i++)
        x = x << 8 | p[i];
    return x;
}

/* A hash as the node prints it: its bytes in reverse order, in hex. */
static const char *hash_hex(const uint8_t *hash, char out[65])
{
    for (int i = 0; i < 32; i++)
        sprintf(out + 2 * i, "%02x", hash[31 - i]);
    return out;
}

static int parse_hash(const char *text, uint8_t hash[32])
{
    if (strlen(text) != 64)
        return 0;
    for (int i = 0; i < 32; i++) {
        unsigned byte;
        if (sscanf(text + 2 * i, "%2x", &byte) != 1)
            return 0;
        hash[31 - i] = (uint8_t)byte;
    }
    return 1;
}

/* An amount in satoshis as the node prints it in bitcoins. */
static const char *btc(int64_t satoshis, char out[32])
{
    uint64_t magnitude = satoshis < 0 ? -(uint64_t)satoshis : (uint64_t)satoshis;
    snprintf(out, 32, "%s%" PRIu64 ".%08" PRIu64, satoshis < 0 ? "-" : "",
             magnitude / 100000000, magnitude % 100000000);
    return out;
}

static EVP_MD *sha256;

struct piece {
    const uint8_t *bytes;
    size_t size;
};

/* SHA-256 twice, of the pieces one after the other: the hash of a header,
 * of a transaction and of a node of a merkle tree. */
static void sha256d(EVP_MD_CTX *ctx, const struct piece *pieces, int count, uint8_t out[32])
{
    uint8_t once[32];
    int ok = EVP_DigestInit_ex2(ctx, sha256, NULL);
    for (int i = 0; i < count; i++)
        ok = ok && EVP_DigestUpdate(ctx, pieces[i].bytes, pieces[i].size);
    ok = ok && EVP_DigestFinal_ex(ctx, once, NULL);
    ok = ok && EVP_DigestInit_ex2(ctx, sha256, NULL);
    ok = ok && EVP_DigestUpdate(ctx, once, 32);
    ok = ok && EVP_DigestFinal_ex(ctx, out, NULL);
    if (!ok)
        die("SHA-256 failed", "OpenSSL");
}

static void sha256d_of(EVP_MD_CTX *ctx, const uint8_t *bytes, size_t size, uint8_t out[32])
{
    struct piece whole = {bytes, size};
    sha256d(ctx, &whole, 1, out);
}

static void read_at(int fd, uint8_t *into, size_t size, uint64_t offset, const char *path)
{
    size_t got = 0;
    while (got < size) {
        ssize_t n = pread(fd, into + got, size - got, (off_t)(offset + got));
        if (n <= 0)
            die("cannot read", path);
        got += (size_t)n;
    }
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

/* ---- the manifest ---- */

struct manifest {
    uint64_t height, txs, outputs;
    uint8_t tip[32];
    char blocks[256], spenders[256], addresses[256], address_keys[256];
    uint64_t addresses_size;
    int recent; /* 1 when the index has recent files */
};

static void read_manifest(const char *index, struct manifest *m)
{
    char path[4096], line[1024], text[256];
    snprintf(path, sizeof path, "%s/manifest", index);
    FILE *f = fopen(path, "r");
    if (f == NULL)
        die("cannot open", path);
    memset(m, 0, sizeof *m);
    if (fgets(line, sizeof line, f) == NULL || strcmp(line, "haskoin-indexer-manifest 1\n") != 0)
        die("not a manifest of version 1", path);
    int fields = 0, end = 0;
    while (!end && fgets(line, sizeof line, f) != NULL) {
        if (sscanf(line, "height %" SCNu64, &m->height) == 1 ||
            sscanf(line, "transactions %" SCNu64, &m->txs) == 1 ||
            sscanf(line, "outputs %" SCNu64, &m->outputs) == 1 ||
            sscanf(line, "blocks %255s", m->blocks) == 1 ||
            sscanf(line, "spenders %255s", m->spenders) == 1 ||
            sscanf(line, "addresses-base %255s %255s %" SCNu64, m->addresses, m->address_keys, &m->addresses_size) == 3)
            fields++;
        else if (sscanf(line, "block %255s", text) == 1 && parse_hash(text, m->tip))
            fields++;
        else if (strncmp(line, "txids-recent ", 13) == 0 || strncmp(line, "addresses-recent ", 17) == 0)
            m->recent = 1;
        else if (strcmp(line, "end\n") == 0)
            end = 1;
    }
    fclose(f);
    if (!end || fields != 7)
        die("a manifest that is not whole", path);
}

/* ---- the node's block files ---- */

static const char *blocks_folder;
static int file_count;
static uint8_t xor_key[8];
static uint8_t magic[4];
static uint64_t halving_interval;
/* whether the node is Bitcoin Cash Node (--cash): see the header */
static int cash;

static void block_path(int number, char *out, size_t size)
{
    snprintf(out, size, "%s/blk%05d.dat", blocks_folder, number);
}

/* Byte N of a block file is masked with byte N modulo 8 of the key of
 * xor.dat. A node without xor.dat, older than Bitcoin Core 28, has a key
 * of zeros. */
static void unmask(uint8_t *bytes, size_t size, uint64_t offset)
{
    uint8_t k[8];
    uint64_t word;
    for (int j = 0; j < 8; j++)
        k[j] = xor_key[(offset + (uint64_t)j) % 8];
    memcpy(&word, k, 8);
    if (word == 0)
        return;
    size_t i = 0;
    for (; i + 8 <= size; i += 8) {
        uint64_t x;
        memcpy(&x, bytes + i, 8);
        x ^= word;
        memcpy(bytes + i, &x, 8);
    }
    for (; i < size; i++)
        bytes[i] ^= k[i % 8];
}

/* The key of xor.dat, the count of the block files, and the network from
 * the magic bytes of the first record: its subsidy halves every 150
 * blocks on regtest, every 210,000 elsewhere, on Bitcoin as on Bitcoin
 * Cash. Bitcoin Cash Node writes those of Bitcoin on mainnet and on
 * regtest, and cd22a792 on its testnet4 (diskMagic of its
 * chainparams.cpp, v29.2.0). */
static const char *open_blocks_folder(void)
{
    char path[4096];
    snprintf(path, sizeof path, "%s/xor.dat", blocks_folder);
    int fd = open(path, O_RDONLY);
    if (fd >= 0) {
        struct stat st;
        if (fstat(fd, &st) != 0 || st.st_size != 8)
            die("not a key of 8 bytes", path);
        read_at(fd, xor_key, 8, 0, path);
        close(fd);
    }
    for (struct stat st;; file_count++) {
        block_path(file_count, path, sizeof path);
        if (stat(path, &st) != 0)
            break;
    }
    if (file_count == 0)
        die("no block file in", blocks_folder);
    block_path(0, path, sizeof path);
    fd = open(path, O_RDONLY);
    if (fd < 0)
        die("cannot open", path);
    read_at(fd, magic, 4, 0, path);
    close(fd);
    unmask(magic, 4, 0);
    static const struct {
        uint8_t magic[4];
        const char *name;
        uint64_t halving;
    } networks[] = {
        {{0xf9, 0xbe, 0xb4, 0xd9}, "main", 210000},
        {{0x0b, 0x11, 0x09, 0x07}, "testnet3", 210000},
        {{0x1c, 0x16, 0x3f, 0x28}, "testnet4", 210000},
        {{0x0a, 0x03, 0xcf, 0x40}, "signet", 210000},
        {{0xfa, 0xbf, 0xb5, 0xda}, "regtest", 150},
        {{0xcd, 0x22, 0xa7, 0x92}, "testnet4 of Bitcoin Cash", 210000},
    };
    for (size_t i = 0; i < sizeof networks / sizeof networks[0]; i++)
        if (memcmp(magic, networks[i].magic, 4) == 0) {
            halving_interval = networks[i].halving;
            return networks[i].name;
        }
    die("the magic bytes of no network of Bitcoin Core or of Bitcoin Cash Node", path);
    return NULL;
}

static uint64_t subsidy(uint64_t height)
{
    uint64_t halvings = height / halving_interval;
    return halvings >= 64 ? 0 : 5000000000ULL >> halvings;
}

/* ---- the map of the chain ---- */

/* A record of a block file: the block that it holds, and where. */
struct header {
    uint8_t hash[32], prev[32];
    uint32_t file, offset, size;
    uint32_t places; /* the count of the records that hold this block */
};

static struct header *headers;
static size_t header_count;
static uint32_t *slots;
static size_t slot_mask;

/* Walks the records of a block file from its start, and reads only the
 * 8 bytes of the start of each record and the header of its block. The
 * walk stops at bytes that are not a record: the space that the node
 * reserves at the end of a file, or a record that it is writing. */
static void walk_file(int number, EVP_MD_CTX *ctx, struct header **out, size_t *count)
{
    char path[4096];
    block_path(number, path, sizeof path);
    int fd = open(path, O_RDONLY);
    struct stat st;
    if (fd < 0 || fstat(fd, &st) != 0)
        die("cannot open", path);
    size_t room = 0;
    uint8_t start[88];
    for (uint64_t at = 0; at + sizeof start <= (uint64_t)st.st_size;) {
        read_at(fd, start, sizeof start, at, path);
        unmask(start, sizeof start, at);
        uint32_t size = le32(start + 4);
        if (memcmp(start, magic, 4) != 0 || size < 80 || at + 8 + size > (uint64_t)st.st_size)
            break;
        if (*count == room) {
            room = room == 0 ? 1024 : 2 * room;
            *out = realloc(*out, room * sizeof **out);
            if (*out == NULL)
                die("no memory", "realloc");
        }
        struct header *e = &(*out)[(*count)++];
        sha256d_of(ctx, start + 8, 80, e->hash);
        memcpy(e->prev, start + 12, 32);
        e->file = (uint32_t)number;
        e->offset = (uint32_t)(at + 8);
        e->size = size;
        e->places = 1;
        at += 8 + size;
    }
    close(fd);
}

static size_t slot_of(const uint8_t *hash)
{
    uint64_t x;
    memcpy(&x, hash, 8);
    return (size_t)x & slot_mask;
}

/* The record of a block, or -1. A block that is in several records has
 * the first of them. */
static int64_t find_header(const uint8_t *hash)
{
    for (size_t s = slot_of(hash);; s = (s + 1) & slot_mask) {
        if (slots[s] == 0)
            return -1;
        if (memcmp(headers[slots[s] - 1].hash, hash, 32) == 0)
            return slots[s] - 1;
    }
}

static void map_files(void)
{
    struct header **parts = allocate((size_t)file_count * sizeof *parts);
    size_t *counts = allocate((size_t)file_count * sizeof *counts);
#pragma omp parallel
    {
        EVP_MD_CTX *ctx = EVP_MD_CTX_new();
#pragma omp for schedule(dynamic, 4)
        for (int f = 0; f < file_count; f++)
            walk_file(f, ctx, &parts[f], &counts[f]);
        EVP_MD_CTX_free(ctx);
    }
    for (int f = 0; f < file_count; f++)
        header_count += counts[f];
    headers = allocate(header_count * sizeof *headers);
    size_t at = 0;
    for (int f = 0; f < file_count; f++) {
        if (counts[f] > 0)
            memcpy(headers + at, parts[f], counts[f] * sizeof *headers);
        at += counts[f];
        free(parts[f]);
    }
    free(parts);
    free(counts);
    size_t slot_count = 1;
    while (slot_count < 2 * header_count)
        slot_count *= 2;
    slots = allocate(slot_count * sizeof *slots);
    slot_mask = slot_count - 1;
    for (size_t i = 0; i < header_count; i++) {
        size_t s = slot_of(headers[i].hash);
        for (; slots[s] != 0; s = (s + 1) & slot_mask)
            if (memcmp(headers[slots[s] - 1].hash, headers[i].hash, 32) == 0)
                break;
        if (slots[s] != 0)
            headers[slots[s] - 1].places++;
        else
            slots[s] = (uint32_t)(i + 1);
    }
}

static size_t top;     /* the height of the check */
static uint32_t *chain; /* the record of the block at each height */

/* The chain that ends at the block of the manifest, from its parents. */
static void link_chain(const uint8_t *tip, uint64_t height)
{
    static const uint8_t none[32];
    char hex[65];
    chain = allocate((height + 1) * sizeof *chain);
    int64_t e = find_header(tip);
    if (e < 0)
        die("the block files do not hold the block of the manifest", hash_hex(tip, hex));
    for (uint64_t h = height;; h--) {
        chain[h] = (uint32_t)e;
        const uint8_t *prev = headers[e].prev;
        if (h == 0) {
            if (memcmp(prev, none, 32) != 0)
                die("the chain of the manifest has more blocks than its height says", hash_hex(prev, hex));
            return;
        }
        if (memcmp(prev, none, 32) == 0)
            die("the chain of the manifest has fewer blocks than its height says", "");
        if ((e = find_header(prev)) < 0)
            die("the block files do not hold a block of the chain", hash_hex(prev, hex));
    }
}

/* ---- the table of blocks of the index ---- */

#define BLOCK_RECORD 180

static const uint8_t *table;
static uint32_t *first_tx;     /* from blocks.dat: checked after the pass */
static uint64_t *first_output; /* the same */
static uint64_t limit_tx;      /* the first transaction after HEIGHT, the same */

/* The numbers of blocks.dat, and the places of its blocks compared with
 * the map of this program: the count of the blocks whose header or place
 * differs. */
static uint64_t read_table(const char *index, const struct manifest *m, EVP_MD_CTX *ctx)
{
    char path[4096];
    size_t size;
    snprintf(path, sizeof path, "%s/%s", index, m->blocks);
    table = map_file(path, &size);
    if (size < BLOCK_RECORD * (m->height + 1))
        die("fewer records than the blocks of the manifest", path);
    first_tx = allocate((top + 1) * sizeof *first_tx);
    first_output = allocate((top + 1) * sizeof *first_output);
    uint64_t places = 0;
    for (size_t h = 0; h <= top; h++) {
        const uint8_t *r = table + BLOCK_RECORD * h;
        const struct header *e = &headers[chain[h]];
        uint8_t hash[32];
        sha256d_of(ctx, r, 80, hash);
        if (memcmp(hash, e->hash, 32) != 0 || le32(r + 80) != e->file || le32(r + 84) != e->offset ||
            le32(r + 88) != e->size) {
            if (places++ < 10)
                FAIL("block %zu: blocks.dat has another header or another place than the block files", h);
        }
        first_tx[h] = le32(r + 104);
        first_output[h] = le64(r + 120);
    }
    limit_tx = (uint64_t)first_tx[top] + le32(table + BLOCK_RECORD * top + 108);
    return places;
}

/* The height of the block of a transaction number below limit_tx. */
static size_t block_of(uint32_t tx)
{
    size_t low = 0, high = top + 1;
    while (high - low > 1) {
        size_t middle = low + (high - low) / 2;
        if (first_tx[middle] <= tx)
            low = middle;
        else
            high = middle;
    }
    return low;
}

/* ---- the pass over the blocks ---- */

/* The outputs of the coinbase of a block, or of its other transactions. */
struct sums {
    uint64_t value;        /* the outputs that the node stores */
    uint64_t scripts;      /* the outputs that it never stores */
    uint64_t unspendables; /* their count */
    uint64_t unspent;      /* stored, and unspent at HEIGHT */
    uint64_t unspent_value;
    uint64_t addressed; /* of those, the outputs with an address */
    uint64_t addressed_value;
    uint64_t tokens; /* of those, the outputs that hold tokens */
};

struct block {
    uint32_t txs, inputs, outputs; /* counted by the parse */
    int whole;                     /* parsed to its end, with its root */
    uint64_t output_value;
    struct sums coinbase, others;
    uint8_t coinbase_id[32];
    /* what spenders.dat says that the inputs of this block spend: added
     * by the thread of the block of each output */
    uint64_t spent_value, spent_count;
};

static struct block *blocks;
static const uint8_t *spenders;
static uint64_t spender_count, settled_txs; /* of the manifest */

#define NO_SPENDER 0xffffffffu
/* Bytes of a record of spenders.dat: the number of the spender, then the
 * index of its input, which this check does not read. */
#define SPENDER_RECORD 6

/* What the pass saw in spenders.dat besides the sums. */
struct seen {
    uint64_t no_spender;        /* outputs with no spender at HEIGHT, of every kind */
    uint64_t spent_later;       /* of those, outputs with a spender after HEIGHT */
    uint64_t unsettled;         /* numbers at or above the count of the manifest, read as none */
    uint64_t spent_unspendable; /* an output that nothing can spend, with a spender */
    uint64_t spent_early;       /* a spender before the block of its output, or the transaction of the output */
    uint64_t spent_ahead;       /* a spender before its output in the block of its output: see the header */
    uint64_t outside;           /* an output number past the outputs of the manifest */
};

/* Whether a script has an address for haskoin-core on a network with
 * SegWit, or on Bitcoin Cash: see the header. */
static int has_address(const uint8_t *s, uint64_t n)
{
    /* OP_DUP OP_HASH160 <20 bytes> OP_EQUALVERIFY OP_CHECKSIG */
    if (n == 25 && s[0] == 0x76 && s[1] == 0xa9 && s[2] == 20 && s[23] == 0x88 && s[24] == 0xac)
        return 1;
    /* OP_HASH160 <20 bytes> OP_EQUAL */
    if (n == 23 && s[0] == 0xa9 && s[1] == 20 && s[22] == 0x87)
        return 1;
    /* OP_HASH256 <32 bytes> OP_EQUAL, on Bitcoin Cash */
    if (cash)
        return n == 35 && s[0] == 0xaa && s[1] == 32 && s[34] == 0x87;
    /* OP_0 <20 or 32 bytes>, or OP_1 to OP_16 <2 to 40 bytes> */
    if (n >= 4 && n <= 42 && s[1] == n - 2)
        return (s[0] == 0x00 && (n == 22 || n == 34)) || (s[0] >= 0x51 && s[0] <= 0x60);
    return 0;
}

/* A compact size of a token prefix at "*at", in its shortest form, of
 * any size: 0 when it is not, else 1, with "*at" past it. */
static int token_number(const uint8_t *s, uint64_t n, uint64_t *at, uint64_t *number)
{
    if (*at >= n)
        return 0;
    uint8_t first = s[(*at)++];
    uint64_t width = first == 0xfd ? 2 : first == 0xfe ? 4 : first == 0xff ? 8 : 0;
    *number = first;
    if (width == 0)
        return 1;
    if (n - *at < width)
        return 0;
    *number = 0;
    for (uint64_t i = 0; i < width; i++)
        *number |= (uint64_t)s[*at + i] << (8 * i);
    *at += width;
    return *number >= (width == 2 ? 0xfd : width == 4 ? 0x10000 : 0x100000000);
}

/* The size of the token prefix of a script field of Bitcoin Cash, or 0
 * for a field with none that can be read whole: the byte ef, the
 * category of 32 bytes, the flags, then a commitment and an amount when
 * the flags say so. Flags: 0x80 reserved, 0x40 a commitment, 0x20 an NFT,
 * 0x10 an amount, and the capability of the NFT below, at most 2; a
 * commitment and a capability only with an NFT. */
static uint64_t token_prefix(const uint8_t *s, uint64_t n)
{
    uint64_t at = 34, number;
    if (n < at || s[0] != 0xef)
        return 0;
    uint8_t flags = s[33];
    int nft = (flags & 0x20) != 0;
    if ((flags & 0x80) || !(nft || (flags & 0x10)) || (flags & 0x0f) > 2 || (!nft && (flags & 0x4f)))
        return 0;
    if (flags & 0x40) {
        if (!token_number(s, n, &at, &number) || number == 0 || number > n - at)
            return 0;
        at += number;
    }
    if ((flags & 0x10) && (!token_number(s, n, &at, &number) || number == 0 || number >> 63))
        return 0;
    return at;
}

static void count_output(struct block *b, int coinbase, uint32_t first, uint32_t tx, uint64_t number, uint64_t value,
                         const uint8_t *script, uint64_t size, struct seen *seen)
{
    uint32_t spender = NO_SPENDER;
    if (number < spender_count)
        spender = le32(spenders + SPENDER_RECORD * number);
    else
        seen->outside++;
    if (spender != NO_SPENDER && spender >= settled_txs) {
        seen->unsettled++;
        spender = NO_SPENDER;
    }
    /* The locking script of an output with tokens is after its prefix */
    uint64_t prefix = cash ? token_prefix(script, size) : 0;
    script += prefix;
    size -= prefix;
    int unspendable = (size > 0 && script[0] == 0x6a) || size > 10000;
    struct sums *s = coinbase ? &b->coinbase : &b->others;
    b->output_value += value;
    if (unspendable) {
        s->scripts += value;
        s->unspendables++;
    } else {
        s->value += value;
    }
    if (spender < limit_tx) {
        if (unspendable)
            seen->spent_unspendable++;
        if (spender < first || spender == tx)
            seen->spent_early++;
        else if (spender < tx)
            seen->spent_ahead++;
        struct block *by = &blocks[block_of(spender)];
        __atomic_add_fetch(&by->spent_value, value, __ATOMIC_RELAXED);
        __atomic_add_fetch(&by->spent_count, 1, __ATOMIC_RELAXED);
        return;
    }
    seen->no_spender++;
    seen->spent_later += spender != NO_SPENDER;
    if (unspendable)
        return;
    s->unspent++;
    s->unspent_value += value;
    s->tokens += prefix > 0;
    if (has_address(script, size)) {
        s->addressed++;
        s->addressed_value += value;
    }
}

struct cursor {
    const uint8_t *at, *end;
    int bad;
};

static const uint8_t *take(struct cursor *c, uint64_t size)
{
    if (c->bad || (uint64_t)(c->end - c->at) < size) {
        c->bad = 1;
        return NULL;
    }
    const uint8_t *p = c->at;
    c->at += size;
    return p;
}

/* A compact size of Bitcoin Core: 1, 3, 5 or 9 bytes, at most 2^25. */
static uint64_t compact(struct cursor *c)
{
    const uint8_t *p = take(c, 1);
    uint64_t n = 0;
    if (p == NULL)
        return 0;
    if (*p < 0xfd)
        n = *p;
    else if (*p == 0xfd && (p = take(c, 2)) != NULL)
        n = (uint64_t)p[0] | (uint64_t)p[1] << 8;
    else if (*p == 0xfe && (p = take(c, 4)) != NULL)
        n = le32(p);
    else if (*p == 0xff && (p = take(c, 8)) != NULL)
        n = le64(p);
    if (n > 0x02000000)
        c->bad = 1;
    return c->bad ? 0 : n;
}

/* What a thread keeps from one block file to the next. */
struct scratch {
    EVP_MD_CTX *ctx;
    uint8_t *buffer;
    size_t buffer_size;
    uint8_t (*ids)[32];
    size_t id_room;
    struct seen seen;
};

/* The root of the merkle tree of the ids, which it overwrites. */
static void merkle_root(EVP_MD_CTX *ctx, uint8_t (*ids)[32], size_t count, uint8_t root[32])
{
    while (count > 1) {
        for (size_t i = 0; i < (count + 1) / 2; i++) {
            uint8_t pair[64];
            memcpy(pair, ids[2 * i], 32);
            memcpy(pair + 32, ids[2 * i + 1 < count ? 2 * i + 1 : 2 * i], 32);
            sha256d_of(ctx, pair, 64, ids[i]);
        }
        count = (count + 1) / 2;
    }
    memcpy(root, ids[0], 32);
}

/* Parses the block at a height, as Bitcoin Core reads a transaction
 * (UnserializeTransaction), and counts each of its outputs. */
static void parse_block(size_t h, const uint8_t *bytes, uint32_t size, struct scratch *s)
{
    struct block *b = &blocks[h];
    struct cursor c = {bytes, bytes + size, 0};
    const uint8_t *header = take(&c, 80);
    uint8_t hash[32];
    sha256d_of(s->ctx, header, 80, hash);
    if (memcmp(hash, headers[chain[h]].hash, 32) != 0) {
        FAIL("block %zu: the bytes of the block file changed after the map", h);
        return;
    }
    uint64_t count = compact(&c);
    if (count == 0 || count > size / 60) {
        FAIL("block %zu: %" PRIu64 " transactions in %" PRIu32 " bytes", h, count, size);
        return;
    }
    if (count > s->id_room) {
        s->id_room = count;
        s->ids = realloc(s->ids, count * 32);
        if (s->ids == NULL)
            die("no memory", "realloc");
    }
    uint64_t position = 0;
    for (uint64_t i = 0; i < count && !c.bad; i++) {
        const uint8_t *version = take(&c, 4);
        int witness = 0;
        if (c.at < c.end && *c.at == 0) {
            const uint8_t *flags = take(&c, 2);
            if (flags == NULL || flags[1] != 1)
                c.bad = 1;
            witness = 1;
        }
        const uint8_t *body = c.at;
        uint64_t inputs = compact(&c);
        for (uint64_t j = 0; j < inputs && !c.bad; j++) {
            take(&c, 36);
            take(&c, compact(&c));
            take(&c, 4);
        }
        uint64_t outputs = compact(&c);
        for (uint64_t j = 0; j < outputs && !c.bad; j++) {
            const uint8_t *value = take(&c, 8);
            uint64_t script_size = compact(&c);
            const uint8_t *script = take(&c, script_size);
            if (script != NULL)
                count_output(b, i == 0, first_tx[h], (uint32_t)(first_tx[h] + i), first_output[h] + position++,
                             le64(value), script, script_size, &s->seen);
        }
        const uint8_t *body_end = c.at;
        for (uint64_t j = 0; witness && j < inputs && !c.bad; j++) {
            uint64_t items = compact(&c);
            for (uint64_t k = 0; k < items && !c.bad; k++)
                take(&c, compact(&c));
        }
        const uint8_t *lock_time = take(&c, 4);
        if (c.bad || inputs == 0 || outputs == 0)
            break;
        struct piece pieces[3] = {{version, 4}, {body, (size_t)(body_end - body)}, {lock_time, 4}};
        sha256d(s->ctx, pieces, 3, s->ids[i]);
        b->inputs += (uint32_t)inputs;
        b->outputs += (uint32_t)outputs;
        b->txs++;
    }
    if (c.bad || c.at != c.end || b->txs != count) {
        FAIL("block %zu: not a block that Bitcoin Core reads, at byte %td", h, c.at - bytes);
        return;
    }
    memcpy(b->coinbase_id, s->ids[0], 32);
    uint8_t root[32];
    merkle_root(s->ctx, s->ids, count, root);
    if (memcmp(root, header + 36, 32) != 0) {
        FAIL("block %zu: the merkle root of its transactions is not the one of its header", h);
        return;
    }
    b->whole = 1;
}

static size_t *order;      /* the heights, by block file and offset */
static size_t *file_start; /* the first entry of each file in "order" */

static int by_place(const void *a, const void *b)
{
    const struct header *x = &headers[chain[*(const size_t *)a]];
    const struct header *y = &headers[chain[*(const size_t *)b]];
    if (x->file != y->file)
        return x->file < y->file ? -1 : 1;
    return x->offset < y->offset ? -1 : x->offset > y->offset;
}

/* Reads the part of a block file that holds blocks of the chain, and
 * parses each of them. */
static void pass_file(int f, struct scratch *s)
{
    size_t first = file_start[f], end = file_start[f + 1];
    if (first == end)
        return;
    uint64_t from = headers[chain[order[first]]].offset - 8;
    const struct header *last = &headers[chain[order[end - 1]]];
    uint64_t to = (uint64_t)last->offset + last->size;
    if (to - from > s->buffer_size) {
        s->buffer_size = to - from;
        s->buffer = realloc(s->buffer, s->buffer_size);
        if (s->buffer == NULL)
            die("no memory", "realloc");
    }
    char path[4096];
    block_path(f, path, sizeof path);
    int fd = open(path, O_RDONLY);
    if (fd < 0)
        die("cannot open", path);
    read_at(fd, s->buffer, to - from, from, path);
    close(fd);
    unmask(s->buffer, to - from, from);
    for (size_t i = first; i < end; i++) {
        const struct header *e = &headers[chain[order[i]]];
        parse_block(order[i], s->buffer + (e->offset - from), e->size, s);
    }
}

static struct seen pass_blocks(void)
{
    order = allocate((top + 1) * sizeof *order);
    for (size_t h = 0; h <= top; h++)
        order[h] = h;
    qsort(order, top + 1, sizeof *order, by_place);
    file_start = allocate(((size_t)file_count + 1) * sizeof *file_start);
    for (size_t i = 0, f = 0; f <= (size_t)file_count; f++) {
        while (i <= top && headers[chain[order[i]]].file < f)
            i++;
        file_start[f] = i;
    }
    struct seen all = {0};
    int done = 0;
#pragma omp parallel
    {
        struct scratch s = {EVP_MD_CTX_new(), NULL, 0, NULL, 0, {0}};
#pragma omp for schedule(dynamic, 1)
        for (int f = 0; f < file_count; f++) {
            pass_file(f, &s);
            int n = __atomic_add_fetch(&done, 1, __ATOMIC_RELAXED);
            if (n % 500 == 0)
                fprintf(stderr, "pass: %d of %d block files\n", n, file_count);
        }
#pragma omp critical(seen)
        {
            uint64_t *into = (uint64_t *)&all, *from = (uint64_t *)&s.seen;
            for (size_t i = 0; i < sizeof all / sizeof(uint64_t); i++)
                into[i] += from[i];
        }
        EVP_MD_CTX_free(s.ctx);
        free(s.buffer);
        free(s.ids);
    }
    return all;
}

/* ---- after the pass ---- */

/* The numbers of blocks.dat that the pass used must be the counts of the
 * parse, from the first block on; then its other fields are compared. */
static void check_table(void)
{
    uint64_t txs = 0, outputs = 0, broken = 0, numbers = 0, counts = 0, fees = 0, spends = 0;
    for (size_t h = 0; h <= top; h++) {
        const struct block *b = &blocks[h];
        const uint8_t *r = table + BLOCK_RECORD * h;
        broken += !b->whole;
        if (first_tx[h] != txs || first_output[h] != outputs) {
            if (numbers++ < 10)
                FAIL("block %zu: blocks.dat numbers its first transaction %" PRIu32 " and its first output %" PRIu64
                     ", the parse %" PRIu64 " and %" PRIu64, h, first_tx[h], first_output[h], txs, outputs);
        }
        txs += b->txs;
        outputs += b->outputs;
        if (le32(r + 108) != b->txs || le32(r + 112) != b->outputs || le32(r + 116) != b->inputs ||
            le64(r + 136) != b->output_value) {
            if (counts++ < 10)
                FAIL("block %zu: blocks.dat has other counts or another sum of outputs than the parse", h);
        }
        /* The fees: what the inputs spend, less the outputs of the
         * transactions that have inputs to spend. */
        uint64_t paid = b->others.value + b->others.scripts;
        int64_t fee = h == 0 ? 0 : (int64_t)(b->spent_value - paid);
        if ((int64_t)le64(r + 128) != fee) {
            if (fees++ < 10)
                FAIL("block %zu: fees of %" PRId64 " by spenders.dat, of %" PRIu64 " in blocks.dat", h, fee,
                     le64(r + 128));
        }
        uint64_t inputs = h == 0 ? 0 : (uint64_t)b->inputs - 1;
        if (b->spent_count != inputs) {
            if (spends++ < 10)
                FAIL("block %zu: spenders.dat names it the spender of %" PRIu64 " outputs, and it has %" PRIu64
                     " inputs besides the coinbase", h, b->spent_count, inputs);
        }
    }
    if (txs != limit_tx)
        FAIL("the transactions of the parse end at %" PRIu64 ", blocks.dat at %" PRIu64, txs, limit_tx);
    printf("parse: %zu blocks, %" PRIu64 " transactions, %" PRIu64 " outputs\n", top + 1, txs, outputs);
    printf("parse: %" PRIu64 " blocks not parsed whole or with another merkle root\n", broken);
    printf("blocks.dat: %" PRIu64 " blocks with other numbers than the parse, %" PRIu64
           " with other counts or sums, %" PRIu64 " with other fees than spenders.dat gives\n", numbers, counts, fees);
    printf("spenders.dat: %" PRIu64 " blocks whose count of spent outputs is not their count of inputs\n", spends);
}

struct coinbase_id {
    uint8_t id[32];
    size_t height;
};

static int by_id(const void *a, const void *b)
{
    const struct coinbase_id *x = a, *y = b;
    int c = memcmp(x->id, y->id, 32);
    return c != 0 ? c : (x->height > y->height) - (x->height < y->height);
}

/* A coinbase is replaced when a later coinbase of the chain has its id:
 * its outputs were overwritten in the set of the node (BIP30). */
static uint8_t *replaced_coinbases(void)
{
    uint8_t *replaced = allocate(top + 1);
    struct coinbase_id *ids = allocate((top + 1) * sizeof *ids);
    for (size_t h = 0; h <= top; h++) {
        memcpy(ids[h].id, blocks[h].coinbase_id, 32);
        ids[h].height = h;
    }
    qsort(ids, top + 1, sizeof *ids, by_id);
    char hex[65];
    for (size_t i = 0; i + 1 <= top; i++)
        if (memcmp(ids[i].id, ids[i + 1].id, 32) == 0) {
            replaced[ids[i].height] = 1;
            printf("bip30: the coinbase of block %zu, %s, is replaced by the one of block %zu\n", ids[i].height,
                   hash_hex(ids[i].id, hex), ids[i + 1].height);
        }
    free(ids);
    return replaced;
}

/* The totals that the node gives, from the sums of the blocks. */
struct totals {
    uint64_t txouts, amount, genesis, bip30, scripts, subsidies;
    int64_t unclaimed;
    uint64_t addressed, addressed_value, unspendables, tokens;
    /* the block at HEIGHT alone */
    int64_t tip_unclaimed;
    uint64_t tip_genesis, tip_bip30, tip_scripts;
};

static void add_sums(struct totals *t, const struct sums *s)
{
    t->txouts += s->unspent;
    t->amount += s->unspent_value;
    t->scripts += s->scripts;
    t->unspendables += s->unspendables;
    t->addressed += s->addressed;
    t->addressed_value += s->addressed_value;
    t->tokens += s->tokens;
}

static struct totals total(const uint8_t *replaced)
{
    struct totals t = {0};
    uint64_t negative = 0;
    for (size_t h = 0; h <= top; h++) {
        const struct block *b = &blocks[h];
        uint64_t reward = subsidy(h);
        uint64_t genesis = 0, bip30 = 0, scripts = b->others.scripts;
        t.subsidies += reward;
        /* The node never connects the first block. */
        if (h == 0) {
            genesis = reward;
            scripts = 0;
        } else {
            add_sums(&t, &b->others);
            if (replaced[h]) {
                bip30 = reward;
            } else {
                add_sums(&t, &b->coinbase);
                scripts += b->coinbase.scripts;
            }
        }
        /* What the inputs spend and the subsidy, less what the node
         * stores and what it counts elsewhere. */
        int64_t unclaimed = h == 0 ? 0
                                   : (int64_t)(b->spent_value + reward) -
                                         (int64_t)(b->others.value + (replaced[h] ? 0 : b->coinbase.value) +
                                                   genesis + bip30 + scripts);
        if (unclaimed < 0 && negative++ < 10)
            FAIL("block %zu: its coinbase claims %" PRId64 " satoshis more than its subsidy and its fees", h,
                 -unclaimed);
        t.genesis += genesis;
        t.bip30 += bip30;
        t.unclaimed += unclaimed;
        if (h == top) {
            t.tip_unclaimed = unclaimed;
            t.tip_genesis = genesis;
            t.tip_bip30 = bip30;
            t.tip_scripts = scripts;
        }
    }
    return t;
}

/* ---- the address file ---- */

/* A number of variable length: groups of 7 bits, the most significant
 * first, each byte but the last with its top bit set. NULL when it passes
 * "end" or is longer than 10 bytes. */
static const uint8_t *vlq(const uint8_t *p, const uint8_t *end, uint64_t *value)
{
    uint64_t x = 0;
    for (int i = 0; i < 10 && p < end; i++) {
        uint8_t b = *p++;
        x = x << 7 | (b & 0x7f);
        if (!(b & 0x80)) {
            *value = x;
            return p;
        }
    }
    return NULL;
}

struct address_sums {
    uint64_t records, unspent, balance;
};

/* The sums of the starts of the records: each block of the table of first
 * keys is walked alone, and must end where the next one starts. */
static struct address_sums sum_address_file(const char *index, const struct manifest *m)
{
    char path[4096];
    size_t size, keys_size;
    snprintf(path, sizeof path, "%s/%s", index, m->addresses);
    const uint8_t *file = map_file(path, &size);
    if (size != m->addresses_size)
        die("not the size that the manifest gives", path);
    snprintf(path, sizeof path, "%s/%s", index, m->address_keys);
    const uint8_t *keys = map_file(path, &keys_size);
    if (keys_size % 18 != 0)
        die("not a table of entries of 18 bytes", path);
    size_t entries = keys_size / 18;
    uint64_t records = 0, unspent = 0, balance = 0;
#pragma omp parallel for schedule(dynamic, 1024) reduction(+ : records, unspent, balance)
    for (size_t e = 0; e < entries; e++) {
        uint64_t at = be48(keys + 18 * e + 12);
        uint64_t stop = e + 1 < entries ? be48(keys + 18 * (e + 1) + 12) : size;
        while (at < stop) {
            uint64_t body, txs, outputs, received, sum = 0;
            const uint8_t *end = file + stop;
            const uint8_t *q = at + 12 <= stop ? vlq(file + at + 12, end, &body) : NULL;
            if (q != NULL && body <= (uint64_t)(end - q)) {
                end = q + body;
                if ((q = vlq(q, end, &txs)) && (q = vlq(q, end, &outputs)) && (q = vlq(q, end, &received)) &&
                    outputs > 0)
                    q = vlq(q, end, &sum);
            } else {
                q = NULL;
            }
            if (q == NULL) {
                FAIL("the address file has no whole record at offset %" PRIu64, at);
                break;
            }
            records++;
            unspent += outputs;
            balance += sum;
            at = (uint64_t)(end - file);
        }
    }
    return (struct address_sums){records, unspent, balance};
}

/* ---- the report ---- */

int main(int argc, char **argv)
{
    if (argc > 1 && strcmp(argv[1], "--cash") == 0) {
        cash = 1;
        argc--;
        argv++;
    }
    if (argc < 3 || argc > 4) {
        fprintf(stderr, "usage: totals_check [--cash] BLOCKS INDEX [HEIGHT]\n");
        return 2;
    }
    blocks_folder = argv[1];
    const char *index = argv[2];
    char path[4096], hex[65], a[32], b[32], c[32], d[32];
    struct manifest m;
    read_manifest(index, &m);
    top = argc == 4 ? strtoull(argv[3], NULL, 10) : m.height;
    if (top > m.height)
        die("a height above the one of the manifest", argv[3]);
    settled_txs = m.txs;
    sha256 = EVP_MD_fetch(NULL, "SHA256", NULL);
    if (sha256 == NULL)
        die("no SHA-256", "OpenSSL");
    EVP_MD_CTX *ctx = EVP_MD_CTX_new();

    double start = seconds();
    const char *network = open_blocks_folder();
    map_files();
    link_chain(m.tip, m.height);
    uint64_t twice = 0;
    for (size_t h = 0; h <= m.height; h++)
        twice += headers[chain[h]].places > 1;
    printf("network: %s%s, a subsidy that halves every %" PRIu64 " blocks\n", network, cash ? ", Bitcoin Cash Node" : "", halving_interval);
    printf("map: %d block files, %zu records, the chain of the manifest has %" PRIu64
           " blocks, %" PRIu64 " of them in more than one record, in %.1f s\n",
           file_count, header_count, m.height + 1, twice, seconds() - start);
    fflush(stdout);

    printf("blocks.dat: %" PRIu64 " blocks with another header or another place than the map\n",
           read_table(index, &m, ctx));
    snprintf(path, sizeof path, "%s/%s", index, m.spenders);
    size_t spenders_size;
    spenders = map_file(path, &spenders_size);
    if (spenders_size / SPENDER_RECORD < m.outputs)
        die("fewer spenders than the outputs of the manifest", path);
    spender_count = m.outputs;
    blocks = allocate((top + 1) * sizeof *blocks);
    start = seconds();
    struct seen seen = pass_blocks();
    printf("pass: %d threads, %.1f s\n", omp_get_max_threads(), seconds() - start);
    check_table();
    if (top == m.height && limit_tx != m.txs)
        FAIL("the manifest counts %" PRIu64 " transactions, blocks.dat %" PRIu64, m.txs, limit_tx);
    uint8_t *replaced = replaced_coinbases();
    struct totals t = total(replaced);

    printf("spenders.dat: %" PRIu64 " outputs with no spender at the height, %" PRIu64
           " of them with a spender after it, %" PRIu64 " with a number of a fold that did not complete\n",
           seen.no_spender, seen.spent_later, seen.unsettled);
    printf("spenders.dat: %" PRIu64 " unspendable outputs with a spender, %" PRIu64
           " spenders before the block of their output or in the transaction of the output, %" PRIu64
           " outputs past the count of the manifest\n",
           seen.spent_unspendable, seen.spent_early, seen.outside);
    printf("spenders.dat: %" PRIu64 " spenders before their output in its block, which only a block"
           " in the order of the ids has (Bitcoin Cash)\n",
           seen.spent_ahead);
    if (seen.spent_unspendable || seen.spent_early || seen.outside)
        FAIL("spenders.dat names spenders that cannot be");
    printf("set: %" PRIu64 " unspendable outputs, which the node does not store\n", t.unspendables);
    printf("set: %" PRIu64 " unspent outputs with an address, %s BTC\n", t.addressed,
           btc((int64_t)t.addressed_value, a));
    printf("set: %" PRIu64 " unspent outputs with no address, %s BTC\n", t.txouts - t.addressed,
           btc((int64_t)(t.amount - t.addressed_value), a));
    if (cash)
        printf("set: %" PRIu64 " unspent outputs that hold tokens\n", t.tokens);
    uint64_t unspendable = t.genesis + t.bip30 + t.scripts + (uint64_t)t.unclaimed;
    printf("set: the subsidies of all the blocks, %s BTC, less the amount and the unspendable amount: %s\n",
           btc((int64_t)t.subsidies, a), btc((int64_t)(t.subsidies - t.amount - unspendable), b));
    if (t.amount + unspendable != t.subsidies)
        FAIL("the amounts do not add up to the subsidies");
    printf("unspendable up to the height: genesis_block %s, bip30 %s, scripts %s, unclaimed_rewards %s\n",
           btc((int64_t)t.genesis, a), btc((int64_t)t.bip30, b), btc((int64_t)t.scripts, c),
           btc(t.unclaimed, d));

    if (top == m.height && !m.recent) {
        start = seconds();
        struct address_sums s = sum_address_file(index, &m);
        printf("addresses: %" PRIu64 " records, %" PRIu64 " unspent outputs, %s BTC, in %.1f s\n", s.records,
               s.unspent, btc((int64_t)s.balance, a), seconds() - start);
        if (s.unspent != t.addressed || s.balance != t.addressed_value)
            FAIL("the address file does not hold the unspent outputs with an address");
    } else {
        printf("addresses: not summed: the address file is of another height, or has a recent file\n");
    }

    const struct block *tip = &blocks[top];
    printf("\nThe numbers of gettxoutsetinfo none %zu:\n", top);
    printf("height %zu\n", top);
    printf("bestblock %s\n", hash_hex(headers[chain[top]].hash, hex));
    printf("txouts %" PRIu64 "\n", t.txouts);
    printf("total_amount %s\n", btc((int64_t)t.amount, a));
    printf("total_unspendable_amount %s\n", btc((int64_t)unspendable, a));
    printf("block_info.prevout_spent %s\n", btc((int64_t)tip->spent_value, a));
    printf("block_info.coinbase %s\n",
           btc(top == 0 || replaced[top] ? 0 : (int64_t)tip->coinbase.value, a));
    printf("block_info.new_outputs_ex_coinbase %s\n", btc((int64_t)tip->others.value, a));
    printf("block_info.unspendable %s\n",
           btc((int64_t)(t.tip_genesis + t.tip_bip30 + t.tip_scripts) + t.tip_unclaimed, a));
    printf("block_info.unspendables.genesis_block %s\n", btc((int64_t)t.tip_genesis, a));
    printf("block_info.unspendables.bip30 %s\n", btc((int64_t)t.tip_bip30, a));
    printf("block_info.unspendables.scripts %s\n", btc((int64_t)t.tip_scripts, a));
    printf("block_info.unspendables.unclaimed_rewards %s\n", btc(t.tip_unclaimed, a));
    printf("\nfailures: %ld\n", failures);
    EVP_MD_CTX_free(ctx);
    return failures != 0;
}
