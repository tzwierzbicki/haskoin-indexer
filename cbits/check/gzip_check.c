/*
 * A check of the gzip kernel, for run.sh, which compiles it with the
 * address and undefined-behaviour sanitizers. Bodies of many kinds and
 * sizes are compressed, each block into an allocation of exactly the room
 * that the header asks, and read back by the small decoder below, written
 * from RFC 1951 and 1952 apart from the kernel. The same body cut in other
 * pieces, or after a body that was left in the middle, must give the same
 * bytes.
 *
 * Prints what failed and exits with 1, or exits with 0.
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "haskoin_indexer_gzip.h"

static int failures = 0;

static void fail(const char *what, const char *body, size_t size)
{
    if (failures++ < 20)
        printf("FAIL %s: %s, %zu bytes\n", what, body, size);
}

/* ---- A decoder of gzip, slow and strict ---- */

struct reader {
    const uint8_t *in;
    size_t size, at; /* at: in bits */
    int bad;
};

static unsigned bits(struct reader *r, int n)
{
    unsigned value = 0;
    for (int i = 0; i < n; i++, r->at++) {
        if (r->at >= 8 * r->size) {
            r->bad = 1;
            return 0;
        }
        value |= (unsigned)(r->in[r->at >> 3] >> (r->at & 7) & 1) << i;
    }
    return value;
}

struct table {
    int count[16], symbol[288];
};

/* Codes from their lengths, which must use every code there is */
static void make_table(struct reader *r, struct table *t, const uint8_t *length, int n)
{
    int at[16] = {0}, left = 1;
    memset(t, 0, sizeof *t);
    for (int s = 0; s < n; s++)
        t->count[length[s]]++;
    for (int l = 1; l < 16; l++) {
        left = 2 * left - t->count[l];
        at[l] = l == 1 ? 0 : at[l - 1] + t->count[l - 1];
        if (left < 0) {
            r->bad = 1;
            return;
        }
    }
    if (left != 0)
        r->bad = 1;
    for (int s = 0; s < n; s++)
        if (length[s] != 0)
            t->symbol[at[length[s]]++] = s;
}

static int symbol(struct reader *r, const struct table *t)
{
    int code = 0, first = 0, index = 0;
    for (int l = 1; l < 16; l++) {
        code |= (int)bits(r, 1);
        if (code - first < t->count[l])
            return t->symbol[index + code - first];
        index += t->count[l];
        first = (first + t->count[l]) << 1;
        code <<= 1;
    }
    r->bad = 1;
    return 0;
}

/* Reads one member that fills "in" whole. Gives the size of the body, or
 * SIZE_MAX when something is wrong. */
