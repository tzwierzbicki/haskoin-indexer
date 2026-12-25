/*
 * The SHA-256 kernel of haskoin-indexer: SHA-256 and the double SHA-256 of
 * Bitcoin, with the SHA instructions of x86-64 processors when the
 * processor has them.
 *
 * Why: the first build hashes every transaction of the chain twice to get
 * its id, and also hashes output scripts and undo records. The crypton
 * library that haskoin-core hashes with has no code for the SHA
 * instructions, which make SHA-256 several times faster.
 *
 * There are two implementations of the compression function of SHA-256:
 * one with the SHA instructions, and a portable one in plain C. The first
 * is compiled with a function attribute, not with a compiler flag, so the
 * program still runs on a processor without the instructions. The
 * processor is asked once (cpuid) which one it can run. A context can also
 * be made with a given implementation, so that a test checks both on the
 * same machine.
 *
 * Several threads can hash at once, each with contexts of its own: the
 * only state shared between calls is the answer of the processor, which is
 * the same for every thread. No function allocates memory.
 *
 * Haskoin.Indexer.Kernel.Sha256 is the Haskell binding. The scanner of
 * blocks, in C, calls these functions directly.
 *
 * Measured and rejected on 2026-12-02, on a performance core of the
 * development machine: a kernel compiled once for each implementation,
 * with no context and one call for each hash, and a hash of one block
 * whose state stays in registers. Most hashes of the scanner are of one
 * to five blocks. A hash of 25 bytes took 33.5 ns with the context, 38.5
 * ns without it, and 30 ns with the state in registers, and the scan of 77
 * GB of the node's files inside 4 cores spent 4% more time in the scanner
 * without the context. So the kernel keeps its context.
 *
 * Measured on 2026-12-25, the compression alone, in ns a block, on
 * independent messages of 1 to 16 blocks. A performance core of the
 * development machine (Core Ultra 9 275HX): 11.4 to 12.5 for one message
 * at a time and 9.6 to 10.3 for two at once. An efficiency core: 16.3 to
 * 16.5, and 11.0 to 11.5. Three and four at once were at most 7% faster
 * than two: not worth the longer code. (A measure of 2026-12-02 gave no
 * gain for two; it was not repeated as it was.)
 */

#ifndef HASKOIN_INDEXER_SHA256_H
#define HASKOIN_INDEXER_SHA256_H

#include <stddef.h>
#include <stdint.h>

/* Bytes of a digest. */
#define HASKOIN_INDEXER_SHA256_SIZE 32

/* Bytes of a block, the unit of the compression function. */
#define HASKOIN_INDEXER_SHA256_BLOCK 64

/* The implementations of the compression function. */
enum haskoin_indexer_sha256_impl {
    /* plain C, on every processor */
    HASKOIN_INDEXER_SHA256_PORTABLE = 0,
    /* the SHA instructions of x86-64, with SSSE3 and SSE4.1 */
    HASKOIN_INDEXER_SHA256_SHANI = 1,
};

/* A compression function: hashes "count" blocks of 64 bytes into
 * "state". */
typedef void (*haskoin_indexer_sha256_compress)(uint32_t state[8],
                                                const uint8_t *blocks,
                                                size_t count);

/*
 * The state of a hash that is given its message in parts. The fields are
 * private to haskoin_indexer_sha256.c: use the functions below. A context
 * holds no pointer to memory, so it can be copied with memcpy, for
 * example to hash two messages that start with the same bytes.
 */
typedef struct haskoin_indexer_sha256_ctx {
    uint32_t state[8];
    /* bytes of the message given so far */
    uint64_t size;
    /* the last bytes of the message, size % 64 of them, that do not make
     * a whole block yet */
    uint8_t pending[HASKOIN_INDEXER_SHA256_BLOCK];
    haskoin_indexer_sha256_compress compress;
} haskoin_indexer_sha256_ctx;

/* A range of memory, one part of a message. "data" may be NULL when
 * "size" is 0. */
struct haskoin_indexer_sha256_range {
    const void *data;
    size_t size;
};

/* 1 when this processor can run the implementation "impl", else 0. */
int haskoin_indexer_sha256_available(int impl);

/* The fastest implementation this processor can run. */
int haskoin_indexer_sha256_best(void);

/* sizeof(haskoin_indexer_sha256_ctx), for a caller that cannot read this
 * file, such as Haskell. Its alignment is at most 16. */
size_t haskoin_indexer_sha256_ctx_size(void);

/* Starts a hash with the fastest implementation. */
void haskoin_indexer_sha256_init(haskoin_indexer_sha256_ctx *ctx);

/* Starts a hash with the implementation "impl". Returns 1, or 0 when this
 * processor cannot run it, and then leaves "ctx" as it was. */
int haskoin_indexer_sha256_init_impl(haskoin_indexer_sha256_ctx *ctx,
                                     int impl);

/* Adds "size" bytes at "data" to the message. */
void haskoin_indexer_sha256_update(haskoin_indexer_sha256_ctx *ctx,
                                   const void *data, size_t size);

