/*
 * The coder of the records of bucket files.
 * haskoin_indexer_chunk.h has the layout and says why.
 *
 * The coder and the decoder of each kind are one function for a record,
 * and one loop for all the kinds, which the compiler makes three times:
 * the kind is a constant in each. A function for a record reads and writes
 * past the end of what it needs, by whole words, so the loop gives it
 * room: SLACK bytes after the last record of a chunk that is written, and
 * a copy of the last bytes of a chunk that is read.
 */

#include <string.h>

#include "haskoin_indexer_chunk.h"
#include "haskoin_indexer_crc32c.h"
#include "haskoin_indexer_scan.h"

#define HEADER 13
#define CHECKSUM 4
/* Where the kind is in the byte of the width */
#define KIND_SHIFT 4

/* The most bytes of a record of each kind in a chunk, when every number
 * is large, in the order of the fields */
#define MOST_SPEND (4 + 8 + 5 + 6 + 3)
#define MOST_FUNDING (1 + 4 + 8 + 6 + 6 + 2 + 7)
#define MOST_HISTORY (4 + 8 + 6)
#define MOST MOST_FUNDING
/* The bytes that a write can go past the end of a record */
#define SLACK 8

/* A number of 2 bytes, or of 1, that says that the whole one follows */
#define WHOLE2 0xffffu
#define WHOLE1 0xffu

/* The high bits of an amount that are its mark, and the value of the 5
 * bits of a funding record that says that the mark follows. */
#define MARK_SHIFT 51
#define WHOLE_MARK 31u

_Static_assert(HASKOIN_INDEXER_SCAN_INDEX_SHIFT == MARK_SHIFT,
               "the mark of an amount starts with the index of the output");

#define SPEND_SIZE sizeof(struct haskoin_indexer_scan_spend)
#define FUNDING_SIZE sizeof(struct haskoin_indexer_scan_funding)
#define HISTORY_SIZE sizeof(struct haskoin_indexer_scan_history)

_Static_assert(SPEND_SIZE == 22 && FUNDING_SIZE == 28 && HISTORY_SIZE == 16,
               "the sizes of the records of the scanner");

/* ---- Numbers ---- */

/* The records have their numbers most significant byte first, and the
 * chunks least significant byte first. */

static inline uint32_t big2(const uint8_t *p)
{
    return (uint32_t)p[0] << 8 | p[1];
}

