/*
 * The JSON of confirmed transactions. haskoin_indexer_json.h says what it
 * writes, from what, and what it leaves to the encoder in Haskell.
 *
 * A transaction is written in two passes. The first (plan_tx) walks its
 * bytes with the walk of the scanner and its entry of the undo data: it
 * finds where the inputs, the outputs and the witness start, refuses what
 * this writer does not take, sums the fee, which the JSON says before the
 * inputs, and gives the most bytes that the JSON can take. The buffer is
 * compared with that bound once. The second pass (put_tx) then writes
 * with no test of the room: it reads the same bytes again, so it writes
 * what the first one counted. The bound is the sum of a constant for the
 * transaction, one for each input and output, and of the bytes in hex.
 */

#include "haskoin_indexer_json.h"
#include "haskoin_indexer_parse.h"
#include "haskoin_indexer_sha256.h"

#if defined(__SSE2__)
#include <emmintrin.h>
#elif defined(__ARM_NEON) && defined(__aarch64__)
#include <arm_neon.h>
#endif

/* The layout that the Haskell binding writes, field by field. */
_Static_assert(sizeof(struct haskoin_indexer_json_rules) == 32 &&
                   offsetof(struct haskoin_indexer_json_rules, key_version) == 4 &&
                   offsetof(struct haskoin_indexer_json_rules, script_version) == 5 &&
                   offsetof(struct haskoin_indexer_json_rules, prefix_size) == 6 &&
                   offsetof(struct haskoin_indexer_json_rules, prefix) == 7,
               "the rules of the addresses are 32 bytes with no gap");
_Static_assert(sizeof(struct haskoin_indexer_json_spender) == 40 &&
                   offsetof(struct haskoin_indexer_json_spender, input) == 32 &&
                   offsetof(struct haskoin_indexer_json_spender, spent) == 36,
               "a spender is 40 bytes with no gap");
_Static_assert(sizeof(size_t) == sizeof(void *) &&
                   sizeof(struct haskoin_indexer_json_run) == 8 * sizeof(void *) + 16 &&
                   offsetof(struct haskoin_indexer_json_run, undo) == 2 * sizeof(void *) &&
                   offsetof(struct haskoin_indexer_json_run, txs) == 4 * sizeof(void *) &&
                   offsetof(struct haskoin_indexer_json_run, spenders) == 7 * sizeof(void *) &&
                   offsetof(struct haskoin_indexer_json_run, count) == 8 * sizeof(void *),
               "a run is 8 words and 4 numbers of 32 bits with no gap");
_Static_assert(offsetof(struct haskoin_indexer_json_progress, needed) == sizeof(void *) &&
                   offsetof(struct haskoin_indexer_json_progress, next) == 2 * sizeof(void *),
               "the progress is 2 words, then a number of 32 bits");

/* The most bytes of the JSON of a transaction, less its lists: 238 of
 * text, a hash in hex and 7 numbers. Of an input: 158 of text, a hash, 3
 * numbers and an address. Of an output: 105, the same with 2 numbers. The
 * check of this file (cbits/check/json_check.c) holds the bounds to what
 * is written. */
#define TX_ROOM 384
#define INPUT_ROOM (256 + HASKOIN_INDEXER_JSON_ADDRESS)
#define OUTPUT_ROOM (224 + HASKOIN_INDEXER_JSON_ADDRESS)

/* ---- Text ---- */

/* Each writer puts bytes at a place and gives the place after them. */

/* Copies the text of a literal, without its last zero. */
#define PUT(at, text) put((at), (text), sizeof(text) - 1)

static inline uint8_t *put(uint8_t *at, const char *text, size_t size)
{
    memcpy(at, text, size);
    return at + size;
}

/* The hex digits of a number below 16. */
static const char DIGITS[] = "0123456789abcdef";

