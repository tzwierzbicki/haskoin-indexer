/*
 * An encoder of gzip for JSON that is mostly hex: haskoin_indexer_gzip.h
 * says why, and what it does otherwise than zlib.
 */

#include <stdatomic.h>
#include <string.h>

#include "haskoin_indexer_gzip.h"

#if defined(__x86_64__) && (defined(__GNUC__) || defined(__clang__))
#define HAVE_PCLMUL 1
#include <cpuid.h>
#include <immintrin.h>
#endif

#define BLOCK HASKOIN_INDEXER_GZIP_BLOCK
/* How far back a repeat of deflate reaches, and its longest length. */
#define REACH 32768
#define LONGEST 258
/* The shortest repeat that is looked for. */
#define SHORTEST 6
/* The hashes that the table tells apart: 14 bits find 0.3 % more and miss
 * the first cache more often. */
#define HASH_BITS 13
/* The search steps one byte further for each 1 << PATIENCE misses: 6 as in
 * LZ4 took a quarter more time for the same size. */
#define PATIENCE 3
/* No code is longer than this, although deflate allows 15 bits: four
 * literals then fit in the 57 bits that are free after a flush. */
#define LONGEST_CODE 14

#define LITERALS 286
#define DISTANCES 30
#define END_OF_BLOCK 256

/* Bytes as they are, then a repeat. */
struct repeat {
    uint32_t literals;
    uint16_t length;
    uint16_t distance;
};

/* A prefix code: for each symbol its bits, the first one the least
 * significant, and how many. */
struct code {
    uint16_t bits[LITERALS];
    uint8_t length[LITERALS];
};

struct haskoin_indexer_gzip {
    /* For each hash, where in the body it was seen last: the low 16 bits
     * of the place, with 16 more bits of the hash above them. A repeat
     * reaches back half of what 16 bits count, and every one is compared,
     * so a place that is older than it looks costs a comparison and no
     * more. The bits of the hash spare almost every look at the old place,
     * which is often out of the first cache: without them the search took
     * up to twice the time. */
    uint32_t places[1 << HASH_BITS];
    /* The place of window[0]. */
    uint32_t base;
    /* The window: bytes written before, then those of the block. */
    uint32_t before, taken;
    uint32_t crc, size;
    int started;
    /* The bits that do not fill a byte yet, from one block to the next. */
    uint64_t bits;
    unsigned bit_count;
    struct repeat repeats[BLOCK / SHORTEST + 1];
    uint32_t crc_table[8][256];
    /* 8 more, for the reads of 8 bytes. */
    uint8_t window[REACH + BLOCK + 8];
};

static inline uint64_t load64(const uint8_t *p)
{
    uint64_t word;
    memcpy(&word, p, 8);
#if defined(__BYTE_ORDER__) && __BYTE_ORDER__ == __ORDER_BIG_ENDIAN__
    word = __builtin_bswap64(word);
#endif
    return word;
}

static inline void store64(uint8_t *p, uint64_t word)
{
#if defined(__BYTE_ORDER__) && __BYTE_ORDER__ == __ORDER_BIG_ENDIAN__
    word = __builtin_bswap64(word);
#endif
    memcpy(p, &word, 8);
}

/* ---- The CRC-32 ---- */

/* Entry [0][n] is the CRC of the byte n, by the reflected polynomial
 * 0xEDB88320, and [k][n] that of n with k zeros after it. */
static void make_crc_table(uint32_t table[8][256])
{
    for (uint32_t n = 0; n < 256; n++) {
        uint32_t crc = n;
        for (int i = 0; i < 8; i++)
            crc = (crc >> 1) ^ (0xedb88320 & -(crc & 1));
        table[0][n] = crc;
    }
    for (int k = 1; k < 8; k++)
        for (int n = 0; n < 256; n++)
            table[k][n] = (table[k - 1][n] >> 8) ^ table[0][table[k - 1][n] & 0xff];
}

