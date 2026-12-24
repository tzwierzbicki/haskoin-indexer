/*
 * How the bytes of a block and of its undo data are read: the part of the
 * scanner (haskoin_indexer_scan.c) that the writer of the JSON of
 * transactions (haskoin_indexer_json.c) uses too. A private header: only
 * the C files of this folder include it.
 *
 * Why: both read transactions, spent outputs and the kinds of script. Two
 * parsers could come to two rules, and an answer would then differ from
 * the index that it is an answer of. The functions are inline: the scan
 * of the first build calls them for each field of the chain.
 *
 * Nothing is read through a pointer that take() did not check, and
 * take() never moves a cursor past the end of its bytes. After a refusal
 * nothing is read, and a function that reads gives 0.
 */

#ifndef HASKOIN_INDEXER_PARSE_H
#define HASKOIN_INDEXER_PARSE_H

#include <stddef.h>
#include <stdint.h>
#include <string.h>

#include "haskoin_indexer_scan.h"

#define HASH HASKOIN_INDEXER_SCAN_HASH

/* The largest size that Bitcoin Core reads as a compact size: MAX_SIZE. */
#define MAX_COMPACT_SIZE 0x02000000u

/* ---- The cursor ---- */

/* Why a block is refused, and where. The cursors of a block share one. */
struct refusal {
    /* the first refusal, or HASKOIN_INDEXER_SCAN_OK */
    uint32_t status;
    /* the offset of what is wrong, in the bytes of the cursor that
     * refused */
    uint32_t at;
};

/* Where a scan is in the bytes of a block, or of its undo data. */
struct cursor {
    /* the next byte to read */
    const uint8_t *at;
    /* the end of the bytes: one past the last */
    const uint8_t *end;
    /* the first byte, which the place of a refusal is counted from */
    const uint8_t *start;
    /* the status of a read past the end */
    uint32_t cut;
    /* the status of a number that is not well written */
    uint32_t bad_number;
    /* Once its status is set, nothing more is read. */
    struct refusal *refusal;
};

static inline int ok(const struct cursor *c)
{
    return c->refusal->status == HASKOIN_INDEXER_SCAN_OK;
}

/* A count of bytes between two places of one block or of one undo
 * record, which has fewer than 2^32 bytes. */
static inline uint32_t distance(const uint8_t *from, const uint8_t *to)
{
    return (uint32_t)(to - from);
}

/* Refuses the block for what is at "at". Only the first refusal counts. */
static inline void refuse(struct cursor *c, uint32_t status, const uint8_t *at)
{
    if (ok(c)) {
        c->refusal->status = status;
        c->refusal->at = distance(c->start, at);
    }
}

/* Steps over "count" bytes and gives their place, or refuses the block and
 * gives NULL when the cursor has fewer bytes left. */
static inline const uint8_t *take(struct cursor *c, uint64_t count)
{
    if (!ok(c))
        return NULL;
    if (count > (uint64_t)(c->end - c->at)) {
        refuse(c, c->cut, c->at);
        return NULL;
    }
    const uint8_t *bytes = c->at;
    c->at += count;
    return bytes;
}

/* A little-endian number of "width" bytes, 8 at most, read byte by byte:
 * right for any byte order and any alignment. Compilers make one load of
 * it where the processor allows. */
static inline uint64_t little_endian(const uint8_t *bytes, unsigned width)
{
    uint64_t number = 0;
    for (unsigned i = 0; i < width; i++)
        number |= (uint64_t)bytes[i] << (8 * i);
    return number;
}

/* The next "width" bytes as a little-endian number, or 0 after a refusal. */
static inline uint64_t read_number(struct cursor *c, unsigned width)
{
    const uint8_t *bytes = take(c, width);
    return bytes ? little_endian(bytes, width) : 0;
}

/*
 * A compact size, as ReadCompactSize of Bitcoin Core reads it: one byte
 * below 253, else a byte that says how many bytes follow, 2, 4 or 8.
 * Refused when it is not in its shortest form or is above MAX_SIZE. The
 * answer is then 0, as after any refusal, so it never counts a loop.
 */