/* Writes 16 bytes in hex. */
static inline void hex16(uint8_t *at, const uint8_t *bytes)
{
#if defined(__SSE2__)
    __m128i in = _mm_loadu_si128((const __m128i *)bytes);
    __m128i low_bits = _mm_set1_epi8(0x0f);
    __m128i high = _mm_and_si128(_mm_srli_epi16(in, 4), low_bits);
    __m128i low = _mm_and_si128(in, low_bits);
    __m128i halves[2] = {_mm_unpacklo_epi8(high, low), _mm_unpackhi_epi8(high, low)};
    for (int i = 0; i < 2; i++) {
        /* '0' for each digit, and 39 more for a to f */
        __m128i letters = _mm_cmpgt_epi8(halves[i], _mm_set1_epi8(9));
        __m128i text = _mm_add_epi8(_mm_add_epi8(halves[i], _mm_set1_epi8('0')),
                                    _mm_and_si128(letters, _mm_set1_epi8('a' - '0' - 10)));
        _mm_storeu_si128((__m128i *)(at + 16 * i), text);
    }
#elif defined(__ARM_NEON) && defined(__aarch64__)
    uint8x16_t in = vld1q_u8(bytes);
    uint8x16_t digits = vld1q_u8((const uint8_t *)DIGITS);
    uint8x16x2_t text = {{vqtbl1q_u8(digits, vshrq_n_u8(in, 4)),
                          vqtbl1q_u8(digits, vandq_u8(in, vdupq_n_u8(0x0f)))}};
    vst2q_u8(at, text);
#else
    for (int i = 0; i < 16; i++) {
        at[2 * i] = (uint8_t)DIGITS[bytes[i] >> 4];
        at[2 * i + 1] = (uint8_t)DIGITS[bytes[i] & 0x0f];
    }
#endif
}

/* Writes bytes in hex. The last 16 bytes are done again with those before
 * them that make 16: most scripts are of 22 to 35 bytes. */
static uint8_t *put_hex(uint8_t *at, const uint8_t *bytes, size_t size)
{
    uint8_t *end = at + 2 * size;
    if (size >= 16) {
        for (; size > 16; size -= 16, bytes += 16, at += 32)
            hex16(at, bytes);
        hex16(end - 32, bytes + size - 16);
        return end;
    }
    for (size_t i = 0; i < size; i++) {
        at[2 * i] = (uint8_t)DIGITS[bytes[i] >> 4];
        at[2 * i + 1] = (uint8_t)DIGITS[bytes[i] & 0x0f];
    }
    return end;
}

/* Writes a hash in hex between quotes, its last byte first, as Bitcoin
 * shows an id. */
static uint8_t *put_hash(uint8_t *at, const uint8_t hash[HASH])
{
    uint8_t shown[HASH];
    for (int i = 0; i < HASH; i++)
        shown[i] = hash[HASH - 1 - i];
    *at++ = '"';
    hex16(at, shown);
    hex16(at + 32, shown + 16);
    at[64] = '"';
    return at + 65;
}

/* Writes a number in decimal: 20 digits at most. */
static uint8_t *put_number(uint8_t *at, uint64_t number)
{
    uint8_t digits[20];
    unsigned first = sizeof digits;
    do {
        digits[--first] = (uint8_t)('0' + number % 10);
        number /= 10;
    } while (number > 0);
    memcpy(at, digits + first, sizeof digits - first);
    return at + (sizeof digits - first);
}

/* ---- Addresses ---- */

/* The characters of a group of five bits, in Bech32 and in CashAddr. */
static const char GROUPS[] = "qpzry9x8gf2tvdw0s3jn54khce6mua7l";

/* The characters of Base58. */
static const char BASE58[] = "123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz";

/* 58^5: the number is kept in digits of this base, and so is divided a
 * fifth as often as with digits of 58. */
#define BASE58_LIMB 656356768u

/* The limbs of the 25 bytes of a Base58Check address: 200 bits, of 29.29
 * bits each. */
#define BASE58_LIMBS 7