/* Adds bytes to a CRC that has not had its final exclusive or: 8 at a
 * time through the tables. */
static uint32_t crc_portable(const uint32_t table[8][256], uint32_t crc,
                             const uint8_t *p, size_t size)
{
    for (; size >= 8; p += 8, size -= 8) {
        uint64_t w = load64(p) ^ crc;
        crc = table[7][w & 0xff] ^ table[6][(w >> 8) & 0xff] ^
              table[5][(w >> 16) & 0xff] ^ table[4][(w >> 24) & 0xff] ^
              table[3][(w >> 32) & 0xff] ^ table[2][(w >> 40) & 0xff] ^
              table[1][(w >> 48) & 0xff] ^ table[0][w >> 56];
    }
    for (; size > 0; p++, size--)
        crc = table[0][(crc ^ *p) & 0xff] ^ (crc >> 8);
    return crc;
}

#ifdef HAVE_PCLMUL

/* The same for a multiple of 16 bytes, 64 or more, with the carry-less
 * product of the processor, which folds 64 bytes at a time: "Fast CRC
 * Computation for Generic Polynomials Using PCLMULQDQ Instruction", Intel,
 * 2009, with its constants for this polynomial (page 22). */
__attribute__((target("pclmul,sse4.1"))) static uint32_t
crc_pclmul(uint32_t crc, const uint8_t *p, size_t size)
{
    const __m128i by64 = _mm_set_epi64x(0x1c6e41596, 0x154442bd4);
    const __m128i by16 = _mm_set_epi64x(0x0ccaa009e, 0x1751997d0);
    const __m128i to64 = _mm_set_epi64x(0, 0x163cd6124);
    const __m128i barrett = _mm_set_epi64x(0x1f7011641, 0x1db710641);
    const __m128i low32 = _mm_setr_epi32(-1, 0, -1, 0);
#define LOAD(i) _mm_loadu_si128((const __m128i *)(p + 16 * (i)))
#define FOLD(x, by, next)                                                     \
    _mm_xor_si128(_mm_xor_si128(_mm_clmulepi64_si128(x, by, 0x00),            \
                                _mm_clmulepi64_si128(x, by, 0x11)),           \
                  next)
    __m128i a = _mm_xor_si128(LOAD(0), _mm_cvtsi32_si128((int)crc));
    __m128i b = LOAD(1), c = LOAD(2), d = LOAD(3);
    for (p += 64, size -= 64; size >= 64; p += 64, size -= 64) {
        a = FOLD(a, by64, LOAD(0));
        b = FOLD(b, by64, LOAD(1));
        c = FOLD(c, by64, LOAD(2));
        d = FOLD(d, by64, LOAD(3));
    }
    a = FOLD(a, by16, b);
    a = FOLD(a, by16, c);
    a = FOLD(a, by16, d);
    for (; size >= 16; p += 16, size -= 16)
        a = FOLD(a, by16, LOAD(0));
#undef FOLD
#undef LOAD
    /* 128 bits to 64, then Barrett's reduction to 32 */
    a = _mm_xor_si128(_mm_srli_si128(a, 8), _mm_clmulepi64_si128(a, by16, 0x10));
    a = _mm_xor_si128(_mm_srli_si128(a, 4),
                      _mm_clmulepi64_si128(_mm_and_si128(a, low32), to64, 0x00));
    __m128i t = _mm_clmulepi64_si128(_mm_and_si128(a, low32), barrett, 0x10);
    t = _mm_clmulepi64_si128(_mm_and_si128(t, low32), barrett, 0x00);
    return (uint32_t)_mm_extract_epi32(_mm_xor_si128(a, t), 1);
}

/* The answer of the processor, asked once, as haskoin_indexer_crc32c.c
 * does. -1 until asked. */
static atomic_int has_pclmul = -1;