static inline uint32_t read_compact_size(struct cursor *c)
{
    const uint8_t *start = c->at;
    uint64_t first = read_number(c, 1);
    uint64_t size, least;
    switch (first) {
    case 0xfd:
        size = read_number(c, 2);
        least = 0xfd;
        break;
    case 0xfe:
        size = read_number(c, 4);
        least = 0x10000;
        break;
    case 0xff:
        size = read_number(c, 8);
        least = 0x100000000;
        break;
    default:
        return (uint32_t)first;
    }
    if (size < least || size > MAX_COMPACT_SIZE)
        refuse(c, c->bad_number, start);
    return ok(c) ? (uint32_t)size : 0;
}

/* Steps over bytes that start with their count, a script or an item of
 * a witness, and gives their place and their count. */
static inline const uint8_t *take_sized(struct cursor *c, uint32_t *size)
{
    *size = read_compact_size(c);
    return take(c, *size);
}

/* ---- The kinds of script ---- */

/* Whether a script has an address on a network with these kinds: the
 * header says which scripts have one. The first byte tells the kinds
 * apart. */
static inline int has_address(const uint8_t *script, size_t size, uint32_t kinds)
{
    if (size < 4)
        return 0;
    switch (script[0]) {
    case 0x76: /* OP_DUP OP_HASH160, 20 bytes, OP_EQUALVERIFY OP_CHECKSIG */
        return size == 25 && script[1] == 0xa9 && script[2] == 20 &&
               script[23] == 0x88 && script[24] == 0xac;
    case 0xa9: /* OP_HASH160, 20 bytes, OP_EQUAL */
        return size == 23 && script[1] == 20 && script[22] == 0x87;
    case 0xaa: /* OP_HASH256, 32 bytes, OP_EQUAL */
        return (kinds & HASKOIN_INDEXER_SCAN_SCRIPT32) && size == 35 &&
               script[1] == 32 && script[34] == 0x87;
    case 0x00: /* OP_0, 20 or 32 bytes */
        return (kinds & HASKOIN_INDEXER_SCAN_WITNESS) &&
               ((size == 22 && script[1] == 20) ||
                (size == 34 && script[1] == 32));
    default: /* OP_1 to OP_16, 2 to 40 bytes */
        return (kinds & HASKOIN_INDEXER_SCAN_WITNESS) && script[0] >= 0x51 &&
               script[0] <= 0x60 && size <= 42 && script[1] == size - 2;
    }
}

/* The byte that starts the token prefix of a script field. */
#define TOKEN_PREFIX 0xef

/* ---- The undo data ---- */

/*
 * A number in the VARINT of Bitcoin Core, as ReadVarInt reads it into a
 * field whose largest number is "most": base 128, the most significant
 * byte first, each byte but the last with its high bit set, and one added
 * after each byte but the last. Refused when it does not fit in the
 * field. The answer is then 0, as after any refusal.
 */
static inline uint64_t read_varint(struct cursor *c, uint64_t most)
{
    const uint8_t *start = c->at;
    uint64_t number = 0;
    for (;;) {
        const uint8_t *byte = take(c, 1);
        if (byte == NULL)
            return 0;
        if (number > most >> 7)
            break;
        number = number << 7 | (*byte & 0x7f);
        if (!(*byte & 0x80))
            return number;
        if (number == most)
            break;
        number++;
    }
    refuse(c, c->bad_number, start);
    return 0;
}

/* The amount in satoshis from its compressed form: DecompressAmount of
 * Bitcoin Core, with its arithmetic of 64 bits, which wraps. */
static inline uint64_t decompress_amount(uint64_t compressed)
{
    if (compressed == 0)
        return 0;
    compressed--;
    /* The count of zeros at the end of the amount, 9 at most, then the
     * digits before them */
    unsigned zeros = (unsigned)(compressed % 10);
    compressed /= 10;
    uint64_t amount;
    if (zeros < 9) {
        uint64_t last = compressed % 9 + 1;
        amount = compressed / 9 * 10 + last;
    } else {
        amount = compressed + 1;
    }
    for (; zeros > 0; zeros--)
        amount *= 10;
    return amount;
}

/* The bytes of a script that the undo data keeps in a short form, built
 * again: 35 at most, a public key of 33 bytes between its push and
 * OP_CHECKSIG. */
#define BUILT_SCRIPT 35

/* The forms of a script in the undo data, as ScriptCompression of Bitcoin
 * Core numbers them. */