/*
 * Writes the Base58Check of a version byte and a hash of 20 bytes: the 21
 * bytes, then the first 4 of their double SHA-256, as a number in base 58,
 * after a 1 for each zero byte at the start. At most 35 characters.
 */
static uint8_t *put_base58check(uint8_t *at, uint8_t version, const uint8_t hash[20])
{
    uint8_t bytes[21 + HASH];
    bytes[0] = version;
    memcpy(bytes + 1, hash, 20);
    haskoin_indexer_sha256d(bytes + 21, bytes, 21);

    unsigned zeros = 0;
    for (; zeros < 25 && bytes[zeros] == 0; zeros++)
        *at++ = '1';

    /* The number, its least significant limb first. The first byte alone,
     * then 4 at a time */
    uint32_t limbs[BASE58_LIMBS] = {bytes[0]};
    unsigned count = 1;
    for (unsigned i = 1; i < 25; i += 4) {
        uint64_t carry = (uint32_t)bytes[i] << 24 | (uint32_t)bytes[i + 1] << 16 |
                         (uint32_t)bytes[i + 2] << 8 | bytes[i + 3];
        for (unsigned j = 0; j < count; j++) {
            carry += (uint64_t)limbs[j] << 32;
            limbs[j] = (uint32_t)(carry % BASE58_LIMB);
            carry /= BASE58_LIMB;
        }
        for (; carry > 0; carry /= BASE58_LIMB)
            limbs[count++] = (uint32_t)(carry % BASE58_LIMB);
    }

    uint8_t digits[5 * BASE58_LIMBS];
    unsigned first = sizeof digits;
    for (unsigned j = 0; j < count; j++) {
        uint32_t limb = limbs[j];
        for (int k = 0; k < 5; k++, limb /= 58)
            digits[--first] = (uint8_t)BASE58[limb % 58];
    }
    /* The zeros above the most significant digit */
    while (first < sizeof digits && digits[first] == '1')
        first++;
    memcpy(at, digits + first, sizeof digits - first);
    return at + (sizeof digits - first);
}

/* One step of the checksum of Bech32 (BIP 173): the checksum so far, and
 * the next group of five bits. */
static inline uint32_t bech32_step(uint32_t checksum, uint32_t group)
{
    uint32_t top = checksum >> 25;
    return ((checksum & 0x1ffffff) << 5 ^ group) ^ (-(top & 1) & 0x3b6a57b2) ^
           (-(top >> 1 & 1) & 0x26508e6d) ^ (-(top >> 2 & 1) & 0x1ea119fa) ^
           (-(top >> 3 & 1) & 0x3d4233dd) ^ (-(top >> 4 & 1) & 0x2a1462b3);
}

/* One step of the checksum of CashAddr, of 40 bits. */
static inline uint64_t cash_step(uint64_t checksum, uint32_t group)
{
    uint64_t top = checksum >> 35;
    return ((checksum & 0x07ffffffff) << 5 ^ group) ^ (-(top & 1) & 0x98f2bc8e61) ^
           (-(top >> 1 & 1) & 0x79b76d99e2) ^ (-(top >> 2 & 1) & 0xf33e5fb3c4) ^
           (-(top >> 3 & 1) & 0xae2eabe2a8) ^ (-(top >> 4 & 1) & 0x1e4f43e470);
}

/* The bytes of an address in groups of five bits, the most significant
 * first, the last one filled with zeros. "groups" has room for 64 of
 * them: 40 bytes at most. Gives their count. */
static unsigned groups_of(const uint8_t *bytes, size_t size, uint8_t groups[64])
{
    uint32_t held = 0;
    unsigned bits = 0, count = 0;
    for (size_t i = 0; i < size; i++) {
        held = held << 8 | bytes[i];
        for (bits += 8; bits >= 5; bits -= 5)
            groups[count++] = held >> (bits - 5) & 31;
    }
    if (bits > 0)
        groups[count++] = (uint8_t)(held << (5 - bits) & 31);
    return count;
}