static int processor_has_pclmul(void)
{
    int known = atomic_load_explicit(&has_pclmul, memory_order_relaxed);
    if (known < 0) {
        unsigned int eax, ebx, ecx, edx;
        known = __get_cpuid(1, &eax, &ebx, &ecx, &edx) &&
                (ecx & bit_PCLMUL) != 0 && (ecx & bit_SSE4_1) != 0;
        atomic_store_explicit(&has_pclmul, known, memory_order_relaxed);
    }
    return known;
}

#endif /* HAVE_PCLMUL */

uint32_t haskoin_indexer_gzip_crc(const struct haskoin_indexer_gzip *g,
                                  int portable, uint32_t crc,
                                  const uint8_t *bytes, size_t size)
{
    crc = ~crc;
#ifdef HAVE_PCLMUL
    if (!portable && size >= 64 && processor_has_pclmul()) {
        size_t folded = size & ~(size_t)15;
        crc = crc_pclmul(crc, bytes, folded);
        bytes += folded;
        size -= folded;
    }
#endif
    (void)portable;
    return ~crc_portable(g->crc_table, crc, bytes, size);
}

/* ---- The search of repeats ---- */

/* The hash of the first SHORTEST bytes: its highest bits are the best. */
static inline uint64_t hash_of(uint64_t word)
{
    return (word << (64 - 8 * SHORTEST)) * 0x9e3779b185ebca87u;
}

/* What the table holds for a hash seen at a place. */
static inline uint32_t entry_of(uint64_t hash, uint32_t place)
{
    return (uint32_t)(hash >> (48 - HASH_BITS)) << 16 | (place & 0xffff);
}

/* How many bytes from "p" on are those from "q" on, up to "end". */
static inline size_t alike(const uint8_t *p, const uint8_t *q, const uint8_t *end)
{
    const uint8_t *start = p;
    for (; p + 8 <= end; p += 8, q += 8) {
        uint64_t differ = load64(p) ^ load64(q);
        if (differ != 0)
            return (size_t)(p - start) + (size_t)(__builtin_ctzll(differ) >> 3);
    }
    while (p < end && *p == *q)
        p++, q++;
    return (size_t)(p - start);
}

/* Finds the repeats of the block, writes them to g->repeats and gives how
 * many. What follows the last one is literals. */
static size_t find_repeats(struct haskoin_indexer_gzip *g)
{
    const uint8_t *window = g->window, *p = window + g->before;
    const uint8_t *end = p + g->taken, *written = p;
    size_t found = 0;
    if (g->taken < 8)
        return 0;
    const uint8_t *last = end - 8;
    uint32_t misses = 1 << PATIENCE;
    while (p <= last) {
        uint64_t word = load64(p);
        uint64_t hash = hash_of(word);
        uint32_t entry = entry_of(hash, g->base + (uint32_t)(p - window));
        uint32_t *seen = &g->places[hash >> (64 - HASH_BITS)];
        uint32_t differ = entry ^ *seen, distance = (uint16_t)(entry - *seen);
        *seen = entry;
        /* Not that hash, too far, or other bytes. No place of the body
         * within REACH is before the window: that question is a guard. */
        if (differ >> 16 != 0 || distance - 1 >= REACH ||
            distance > (uint32_t)(p - window) ||
            ((word ^ load64(p - distance)) << (64 - 8 * SHORTEST)) != 0) {
            p += misses++ >> PATIENCE;
            continue;
        }
        const uint8_t *q = p - distance;
        const uint8_t *stop = p + SHORTEST + alike(p + SHORTEST, q + SHORTEST, end);
        while (p > written && q > window && p[-1] == q[-1])
            p--, q--;
        uint32_t literals = (uint32_t)(p - written);
        /* A long repeat is several, and none shorter than deflate's 3 */
        for (size_t left = (size_t)(stop - p); left > 0;) {
            size_t length = left <= LONGEST ? left : left < LONGEST + 3 ? LONGEST - 3 : LONGEST;
            g->repeats[found++] = (struct repeat){literals, (uint16_t)length, (uint16_t)(distance - 1)};
            literals = 0;
            left -= length;
        }
        p = written = stop;
        misses = 1 << PATIENCE;
        if (p <= last) {
            uint64_t before = hash_of(load64(p - 2));
            g->places[before >> (64 - HASH_BITS)] = entry_of(before, g->base + (uint32_t)(p - 2 - window));
        }
    }
    return found;
}