static inline uint32_t big4(const uint8_t *p)
{
    return (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 |
           p[3];
}

static inline uint64_t big8(const uint8_t *p)
{
    return (uint64_t)big4(p) << 32 | big4(p + 4);
}

static inline void put_big2(uint8_t *p, uint32_t x)
{
    p[0] = (uint8_t)(x >> 8);
    p[1] = (uint8_t)x;
}

static inline void put_big4(uint8_t *p, uint32_t x)
{
    p[0] = (uint8_t)(x >> 24);
    p[1] = (uint8_t)(x >> 16);
    p[2] = (uint8_t)(x >> 8);
    p[3] = (uint8_t)x;
}

static inline void put_big8(uint8_t *p, uint64_t x)
{
    put_big4(p, (uint32_t)(x >> 32));
    put_big4(p + 4, (uint32_t)x);
}

static inline uint32_t little2(const uint8_t *p)
{
    return (uint32_t)p[1] << 8 | p[0];
}

static inline uint32_t little4(const uint8_t *p)
{
    return (uint32_t)p[3] << 24 | (uint32_t)p[2] << 16 | (uint32_t)p[1] << 8 |
           p[0];
}

static inline uint64_t little8(const uint8_t *p)
{
    return (uint64_t)little4(p + 4) << 32 | little4(p);
}

static inline void put_little2(uint8_t *p, uint32_t x)
{
    p[0] = (uint8_t)x;
    p[1] = (uint8_t)(x >> 8);
}

static inline void put_little4(uint8_t *p, uint32_t x)
{
    p[0] = (uint8_t)x;
    p[1] = (uint8_t)(x >> 8);
    p[2] = (uint8_t)(x >> 16);
    p[3] = (uint8_t)(x >> 24);
}

static inline void put_little8(uint8_t *p, uint64_t x)
{
    put_little4(p, (uint32_t)x);
    put_little4(p + 4, (uint32_t)(x >> 32));
}

/* The bytes that a number below 2^56 takes, 0 for 0: a sum, and not a
 * loop whose end the processor would guess */
static inline unsigned bytes_of(uint64_t x)
{
    unsigned bytes = 0;
    for (unsigned i = 0; i < 7; i++)
        bytes += x >> 8 * i != 0;
    return bytes;
}

/* ---- One record ---- */

/* What the records of a chunk share, with the transaction of the record
 * before the one at hand. */
struct chunk {
    uint32_t smallest;
    unsigned width;
    uint32_t tx;
};

/* Each of these writes a field at "out" and returns the end of it, or
 * reads one at "*in" and moves past it. */

static inline uint8_t *put_first(uint8_t *out, const struct chunk *c,
                                 const uint8_t *record)
{
    put_little4(out, big4(record) - c->smallest);
    return out + c->width;
}

static inline void get_first(const uint8_t **in, const struct chunk *c,
                             uint8_t *record)
{
    uint32_t kept = UINT32_MAX >> (32 - 8 * c->width);
    put_big4(record, c->smallest + (little4(*in) & kept));
    *in += c->width;
}

/* A number of 4 bytes after the mark that says so */
static inline uint8_t *put_whole(uint8_t *out, uint32_t x)
{
    put_little2(out, WHOLE2);
    put_little4(out + 2, x);
    return out + 6;
}

static inline uint8_t *put_position(uint8_t *out, uint32_t position)
{
    if (position >= WHOLE2)
        return put_whole(out, position);
    put_little2(out, position);
    return out + 2;
}

static inline void get_position(const uint8_t **in, uint8_t *record)
{
    uint32_t position = little2(*in);
    *in += 2;
    if (position == WHOLE2) {
        position = little4(*in);
        *in += 4;
    }
    put_big4(record, position);
}

static inline uint8_t *put_tx(uint8_t *out, struct chunk *c,
                              const uint8_t *record)
{
    uint32_t tx = big4(record);
    /* A number below the one before gives a large difference */
    uint32_t more = tx - c->tx;
    c->tx = tx;
    if (more >= WHOLE2)
        return put_whole(out, tx);
    put_little2(out, more);
    return out + 2;
}

static inline void get_tx(const uint8_t **in, struct chunk *c, uint8_t *record)
{
    uint32_t more = little2(*in);
    *in += 2;
    if (more == WHOLE2) {
        c->tx = little4(*in);
        *in += 4;
    } else {
        c->tx += more;
    }
    put_big4(record, c->tx);
}

static inline uint8_t *put_spend(uint8_t *out, struct chunk *c,
                                 const uint8_t *record)
{
    uint32_t output = big4(record + 12), input = big2(record + 20);
    out = put_first(out, c, record);
    memcpy(out, record + 4, 8);
    out += 8;
    *out++ = (uint8_t)(output < WHOLE1 ? output : WHOLE1);
    if (output >= WHOLE1) {
        put_little4(out, output);
        out += 4;
    }
    out = put_tx(out, c, record + 16);
    *out++ = (uint8_t)(input < WHOLE1 ? input : WHOLE1);
    if (input >= WHOLE1) {
        put_little2(out, input);
        out += 2;
    }
    return out;
}

static inline const uint8_t *get_spend(const uint8_t *in, struct chunk *c,
                                       uint8_t *record)
{
    get_first(&in, c, record);
    memcpy(record + 4, in, 8);
    in += 8;
    uint32_t output = *in++;
    if (output == WHOLE1) {
        output = little4(in);
        in += 4;
    }
    put_big4(record + 12, output);
    get_tx(&in, c, record + 16);
    uint32_t input = *in++;
    if (input == WHOLE1) {
        input = little2(in);
        in += 2;
    }
    put_big2(record + 20, input);
    return in;
}

static inline uint8_t *put_funding(uint8_t *out, struct chunk *c,
                                   const uint8_t *record)
{
    uint64_t marked = big8(record + 20);
    uint64_t amount = marked & (((uint64_t)1 << MARK_SHIFT) - 1);
    uint32_t mark = (uint32_t)(marked >> MARK_SHIFT);
    unsigned length = bytes_of(amount);
    *out++ = (uint8_t)(length | (mark < WHOLE_MARK ? mark : WHOLE_MARK) << 3);
    out = put_first(out, c, record);
    memcpy(out, record + 4, 8);
    out = put_tx(out + 8, c, record + 12);
    out = put_position(out, big4(record + 16));
    if (mark >= WHOLE_MARK) {
        put_little2(out, mark);
        out += 2;
    }
    put_little8(out, amount);
    return out + length;
}

static inline const uint8_t *get_funding(const uint8_t *in, struct chunk *c,
                                         uint8_t *record)
{
    unsigned length = *in & 7;
    uint64_t mark = *in >> 3;
    in++;
    get_first(&in, c, record);
    memcpy(record + 4, in, 8);
    in += 8;
    get_tx(&in, c, record + 12);
    get_position(&in, record + 16);
    if (mark == WHOLE_MARK) {
        mark = little2(in);
        in += 2;
    }
    uint64_t amount = little8(in) & (((uint64_t)1 << 8 * length) - 1);
    put_big8(record + 20, amount | mark << MARK_SHIFT);
    return in + length;
}

static inline uint8_t *put_history(uint8_t *out, struct chunk *c,
                                   const uint8_t *record)
{
    out = put_first(out, c, record);
    memcpy(out, record + 4, 8);
    return put_tx(out + 8, c, record + 12);
}

static inline const uint8_t *get_history(const uint8_t *in, struct chunk *c,
                                         uint8_t *record)
{
    get_first(&in, c, record);
    memcpy(record + 4, in, 8);
    in += 8;
    get_tx(&in, c, record + 12);
    return in;
}

/* ---- A chunk ---- */

/* The bytes of a record of a kind, or 0 for no kind */
static inline size_t record_size(int kind)
{
    switch (kind) {
    case HASKOIN_INDEXER_CHUNK_SPENDS:
        return SPEND_SIZE;
    case HASKOIN_INDEXER_CHUNK_FUNDINGS:
        return FUNDING_SIZE;
    case HASKOIN_INDEXER_CHUNK_HISTORIES:
        return HISTORY_SIZE;
    default:
        return 0;
    }
}

size_t haskoin_indexer_chunk_room(int kind, size_t count)
{
    size_t most = kind == HASKOIN_INDEXER_CHUNK_SPENDS     ? MOST_SPEND
                  : kind == HASKOIN_INDEXER_CHUNK_FUNDINGS ? MOST_FUNDING
                                                           : MOST_HISTORY;
    return HEADER + count * most + CHECKSUM + SLACK;
}

static inline size_t encode(int kind, const uint8_t *records, size_t count,
                            uint8_t *out)
{
    const size_t size = record_size(kind);
    uint32_t smallest = UINT32_MAX, largest = 0;
    for (size_t i = 0; i < count; i++) {
        uint32_t first = big4(records + i * size);
        smallest = first < smallest ? first : smallest;
        largest = first > largest ? first : largest;
    }
    unsigned width = bytes_of(largest - smallest);
    struct chunk c = {smallest, width == 0 ? 1 : width, 0};
    uint8_t *at = out + HEADER;
    for (size_t i = 0; i < count; i++) {
        const uint8_t *record = records + i * size;
        at = kind == HASKOIN_INDEXER_CHUNK_SPENDS     ? put_spend(at, &c, record)
             : kind == HASKOIN_INDEXER_CHUNK_FUNDINGS ? put_funding(at, &c, record)
                                                      : put_history(at, &c, record);
    }
    size_t before = (size_t)(at - out);
    put_little4(out, (uint32_t)(before + CHECKSUM));
    put_little4(out + 4, (uint32_t)count);
    put_little4(out + 8, smallest);
    out[12] = (uint8_t)((unsigned)kind << KIND_SHIFT | c.width);
    put_little4(at, haskoin_indexer_crc32c(out, before));
    return before + CHECKSUM;
}

size_t haskoin_indexer_chunk_encode(int kind, const uint8_t *records,
                                    size_t count, uint8_t *out)
{
    switch (kind) {
    case HASKOIN_INDEXER_CHUNK_SPENDS:
        return encode(HASKOIN_INDEXER_CHUNK_SPENDS, records, count, out);
    case HASKOIN_INDEXER_CHUNK_FUNDINGS:
        return encode(HASKOIN_INDEXER_CHUNK_FUNDINGS, records, count, out);
    default:
        return encode(HASKOIN_INDEXER_CHUNK_HISTORIES, records, count, out);
    }
}

/* Reads "count" records from "in" to before "end", where the first record
 * is the first of a chunk. Returns 1 when they take these bytes, all of
 * them and no more. */
static inline int decode(int kind, const uint8_t *in, const uint8_t *end,
                         struct chunk c, uint8_t *records, size_t count)
{
    const size_t size = record_size(kind);
    uint8_t tail[MOST + SLACK];
    for (size_t i = 0; i < count; i++) {
        size_t left = (size_t)(end - in);
        const uint8_t *from = in;
        /* A record is read past its end, but never past the chunk */
        if (left < sizeof tail) {
            memset(tail, 0, sizeof tail);
            memcpy(tail, in, left);
            from = tail;
        }
        uint8_t *record = records + i * size;
        const uint8_t *after =
            kind == HASKOIN_INDEXER_CHUNK_SPENDS     ? get_spend(from, &c, record)
            : kind == HASKOIN_INDEXER_CHUNK_FUNDINGS ? get_funding(from, &c, record)
                                                     : get_history(from, &c, record);
        size_t taken = (size_t)(after - from);
        if (taken > left)
            return 0;
        in += taken;
    }
    return in == end;
}

int haskoin_indexer_chunk_decode(int kind, const uint8_t *bytes, size_t size,
                                 uint8_t *records, size_t capacity,
                                 size_t *used, size_t *count)
{
    const size_t size_of_one = record_size(kind);
    *used = 0;
    *count = 0;
    if (size_of_one == 0)
        return HASKOIN_INDEXER_CHUNK_DAMAGED;
    while (size - *used >= 4) {
        const uint8_t *chunk = bytes + *used;
        size_t chunk_size = little4(chunk);
        if (chunk_size < HEADER + CHECKSUM)
            return HASKOIN_INDEXER_CHUNK_DAMAGED;
        if (chunk_size > size - *used)
            break;
        const uint8_t *end = chunk + chunk_size - CHECKSUM;
        if (haskoin_indexer_crc32c(chunk, chunk_size - CHECKSUM) != little4(end))
            return HASKOIN_INDEXER_CHUNK_DAMAGED;
        size_t in_chunk = little4(chunk + 4);
        struct chunk c = {little4(chunk + 8), chunk[12] & 0xf, 0};
        if (chunk[12] >> KIND_SHIFT != kind || in_chunk == 0 || c.width < 1 || c.width > 4)
            return HASKOIN_INDEXER_CHUNK_DAMAGED;
        if (in_chunk > capacity - *count)
            break;
        const uint8_t *in = chunk + HEADER;
        uint8_t *to = records + *count * size_of_one;
        int whole = kind == HASKOIN_INDEXER_CHUNK_SPENDS
                        ? decode(HASKOIN_INDEXER_CHUNK_SPENDS, in, end, c, to, in_chunk)
                    : kind == HASKOIN_INDEXER_CHUNK_FUNDINGS
                        ? decode(HASKOIN_INDEXER_CHUNK_FUNDINGS, in, end, c, to, in_chunk)
                        : decode(HASKOIN_INDEXER_CHUNK_HISTORIES, in, end, c, to, in_chunk);
        if (!whole)
            return HASKOIN_INDEXER_CHUNK_DAMAGED;
        *used += chunk_size;
        *count += in_chunk;
    }
    return HASKOIN_INDEXER_CHUNK_OK;
}