/* Writes a witness program: the prefix, "1", the version, the program in
 * groups of five bits, and a checksum of 6 characters, of Bech32 for
 * version 0 and of Bech32m for the others (BIP 350). */
static uint8_t *put_segwit(uint8_t *at, const struct haskoin_indexer_json_rules *rules,
                           uint32_t version, const uint8_t *program, size_t size)
{
    uint32_t checksum = 1;
    for (unsigned i = 0; i < rules->prefix_size; i++)
        checksum = bech32_step(checksum, (uint32_t)rules->prefix[i] >> 5);
    checksum = bech32_step(checksum, 0);
    for (unsigned i = 0; i < rules->prefix_size; i++)
        checksum = bech32_step(checksum, rules->prefix[i] & 31);
    at = put(at, rules->prefix, rules->prefix_size);
    *at++ = '1';
    checksum = bech32_step(checksum, version);
    *at++ = (uint8_t)GROUPS[version];

    uint8_t groups[64];
    unsigned count = groups_of(program, size, groups);
    for (unsigned i = 0; i < count; i++) {
        checksum = bech32_step(checksum, groups[i]);
        *at++ = (uint8_t)GROUPS[groups[i]];
    }
    for (int i = 0; i < 6; i++)
        checksum = bech32_step(checksum, 0);
    checksum ^= version == 0 ? 1 : 0x2bc830a3;
    for (int i = 5; i >= 0; i--)
        *at++ = (uint8_t)GROUPS[checksum >> (5 * i) & 31];
    return at;
}

/* Writes a CashAddr: the prefix, ":", a byte that says the type (0 for a
 * key hash, 1 for a script hash) and the size of the hash, the hash, both
 * in groups of five bits, and a checksum of 8 characters. The hash has 20
 * or 32 bytes. */
static uint8_t *put_cash(uint8_t *at, const struct haskoin_indexer_json_rules *rules,
                         uint32_t type, const uint8_t *hash, size_t size)
{
    uint64_t checksum = 1;
    for (unsigned i = 0; i < rules->prefix_size; i++)
        checksum = cash_step(checksum, rules->prefix[i] & 31);
    checksum = cash_step(checksum, 0);
    at = put(at, rules->prefix, rules->prefix_size);
    *at++ = ':';

    uint8_t payload[1 + HASH], groups[64];
    payload[0] = (uint8_t)(type << 3 | (size == 20 ? 0 : 3));
    memcpy(payload + 1, hash, size);
    unsigned count = groups_of(payload, 1 + size, groups);
    for (unsigned i = 0; i < count; i++) {
        checksum = cash_step(checksum, groups[i]);
        *at++ = (uint8_t)GROUPS[groups[i]];
    }
    for (int i = 0; i < 8; i++)
        checksum = cash_step(checksum, 0);
    checksum ^= 1;
    for (int i = 7; i >= 0; i--)
        *at++ = (uint8_t)GROUPS[checksum >> (5 * i) & 31];
    return at;
}

/* Whether the network is one of Bitcoin Cash. */
static int is_cash(const struct haskoin_indexer_json_rules *rules)
{
    return (rules->kinds & HASKOIN_INDEXER_SCAN_TOKENS) != 0;
}

/* Writes the address of a script between quotes, or null: "has_address"
 * of the scanner says which scripts have one, and their first byte tells
 * them apart. */
static uint8_t *put_address(uint8_t *at, const struct haskoin_indexer_json_rules *rules,
                            const uint8_t *script, size_t size)
{
    if (!has_address(script, size, rules->kinds))
        return PUT(at, "null");
    *at++ = '"';
    switch (script[0]) {
    case 0x76:
        at = is_cash(rules) ? put_cash(at, rules, 0, script + 3, 20)
                            : put_base58check(at, rules->key_version, script + 3);
        break;
    case 0xa9:
        at = is_cash(rules) ? put_cash(at, rules, 1, script + 2, 20)
                            : put_base58check(at, rules->script_version, script + 2);
        break;
    case 0xaa:
        at = put_cash(at, rules, 1, script + 2, 32);
        break;
    default:
        at = put_segwit(at, rules, script[0] == 0 ? 0 : script[0] - 0x50u, script + 2, size - 2);
    }
    *at++ = '"';
    return at;
}