/* ---- The codes ---- */

/* Gives each symbol that occurs the length of its code, "longest" bits at
 * most, by Huffman's algorithm on the symbols sorted by how often they
 * occur; 0 to the others. Two symbols at least must occur. */
static void code_lengths(const uint32_t *often, int symbols, int longest,
                         uint8_t *length)
{
    uint32_t sorted[LITERALS], weight[LITERALS], parent[LITERALS];
    int n = 0;
    memset(length, 0, (size_t)symbols);
    for (int s = 0; s < symbols; s++) {
        if (often[s] == 0)
            continue;
        uint32_t entry = often[s] << 9 | (uint32_t)s;
        int i = n++;
        for (; i > 0 && sorted[i - 1] > entry; i--)
            sorted[i] = sorted[i - 1];
        sorted[i] = entry;
    }
    /* Joins the two lightest, n - 1 times: the lightest are at the head of
     * the leaves or at the head of the nodes made before. */
    uint32_t leaf_parent[LITERALS];
    int leaf = 0, node = 0;
    for (int made = 0; made < n - 1; made++) {
        weight[made] = 0;
        for (int side = 0; side < 2; side++) {
            if (leaf < n && (node >= made || sorted[leaf] >> 9 <= weight[node])) {
                weight[made] += sorted[leaf] >> 9;
                leaf_parent[leaf++] = (uint32_t)made;
            } else {
                weight[made] += weight[node];
                parent[node++] = (uint32_t)made;
            }
        }
    }
    /* How many codes there are of each length: too long ones are cut */
    uint32_t depth[LITERALS], count[LONGEST_CODE + 2] = {0};
    depth[n - 2] = 0;
    for (int i = n - 3; i >= 0; i--)
        depth[i] = depth[parent[i]] + 1;
    for (int i = 0; i < n; i++) {
        uint32_t bits = depth[leaf_parent[i]] + 1;
        count[bits < (uint32_t)longest ? bits : (uint32_t)longest]++;
    }
    /* The cut codes take more than all the codes there are: each step
     * lengthens the code nearest to "longest" and pairs it with a cut one */
    uint32_t used = 0;
    for (int bits = 1; bits <= longest; bits++)
        used += count[bits] << (longest - bits);
    for (; used > 1u << longest; used--) {
        int bits = longest - 1;
        while (count[bits] == 0)
            bits--;
        count[bits]--;
        count[bits + 1] += 2;
        count[longest]--;
    }
    for (int bits = longest, i = 0; bits > 0; bits--)
        for (uint32_t k = count[bits]; k > 0; k--)
            length[sorted[i++] & 511] = (uint8_t)bits;
}

/* The bits of each code from the lengths, as deflate orders them. */
static void code_bits(struct code *code, int symbols)
{
    uint32_t count[16] = {0}, next[16] = {0};
    for (int s = 0; s < symbols; s++)
        count[code->length[s]]++;
    count[0] = 0;
    for (int bits = 1; bits < 16; bits++)
        next[bits] = (next[bits - 1] + count[bits - 1]) << 1;
    for (int s = 0; s < symbols; s++) {
        uint32_t c = next[code->length[s]]++, reversed = 0;
        for (int i = 0; i < code->length[s]; i++, c >>= 1)
            reversed = reversed << 1 | (c & 1);
        code->bits[s] = (uint16_t)reversed;
    }
}