static size_t gunzip(const uint8_t *in, size_t size, uint8_t *out, size_t room,
                     const struct haskoin_indexer_gzip *g)
{
    static const uint8_t order[19] = {16, 17, 18, 0, 8, 7, 9, 6, 10, 5,
                                      11, 4, 12, 3, 13, 2, 14, 1, 15};
    struct reader r = {in, size, 80, 0};
    size_t n = 0;
    if (size < 18 || in[0] != 0x1f || in[1] != 0x8b || in[2] != 8 || in[3] != 0)
        return SIZE_MAX;
    for (unsigned last = 0; !last && !r.bad;) {
        last = bits(&r, 1);
        unsigned kind = bits(&r, 2);
        if (kind == 0) {
            r.at = (r.at + 7) & ~(size_t)7;
            unsigned length = bits(&r, 16);
            if ((bits(&r, 16) ^ length) != 0xffff || n + length > room)
                return SIZE_MAX;
            for (; length > 0; length--)
                out[n++] = (uint8_t)bits(&r, 8);
            continue;
        }
        if (kind != 2)
            return SIZE_MAX;
        uint8_t length[320] = {0}, orders[19] = {0};
        struct table codes, distances;
        int literal_count = (int)bits(&r, 5) + 257, distance_count = (int)bits(&r, 5) + 1;
        int order_count = (int)bits(&r, 4) + 4;
        for (int i = 0; i < order_count; i++)
            orders[order[i]] = (uint8_t)bits(&r, 3);
        make_table(&r, &codes, orders, 19);
        for (int i = 0; i < literal_count + distance_count && !r.bad;) {
            int s = symbol(&r, &codes);
            int run = s < 16 ? 1 : s == 16 ? 3 + (int)bits(&r, 2) : s == 17 ? 3 + (int)bits(&r, 3) : 11 + (int)bits(&r, 7);
            if ((s == 16 && i == 0) || i + run > literal_count + distance_count)
                return SIZE_MAX;
            uint8_t value = s < 16 ? (uint8_t)s : s == 16 ? length[i - 1] : 0;
            for (; run > 0; run--)
                length[i++] = value;
        }
        make_table(&r, &codes, length, literal_count);
        make_table(&r, &distances, length + literal_count, distance_count);
        for (int s; !r.bad && (s = symbol(&r, &codes)) != 256;) {
            if (s < 256) {
                if (n >= room)
                    return SIZE_MAX;
                out[n++] = (uint8_t)s;
                continue;
            }
            int more = s < 265 || s == 285 ? 0 : (s - 261) / 4;
            size_t repeat = s == 285 ? 258 : s < 265 ? (size_t)s - 254 : (size_t)(4 + (s - 261) % 4) * (1u << more) + 3;
            repeat += bits(&r, more);
            int d = symbol(&r, &distances);
            int far = d < 4 ? 0 : d / 2 - 1;
            size_t distance = d < 4 ? (size_t)d + 1 : (size_t)(2 + d % 2) * (1u << far) + 1;
            distance += bits(&r, far);
            if (s > 285 || d > 29 || distance > n || n + repeat > room)
                return SIZE_MAX;
            for (; repeat > 0; repeat--, n++)
                out[n] = out[n - distance];
        }
    }
    r.at = (r.at + 7) & ~(size_t)7;
    uint32_t crc = bits(&r, 16);
    crc |= bits(&r, 16) << 16;
    uint32_t length = bits(&r, 16);
    length |= bits(&r, 16) << 16;
    if (r.bad || r.at != 8 * size || length != n || crc != haskoin_indexer_gzip_crc(g, 1, 0, out, n))
        return SIZE_MAX;
    return n;
}

/* ---- The bodies ---- */

static uint32_t seed = 1;

static uint32_t chance(void)
{
    seed ^= seed << 13;
    seed ^= seed >> 17;
    seed ^= seed << 5;
    return seed;
}

static void fill_bytes(uint8_t *b, size_t n)
{
    for (size_t i = 0; i < n; i++)
        b[i] = (uint8_t)chance();
}

static void fill_one(uint8_t *b, size_t n)
{
    memset(b, 'a', n);
}

static void fill_hex(uint8_t *b, size_t n)
{
    for (size_t i = 0; i < n; i++)
        b[i] = (uint8_t) "0123456789abcdef"[chance() & 15];
}

static void fill_json(uint8_t *b, size_t n)
{
    char row[200];
    for (size_t i = 0; i < n;) {
        int size = snprintf(row, sizeof row, "{\"txid\":\"%08x%08x%08x%08x\",\"block\":{\"height\":%u,\"position\":%u}},",
                            chance(), chance(), chance(), chance(), chance() % 900000, chance() % 3000);
        for (int k = 0; k < size && i < n; k++)
            b[i++] = (uint8_t)row[k];
    }
}

/* Byte k comes twice as often as byte k + 1: the codes of the rare ones
 * are longer than deflate allows, and are cut. */
static void fill_steep(uint8_t *b, size_t n)
{
    for (size_t i = 0; i < n; i++)
        b[i] = (uint8_t)__builtin_ctz(chance() | 1u << 24);
}

/* Hex, which has no repeats, with letters each half as frequent as the one
 * before, and in the middle eight that come once: their codes are the
 * longest there are, and in a row they fill the bits that wait to be
 * written. */
static void fill_rare(uint8_t *b, size_t n)
{
    fill_hex(b, n);
    for (size_t i = 0; i < n; i++)
        if (chance() % 16 == 0)
            b[i] = (uint8_t)('A' + __builtin_ctz(chance() | 1u << 24));
    for (size_t i = 0; i < 8 && n / 2 + i < n; i++)
        b[n / 2 + i] = (uint8_t)('p' + i);
}

/* A repeat from as far back as deflate reaches, and one byte further. */
static void fill_far(uint8_t *b, size_t n)
{
    fill_bytes(b, n);
    for (size_t i = 32769; i + 90 <= n; i += 100)
        memcpy(b + i, b + i - 32768 - (i / 100 & 1), 90);
}