size_t haskoin_indexer_json_address(
    const struct haskoin_indexer_json_rules *rules, const uint8_t *script,
    size_t size, uint8_t out[HASKOIN_INDEXER_JSON_ADDRESS])
{
    return (size_t)(put_address(out, rules, script, size) - out);
}

/* ---- A transaction ---- */

/* A transaction that this writer takes: what the first pass finds. */
struct plan {
    struct tx_parts parts;
    /* its entry of the undo data, or NULL for the first transaction of
     * its block */
    const uint8_t *undo;
    const uint8_t *undo_end;
    uint64_t fee;
    /* the most bytes of its JSON, with the comma before it */
    size_t room;
};

/* A cursor over bytes. The kind of a refusal does not matter here: any
 * sends the transaction to the other path. */
static struct cursor over(const uint8_t *bytes, const uint8_t *end, struct refusal *refusal)
{
    struct cursor c = {bytes, end, bytes, HASKOIN_INDEXER_SCAN_TRUNCATED,
                       HASKOIN_INDEXER_SCAN_BAD_SIZE, refusal};
    return c;
}

/* Whether a script field is one that only the other path reads: on
 * Bitcoin Cash, one that starts as a field with tokens does. */
static int for_other(const struct haskoin_indexer_json_rules *rules,
                     const uint8_t *script, size_t size)
{
    return is_cash(rules) && size > 0 && script[0] == TOKEN_PREFIX;
}

/* The first pass over the transaction at a rank of a run: gives 1 and
 * fills the plan, or gives 0 for a transaction for the other path. */
static int plan_tx(const struct haskoin_indexer_json_rules *rules,
                   const struct haskoin_indexer_json_run *run, uint32_t rank,
                   struct plan *plan)
{
    const struct haskoin_indexer_scan_tx *tx = &run->txs[rank];
    if (rules->prefix_size > HASKOIN_INDEXER_JSON_PREFIX ||
        tx->offset > run->size || tx->size > run->size - tx->offset)
        return 0;
    struct refusal refusal = {HASKOIN_INDEXER_SCAN_OK, 0};
    struct cursor c = over(run->bytes + tx->offset, run->bytes + tx->offset + tx->size, &refusal);
    uint64_t paid = 0;
    if (!haskoin_indexer_scan_parts(&c, &plan->parts, &paid) || c.at != c.end)
        return 0;
    const struct tx_parts *parts = &plan->parts;
    /* The spenders are found by the count of outputs of the record. A
     * network without SegWit has no witness */
    uint32_t first = run->first_outputs[rank], last = run->first_outputs[rank + 1];
    if (last < first || last - first != parts->output_count ||
        (parts->witness != NULL && !(rules->kinds & HASKOIN_INDEXER_SCAN_WITNESS)))
        return 0;
    if (is_cash(rules)) {
        struct cursor outputs = over(parts->outputs, parts->outputs_end, &refusal);
        read_compact_size(&outputs);
        for (uint32_t i = 0; i < parts->output_count; i++) {
            uint32_t size;
            take(&outputs, 8);
            const uint8_t *script = take_sized(&outputs, &size);
            if (!ok(&outputs) || for_other(rules, script, size))
                return 0;
        }
    }