static void make_code(uint32_t *often, int symbols, int longest, struct code *code)
{
    int used = 0;
    for (int s = 0; s < symbols; s++)
        used += often[s] != 0;
    /* A code of one symbol is not complete, and some decoders refuse it */
    for (int s = 0; used < 2; s++)
        if (often[s] == 0)
            often[s] = 1, used++;
    code_lengths(often, symbols, longest, code->length);
    code_bits(code, symbols);
}

/* ---- The lengths and the distances of repeats as symbols ---- */

/* A symbol, and the bits after it that say which of its values. */
struct part {
    unsigned symbol, more, more_count;
};

static inline unsigned log2_of(uint32_t x)
{
    return 31 - (unsigned)__builtin_clz(x);
}

static inline struct part length_part(unsigned length)
{
    unsigned from3 = length - 3;
    if (length == LONGEST)
        return (struct part){285, 0, 0};
    if (from3 < 8)
        return (struct part){257 + from3, 0, 0};
    unsigned more = log2_of(from3) - 2;
    return (struct part){257 + 4 * more + (from3 >> more), from3 & ((1u << more) - 1), more};
}

/* Of the distance less 1, as struct repeat has it. */
static inline struct part distance_part(unsigned from1)
{
    if (from1 < 4)
        return (struct part){from1, 0, 0};
    unsigned more = log2_of(from1) - 1;
    return (struct part){2 * more + (from1 >> more), from1 & ((1u << more) - 1), more};
}

/* ---- The writer of bits ---- */

struct writer {
    uint8_t *out;
    uint64_t bits;
    unsigned count;
};

static inline void put(struct writer *w, uint64_t bits, unsigned count)
{
    w->bits |= bits << w->count;
    w->count += count;
}

/* Writes the whole bytes: 7 bits at most stay. */
static inline void flush(struct writer *w)
{
    store64(w->out, w->bits);
    w->out += w->count >> 3;
    w->bits >>= w->count & 56;
    w->count &= 7;
}

/* ---- A block ---- */

/* The lengths of both codes as deflate writes them: a symbol for each
 * length, and symbols for runs of them. */
struct lengths {
    uint8_t symbol[LITERALS + DISTANCES], more[LITERALS + DISTANCES];
    int count, literals, distances, orders;
    struct code code;
};

/* The bits after the symbols 16, 17 and 18, the runs. */
static inline unsigned run_bits(unsigned symbol)
{
    return symbol < 16 ? 0 : symbol == 16 ? 2 : symbol == 17 ? 3 : 7;
}

static const uint8_t length_order[19] = {16, 17, 18, 0, 8, 7, 9, 6, 10, 5,
                                         11, 4, 12, 3, 13, 2, 14, 1, 15};

/* Prepares the description of the codes, and gives its size in bits. */
static uint32_t describe(const struct code *literal, const struct code *distance,
                         struct lengths *l)
{
    uint8_t all[LITERALS + DISTANCES];
    uint32_t often[19] = {0};
    for (l->literals = LITERALS; literal->length[l->literals - 1] == 0;)
        l->literals--;
    for (l->distances = DISTANCES; distance->length[l->distances - 1] == 0;)
        l->distances--;
    memcpy(all, literal->length, (size_t)l->literals);
    memcpy(all + l->literals, distance->length, (size_t)l->distances);
    int n = l->literals + l->distances;
    l->count = 0;
    for (int i = 0, run; i < n; i += run) {
        uint8_t value = all[i], symbol = value, more = 0;
        int most = value == 0 ? 138 : 6;
        for (run = 1; i + run < n && run < most && all[i + run] == value;)
            run++;
        if (value == 0 && run >= 11)
            symbol = 18, more = (uint8_t)(run - 11);
        else if (value == 0 && run >= 3)
            symbol = 17, more = (uint8_t)(run - 3);
        else if (i > 0 && all[i - 1] == value && run >= 3)
            symbol = 16, more = (uint8_t)(run - 3);
        else
            run = 1;
        l->symbol[l->count] = symbol;
        l->more[l->count++] = more;
        often[symbol]++;
    }
    make_code(often, 19, 7, &l->code);
    for (l->orders = 19; l->code.length[length_order[l->orders - 1]] == 0;)
        l->orders--;
    uint32_t bits = 14 + 3 * (uint32_t)l->orders;
    for (unsigned s = 0; s < 19; s++)
        bits += often[s] * (l->code.length[s] + run_bits(s));
    return bits;
}