/* ---- The check ---- */

/* Compresses in pieces of at most "piece" bytes. Free the result. */
static uint8_t *gzipped(struct haskoin_indexer_gzip *g, const uint8_t *b,
                        size_t n, size_t piece, size_t *size)
{
    uint8_t *all = malloc(n + (n / HASKOIN_INDEXER_GZIP_BLOCK + 1) * HASKOIN_INDEXER_GZIP_MORE);
    size_t at = 0, held = 0;
    *size = 0;
    haskoin_indexer_gzip_start(g);
    for (;;) {
        size_t want = n - at < piece ? n - at : piece;
        size_t took = haskoin_indexer_gzip_take(g, b + at, want);
        at += took;
        held += took;
        if (at < n && took == want)
            continue;
        uint8_t *out = malloc(held + HASKOIN_INDEXER_GZIP_MORE);
        size_t made = haskoin_indexer_gzip_block(g, at == n, out);
        memcpy(all + *size, out, made);
        *size += made;
        free(out);
        held = 0;
        if (at == n)
            return all;
    }
}

static void check_body(struct haskoin_indexer_gzip *g, const char *name,
                       void (*fill)(uint8_t *, size_t), size_t n)
{
    uint8_t *b = malloc(n + (n == 0)), *back = malloc(n + 1);
    fill(b, n);
    size_t size, again;
    uint8_t *made = gzipped(g, b, n, SIZE_MAX, &size);
    if (gunzip(made, size, back, n, g) != n || memcmp(b, back, n) != 0)
        fail("the body does not come back", name, n);
    /* A body left in the middle, then the same one in odd pieces */
    haskoin_indexer_gzip_start(g);
    haskoin_indexer_gzip_take(g, b, n / 2);
    uint8_t *other = gzipped(g, b, n, 1021, &again);
    if (again != size || memcmp(made, other, size) != 0)
        fail("other pieces give other bytes", name, n);
    free(made);
    free(other);
    free(back);
    free(b);
}

static void check_crc(const struct haskoin_indexer_gzip *g)
{
    static const uint8_t digits[] = "123456789";
    /* The check value of CRC-32/ISO-HDLC, the CRC of gzip */
    if (haskoin_indexer_gzip_crc(g, 1, 0, digits, 9) != 0xcbf43926)
        fail("the CRC", "123456789", 9);
    for (size_t n = 0; n < 400; n++) {
        uint8_t *b = malloc(n + (n == 0));
        fill_bytes(b, n);
        uint32_t whole = haskoin_indexer_gzip_crc(g, 1, 0, b, n);
        uint32_t half = haskoin_indexer_gzip_crc(g, 0, 0, b, n / 3);
        if (haskoin_indexer_gzip_crc(g, 0, 0, b, n) != whole ||
            haskoin_indexer_gzip_crc(g, 0, half, b + n / 3, n - n / 3) != whole)
            fail("the CRC of the processor", "bytes", n);
        free(b);
    }
}

int main(void)
{
    static const struct {
        const char *name;
        void (*fill)(uint8_t *, size_t);
    } kinds[] = {{"random bytes", fill_bytes}, {"one letter", fill_one},
                 {"hex", fill_hex},            {"JSON", fill_json},
                 {"steep", fill_steep},        {"far repeats", fill_far},
                 {"rare letters", fill_rare}};
    static const size_t sizes[] = {860, 1000, 4096, 32767, 32768, 32769, 65534, 65535,
                                   65536, 98303, 98304, 131069, 131070, 131071, 300000, 1000000};
    struct haskoin_indexer_gzip *g = malloc(haskoin_indexer_gzip_size());
    haskoin_indexer_gzip_init(g);
    check_crc(g);
    for (size_t k = 0; k < sizeof kinds / sizeof *kinds; k++) {
        for (size_t n = 0; n < 600; n++)
            check_body(g, kinds[k].name, kinds[k].fill, n);
        for (size_t s = 0; s < sizeof sizes / sizeof *sizes; s++)
            check_body(g, kinds[k].name, kinds[k].fill, sizes[s]);
    }
    free(g);
    if (failures > 0)
        printf("%d failures\n", failures);
    return failures > 0;
}