enum script_form {
    /* the 20 bytes of a key hash */
    FORM_KEY_HASH = 0,
    /* the 20 bytes of a script hash */
    FORM_SCRIPT_HASH = 1,
    /* 2 and 3: the 32 bytes of the x of a public key of 33 bytes, whose
     * first byte is the form */
    FORM_PUBLIC_KEY = 2,
    /* 4 and 5: the same, of a public key of 65 bytes, whose y takes a
     * square root on the curve */
    FORM_LONG_PUBLIC_KEY = 4,
    /* this and above: the size of the script plus 6, and the script
     * follows as it is */
    FORM_WHOLE = 6,
};

/* An output that an input spends, from the undo data. */
struct spent_output {
    /* the height of the block that made it, 0 when the undo data does not
     * have it */
    uint32_t height;
    /* enum script_form, or the size of the script plus FORM_WHOLE */
    uint32_t form;
    uint64_t amount;
    /* The script: in the undo data, or in "built". NULL for a public key
     * of 65 bytes, and after a refusal. */
    const uint8_t *script;
    size_t size;
    uint8_t built[BUILT_SCRIPT];
};

/* The script of a spent output of one of the short forms, from the bytes
 * that the undo data keeps of it. */
static inline void build_script(struct spent_output *out, const uint8_t *bytes)
{
    uint8_t *script = out->built;
    out->script = script;
    switch (out->form) {
    case FORM_KEY_HASH:
        script[0] = 0x76;
        script[1] = 0xa9;
        script[2] = 20;
        memcpy(script + 3, bytes, 20);
        script[23] = 0x88;
        script[24] = 0xac;
        out->size = 25;
        break;
    case FORM_SCRIPT_HASH:
        script[0] = 0xa9;
        script[1] = 20;
        memcpy(script + 2, bytes, 20);
        script[22] = 0x87;
        out->size = 23;
        break;
    default:
        script[0] = 33;
        script[1] = (uint8_t)out->form;
        memcpy(script + 2, bytes, 32);
        script[34] = 0xac;
        out->size = 35;
    }
}

/*
 * Reads a spent output: TxInUndoFormatter of Bitcoin Core. It is its
 * height times 2, plus 1 for an output of a coinbase, as a VARINT. Then a
 * VARINT that means nothing, when the height is not 0. Then its amount,
 * compressed, as a VARINT, and its script, as ScriptCompression wrote it:
 * a VARINT that is its form, then its bytes. After a refusal, the fields
 * are of no use.
 */
static inline void read_spent(struct cursor *c, struct spent_output *out)
{
    out->height = (uint32_t)read_varint(c, UINT32_MAX) >> 1;
    if (out->height > 0)
        read_varint(c, UINT32_MAX);
    out->amount = decompress_amount(read_varint(c, UINT64_MAX));
    out->form = (uint32_t)read_varint(c, UINT32_MAX);
    out->script = NULL;
    out->size = 0;
    if (out->form >= FORM_WHOLE) {
        out->size = out->form - FORM_WHOLE;
        out->script = take(c, out->size);
        return;
    }
    const uint8_t *bytes = take(c, out->form < FORM_PUBLIC_KEY ? 20 : 32);
    if (bytes != NULL && out->form < FORM_LONG_PUBLIC_KEY)
        build_script(out, bytes);
}

/* ---- A transaction ---- */

/* Where the parts of a transaction are in its bytes. */
struct tx_parts {
    /* its version */
    const uint8_t *start;
    /* the count of its inputs, then the inputs */
    const uint8_t *inputs;
    /* the count of its outputs, then the outputs */
    const uint8_t *outputs;
    /* one past its last output */
    const uint8_t *outputs_end;
    /* the witness of its first input, or NULL for a transaction without
     * the marker of BIP 144 */
    const uint8_t *witness;
    const uint8_t *lock_time;
    /* one past the lock time */
    const uint8_t *end;
    uint32_t input_count;
    uint32_t output_count;
};

/* Walks the transaction at the cursor, with the rules and the refusals of
 * the scan, finds its parts, and adds the amounts of its outputs to
 * "amount". Returns 1, or 0 after a refusal. In haskoin_indexer_scan.c. */
int haskoin_indexer_scan_parts(struct cursor *c, struct tx_parts *parts,
                               uint64_t *amount);

/* The size of a transaction without its marker, its flags and its
 * witness. */
static inline uint32_t parts_base_size(const struct tx_parts *parts)
{
    return 4 + distance(parts->inputs, parts->outputs_end) + 4;
}

#endif