static void write_description(struct writer *w, const struct lengths *l)
{
    put(w, (uint64_t)(l->literals - 257), 5);
    put(w, (uint64_t)(l->distances - 1), 5);
    put(w, (uint64_t)(l->orders - 4), 4);
    flush(w);
    for (int i = 0; i < l->orders; i++) {
        put(w, l->code.length[length_order[i]], 3);
        flush(w);
    }
    for (int i = 0; i < l->count; i++) {
        put(w, l->code.bits[l->symbol[i]], l->code.length[l->symbol[i]]);
        put(w, l->more[i], run_bits(l->symbol[i]));
        flush(w);
    }
}

/* Counts the literals of a run: in four tables, since the count of a byte
 * that comes twice in a row would wait for the one before. */
static inline void count_literals(uint32_t often[4][256], const uint8_t *p, size_t n)
{
    for (; n >= 4; p += 4, n -= 4) {
        often[0][p[0]]++;
        often[1][p[1]]++;
        often[2][p[2]]++;
        often[3][p[3]]++;
    }
    for (; n > 0; p++, n--)
        often[0][*p]++;
}

static inline void write_literals(struct writer *w, const uint32_t *entry,
                                  const uint8_t *p, size_t n)
{
    struct writer v = *w;
#define LITERAL(b) put(&v, entry[b] & 0xffff, entry[b] >> 16)
    for (; n >= 4; p += 4, n -= 4) {
        LITERAL(p[0]);
        LITERAL(p[1]);
        LITERAL(p[2]);
        LITERAL(p[3]);
        flush(&v);
    }
    for (; n > 0; p++, n--)
        LITERAL(*p);
#undef LITERAL
    flush(&v);
    *w = v;
}

/* Writes the block as it is. */
static void write_stored(struct writer *w, const uint8_t *bytes, uint32_t size, int last)
{
    put(w, last != 0, 3);
    w->count = (w->count + 7) & ~7u;
    flush(w);
    put(w, size | (uint64_t)(~size & 0xffff) << 16, 32);
    flush(w);
    memcpy(w->out, bytes, size);
    w->out += size;
}