    size_t spent_scripts = 0;
    plan->undo = plan->undo_end = NULL;
    plan->fee = 0;
    if (run->first_position + rank > 0) {
        uint32_t start = run->undo_starts[rank], end = run->undo_starts[rank + 1];
        if (start > end || end > run->undo_size)
            return 0;
        plan->undo = run->undo + start;
        plan->undo_end = run->undo + end;
        struct cursor undo = over(plan->undo, plan->undo_end, &refusal);
        if (read_compact_size(&undo) != parts->input_count)
            return 0;
        /* The sums wrap as those of haskoin-core do */
        uint64_t spent = 0;
        for (uint32_t i = 0; i < parts->input_count; i++) {
            struct spent_output output;
            read_spent(&undo, &output);
            if (!ok(&undo) || output.script == NULL ||
                for_other(rules, output.script, output.size))
                return 0;
            spent += output.amount;
            spent_scripts += output.size;
        }
        plan->fee = spent > paid ? spent - paid : 0;
    }
    /* A byte of a script is two digits. An item of a witness is a size of
     * a byte at least and its bytes, and is written as two digits a byte,
     * two quotes and a comma: three characters for a byte are enough. */
    plan->room = TX_ROOM + (size_t)parts->input_count * INPUT_ROOM +
                 (size_t)parts->output_count * OUTPUT_ROOM + 3 * (size_t)tx->size +
                 2 * spent_scripts;
    return 1;
}

/* Writes the items of the witness of the next input. */
static uint8_t *put_witness(uint8_t *at, struct cursor *witness)
{
    uint32_t items = read_compact_size(witness);
    *at++ = '[';
    for (uint32_t i = 0; i < items; i++) {
        uint32_t size;
        const uint8_t *item = take_sized(witness, &size);
        if (i > 0)
            *at++ = ',';
        *at++ = '"';
        at = put_hex(at, item, size);
        *at++ = '"';
    }
    *at++ = ']';
    return at;
}

/* Writes the end of an input or of an output: on Bitcoin Cash, a field
 * with its tokens, which are none here. */
static uint8_t *put_end(uint8_t *at, const struct haskoin_indexer_json_rules *rules)
{
    return is_cash(rules) ? PUT(at, ",\"token\":null}") : PUT(at, "}");
}

/* Writes the inputs, with the outputs that they spend, or null for those
 * of a coinbase. */
static uint8_t *put_inputs(uint8_t *at, const struct haskoin_indexer_json_rules *rules,
                           const struct plan *plan)
{
    const struct tx_parts *parts = &plan->parts;
    struct refusal refusal = {HASKOIN_INDEXER_SCAN_OK, 0};
    struct cursor inputs = over(parts->inputs, parts->outputs, &refusal);
    struct cursor witness = over(parts->witness, parts->lock_time, &refusal);
    struct cursor undo = over(plan->undo, plan->undo_end, &refusal);
    read_compact_size(&inputs);
    if (plan->undo != NULL)
        read_compact_size(&undo);
    for (uint32_t i = 0; i < parts->input_count; i++) {
        const uint8_t *outpoint = take(&inputs, 36);
        uint32_t size;
        const uint8_t *script = take_sized(&inputs, &size);
        uint32_t sequence = (uint32_t)read_number(&inputs, 4);
        if (i > 0)
            *at++ = ',';
        at = plan->undo != NULL ? PUT(at, "{\"coinbase\":false,\"txid\":")
                                : PUT(at, "{\"coinbase\":true,\"txid\":");
        at = put_hash(at, outpoint);
        at = PUT(at, ",\"output\":");
        at = put_number(at, little_endian(outpoint + HASH, 4));
        at = PUT(at, ",\"sigscript\":\"");
        at = put_hex(at, script, size);
        at = PUT(at, "\",\"sequence\":");
        at = put_number(at, sequence);
        if (plan->undo != NULL) {
            struct spent_output spent;
            read_spent(&undo, &spent);
            at = PUT(at, ",\"pkscript\":\"");
            at = put_hex(at, spent.script, spent.size);
            at = PUT(at, "\",\"value\":");
            at = put_number(at, spent.amount);
            at = PUT(at, ",\"address\":");
            at = put_address(at, rules, spent.script, spent.size);
        } else {
            at = PUT(at, ",\"pkscript\":null,\"value\":null,\"address\":null");
        }
        at = PUT(at, ",\"witness\":");
        at = parts->witness != NULL ? put_witness(at, &witness) : PUT(at, "[]");
        at = put_end(at, rules);
    }
    return at;
}