/* Writes the SHA-256 of the message to "out". The context is then spent:
 * start it again before another hash. */
void haskoin_indexer_sha256_final(haskoin_indexer_sha256_ctx *ctx,
                                  uint8_t out[HASKOIN_INDEXER_SHA256_SIZE]);

/* Writes the SHA-256 of the SHA-256 of the message to "out", as Bitcoin
 * hashes. The context is then spent. */
void haskoin_indexer_sha256d_final(haskoin_indexer_sha256_ctx *ctx,
                                   uint8_t out[HASKOIN_INDEXER_SHA256_SIZE]);

/*
 * One call for a whole message, with the fastest implementation. The
 * "_ranges" functions hash "count" ranges of memory as one message, in
 * their order, without copying them together: the id of a SegWit
 * transaction is the double hash of its version, its inputs and outputs,
 * and its lock time, which are three ranges of the block. "out" may be
 * one of the inputs.
 */
void haskoin_indexer_sha256(uint8_t out[HASKOIN_INDEXER_SHA256_SIZE],
                            const void *data, size_t size);
void haskoin_indexer_sha256d(uint8_t out[HASKOIN_INDEXER_SHA256_SIZE],
                             const void *data, size_t size);
void haskoin_indexer_sha256_ranges(
    uint8_t out[HASKOIN_INDEXER_SHA256_SIZE],
    const struct haskoin_indexer_sha256_range *ranges, size_t count);
void haskoin_indexer_sha256d_ranges(
    uint8_t out[HASKOIN_INDEXER_SHA256_SIZE],
    const struct haskoin_indexer_sha256_range *ranges, size_t count);

/* ---- Two messages at once ----
 *
 * The rounds of SHA-256 wait for each other, and a processor with the SHA
 * instructions can run those of a second message meanwhile. A pair keeps
 * two messages running, of any lengths: when one ends, the next one takes
 * its place beside the other. So a caller with many independent messages
 * gives them one after the other, and each hash is written some messages
 * later, or by haskoin_indexer_sha256_pair_finish at the latest.
 *
 * With the plain C the messages run one after the other, which costs what
 * a hash of its own costs.
 *
 * On the hashes of real blocks, a pair takes 20 to 25% less time than one
 * message at a time on a performance core, and 12 to 15% less on an
 * efficiency core. Tried and not kept (2026-12-25): 4 or 8 messages
 * prepared ahead of the two that run, which gained nothing, and a second
 * pair for the address keys alone, which gained 1 to 3%.
 */

/* A message for a pair, in three parts that are hashed as one. Only the
 * middle can be long, and stays where it is. */
struct haskoin_indexer_sha256_message {
    /* 63 bytes at most, copied */
    struct haskoin_indexer_sha256_range first;
    /* When it has 64 bytes or more, it must stay in place, unchanged,
     * until the hash is written: a shorter one is copied. "data" is not
     * NULL. */
    struct haskoin_indexer_sha256_range middle;
    /* 55 bytes at most, copied */
    struct haskoin_indexer_sha256_range last;
    /* 1 for the SHA-256 of the SHA-256, 0 for the SHA-256 */
    int twice;
    /* where the first "out_size" bytes of the hash go, 32 at most */
    uint8_t *out;
    size_t out_size;
};

/* A message that runs, private to haskoin_indexer_sha256.c. */
struct haskoin_indexer_sha256_running {
    uint32_t state[8];
    /* The runs of blocks left to hash: "head", the whole blocks of the
     * middle, and "tail". "run" is the one that the message is in. */
    const uint8_t *blocks[3];
    size_t count[3];
    int run;
    int twice;
    /* NULL when no message runs here */
    uint8_t *out;
    size_t out_size;
    uint8_t head[HASKOIN_INDEXER_SHA256_BLOCK];
    uint8_t tail[2 * HASKOIN_INDEXER_SHA256_BLOCK];
};

/* The two messages that run, about 600 bytes. The fields are private. It
 * points into itself, so it cannot be copied while a message runs. */
struct haskoin_indexer_sha256_pair {
    struct haskoin_indexer_sha256_running running[2];
    haskoin_indexer_sha256_compress compress;
    void (*compress_two)(uint32_t *const state[2],
                         const uint8_t *const blocks[2], size_t count);
};

/* Starts a pair with no message, with the fastest implementation. */
void haskoin_indexer_sha256_pair_init(struct haskoin_indexer_sha256_pair *pair);

/* The same with the implementation "impl". Returns 1, or 0 when this
 * processor cannot run it, and then leaves the pair as it was. */
int haskoin_indexer_sha256_pair_init_impl(
    struct haskoin_indexer_sha256_pair *pair, int impl);

/* Gives a message to the pair. Its hash may be written by any later call
 * of the two functions here. */
void haskoin_indexer_sha256_pair_add(
    struct haskoin_indexer_sha256_pair *pair,
    const struct haskoin_indexer_sha256_message *message);

/* Writes the hashes of the messages that still run. The pair then has no
 * message, and can be used again. */
void haskoin_indexer_sha256_pair_finish(struct haskoin_indexer_sha256_pair *pair);

#endif