/* Writes the block with codes of its own, or as it is if that is shorter. */
static void write_block(struct haskoin_indexer_gzip *g, struct writer *w, int last)
{
    const uint8_t *bytes = g->window + g->before, *p = bytes;
    size_t found = find_repeats(g);
    uint32_t in4[4][256] = {{0}}, literals[LITERALS] = {0}, distances[DISTANCES] = {0};
    uint32_t bits = 3;
    for (size_t i = 0; i < found; i++) {
        struct repeat r = g->repeats[i];
        struct part length = length_part(r.length), distance = distance_part(r.distance);
        count_literals(in4, p, r.literals);
        literals[length.symbol]++;
        distances[distance.symbol]++;
        bits += length.more_count + distance.more_count;
        p += r.literals + r.length;
    }
    count_literals(in4, p, (size_t)(bytes + g->taken - p));
    for (int b = 0; b < 256; b++)
        literals[b] = in4[0][b] + in4[1][b] + in4[2][b] + in4[3][b];
    literals[END_OF_BLOCK] = 1;

    struct code literal, distance;
    struct lengths lengths;
    make_code(literals, LITERALS, LONGEST_CODE, &literal);
    make_code(distances, DISTANCES, LONGEST_CODE, &distance);
    bits += describe(&literal, &distance, &lengths);
    for (int s = 0; s < LITERALS; s++)
        bits += literals[s] * literal.length[s];
    for (int s = 0; s < DISTANCES; s++)
        bits += distances[s] * distance.length[s];
    if (bits >= 8 * (g->taken + 5)) {
        write_stored(w, bytes, g->taken, last);
        return;
    }

    put(w, 2 << 1 | (last != 0), 3);
    write_description(w, &lengths);
    uint32_t entry[256];
    for (int b = 0; b < 256; b++)
        entry[b] = literal.bits[b] | (uint32_t)literal.length[b] << 16;
    p = bytes;
    for (size_t i = 0; i < found; i++) {
        struct repeat r = g->repeats[i];
        struct part l = length_part(r.length), d = distance_part(r.distance);
        write_literals(w, entry, p, r.literals);
        put(w, literal.bits[l.symbol], literal.length[l.symbol]);
        put(w, l.more, l.more_count);
        put(w, distance.bits[d.symbol], distance.length[d.symbol]);
        put(w, d.more, d.more_count);
        flush(w);
        p += r.literals + r.length;
    }
    write_literals(w, entry, p, (size_t)(bytes + g->taken - p));
    put(w, literal.bits[END_OF_BLOCK], literal.length[END_OF_BLOCK]);
    flush(w);
}

/* ---- A body ---- */

size_t haskoin_indexer_gzip_size(void)
{
    return sizeof(struct haskoin_indexer_gzip);
}

void haskoin_indexer_gzip_init(struct haskoin_indexer_gzip *g)
{
    make_crc_table(g->crc_table);
    /* The search reads up to 7 bytes past what was taken */
    memset(g->window, 0, sizeof g->window);
    haskoin_indexer_gzip_start(g);
}

void haskoin_indexer_gzip_start(struct haskoin_indexer_gzip *g)
{
    /* Without the places of the body before: the bytes made must not
     * depend on it */
    memset(g->places, 0, sizeof g->places);
    g->base = g->before = g->taken = 0;
    g->crc = g->size = 0;
    g->started = 0;
    g->bits = 0;
    g->bit_count = 0;
}

size_t haskoin_indexer_gzip_take(struct haskoin_indexer_gzip *g,
                                 const uint8_t *bytes, size_t size)
{
    size_t room = BLOCK - g->taken;
    if (size > room)
        size = room;
    if (size > 0)
        memcpy(g->window + g->before + g->taken, bytes, size);
    g->taken += (uint32_t)size;
    return size;
}

/* Keeps the last REACH bytes of the window for the repeats of the next
 * block. */
static void slide(struct haskoin_indexer_gzip *g)
{
    uint32_t filled = g->before + g->taken;
    uint32_t kept = filled < REACH ? filled : REACH;
    memmove(g->window, g->window + filled - kept, kept);
    g->base += filled - kept;
    g->before = kept;
    g->taken = 0;
}

size_t haskoin_indexer_gzip_block(struct haskoin_indexer_gzip *g, int last,
                                  uint8_t *out)
{
    /* The id of gzip, deflate, no name, no time, the fastest level, Unix */
    static const uint8_t head[10] = {0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 4, 3};
    struct writer w = {out, g->bits, g->bit_count};
    if (!g->started) {
        memcpy(w.out, head, sizeof head);
        w.out += sizeof head;
        g->started = 1;
    }
    g->crc = haskoin_indexer_gzip_crc(g, 0, g->crc, g->window + g->before, g->taken);
    g->size += g->taken;
    write_block(g, &w, last);
    slide(g);
    if (last) {
        w.count = (w.count + 7) & ~7u;
        flush(&w);
        put(&w, g->crc, 32);
        flush(&w);
        put(&w, g->size, 32);
        flush(&w);
    }
    g->bits = w.bits;
    g->bit_count = w.count;
    return (size_t)(w.out - out);
}