/* Writes the outputs, with the inputs that spend them. */
static uint8_t *put_outputs(uint8_t *at, const struct haskoin_indexer_json_rules *rules,
                            const struct plan *plan,
                            const struct haskoin_indexer_json_spender *spenders)
{
    const struct tx_parts *parts = &plan->parts;
    struct refusal refusal = {HASKOIN_INDEXER_SCAN_OK, 0};
    struct cursor outputs = over(parts->outputs, parts->outputs_end, &refusal);
    read_compact_size(&outputs);
    for (uint32_t i = 0; i < parts->output_count; i++) {
        uint64_t value = read_number(&outputs, 8);
        uint32_t size;
        const uint8_t *script = take_sized(&outputs, &size);
        if (i > 0)
            *at++ = ',';
        at = PUT(at, "{\"address\":");
        at = put_address(at, rules, script, size);
        at = PUT(at, ",\"pkscript\":\"");
        at = put_hex(at, script, size);
        at = PUT(at, "\",\"value\":");
        at = put_number(at, value);
        if (spenders[i].spent) {
            at = PUT(at, ",\"spent\":true,\"spender\":{\"txid\":");
            at = put_hash(at, spenders[i].id);
            at = PUT(at, ",\"input\":");
            at = put_number(at, spenders[i].input);
            *at++ = '}';
        } else {
            at = PUT(at, ",\"spent\":false,\"spender\":null");
        }
        at = put_end(at, rules);
    }
    return at;
}

/* Writes a transaction: the second pass. */
static uint8_t *put_tx(uint8_t *at, const struct haskoin_indexer_json_rules *rules,
                       const struct haskoin_indexer_json_run *run, uint32_t rank,
                       const struct plan *plan)
{
    const struct tx_parts *parts = &plan->parts;
    uint32_t size = run->txs[rank].size;
    at = PUT(at, "{\"txid\":");
    at = put_hash(at, run->txs[rank].id);
    at = PUT(at, ",\"size\":");
    at = put_number(at, size);
    at = PUT(at, ",\"version\":");
    at = put_number(at, little_endian(parts->start, 4));
    at = PUT(at, ",\"locktime\":");
    at = put_number(at, little_endian(parts->lock_time, 4));
    at = PUT(at, ",\"fee\":");
    at = put_number(at, plan->fee);
    at = PUT(at, ",\"inputs\":[");
    at = put_inputs(at, rules, plan);
    at = PUT(at, "],\"outputs\":[");
    at = put_outputs(at, rules, plan, run->spenders + run->first_outputs[rank]);
    at = PUT(at, "],\"block\":{\"height\":");
    at = put_number(at, run->height);
    at = PUT(at, ",\"position\":");
    at = put_number(at, run->first_position + rank);
    at = PUT(at, "},\"deleted\":false,\"time\":");
    at = put_number(at, run->time);
    at = PUT(at, ",\"rbf\":false,\"weight\":");
    /* 32 bits, as the field of haskoin-core */
    at = put_number(at, (uint32_t)(3 * parts_base_size(parts) + size));
    *at++ = '}';
    return at;
}

uint32_t haskoin_indexer_json_write(
    const struct haskoin_indexer_json_rules *rules,
    const struct haskoin_indexer_json_run *run, uint32_t end, uint8_t *out, size_t capacity,
    struct haskoin_indexer_json_progress *progress)
{
    for (; progress->next < end; progress->next++) {
        struct plan plan;
        if (!plan_tx(rules, run, progress->next, &plan))
            return HASKOIN_INDEXER_JSON_OTHER;
        if (plan.room > capacity - progress->used) {
            progress->needed = plan.room;
            return HASKOIN_INDEXER_JSON_FULL;
        }
        uint8_t *at = out + progress->used;
        *at++ = ',';
        progress->used = (size_t)(put_tx(at, rules, run, progress->next, &plan) - out);
    }
    return HASKOIN_INDEXER_JSON_DONE;
}
