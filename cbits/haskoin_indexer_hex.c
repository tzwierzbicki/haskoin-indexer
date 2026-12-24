/* The hex kernel: see haskoin_indexer_hex.h. */

#include "haskoin_indexer_hex.h"

#include <stdatomic.h>

#if defined(__x86_64__)
#define HAVE_SSSE3
#include <cpuid.h>
#include <tmmintrin.h>
#endif

#define HASH 32

/* A function that writes the 64 digits of a hash. */
typedef void (*writer_fn)(uint8_t *to, const uint8_t *hash);

static void write_portable(uint8_t *to, const uint8_t *hash)
{
    static const char digits[] = "0123456789abcdef";
    for (int i = 0; i < HASH; i++) {
        uint8_t byte = hash[HASH - 1 - i];
        to[2 * i] = (uint8_t)digits[byte >> 4];
        to[2 * i + 1] = (uint8_t)digits[byte & 15];
    }
}

#ifdef HAVE_SSSE3

/* The same: each half of the hash is reversed, its bytes are cut in two
 * numbers of 4 bits, and a shuffle turns each number into its digit. */
__attribute__((target("ssse3"))) static void
write_ssse3(uint8_t *to, const uint8_t *hash)
{
    const __m128i backwards =
        _mm_set_epi8(0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15);
    const __m128i digits =
        _mm_setr_epi8('0', '1', '2', '3', '4', '5', '6', '7', '8', '9', 'a',
                      'b', 'c', 'd', 'e', 'f');
    const __m128i low_bits = _mm_set1_epi8(15);
    for (int half = 0; half < 2; half++) {
        const uint8_t *from = hash + (half == 0 ? 16 : 0);
        __m128i bytes = _mm_shuffle_epi8(
            _mm_loadu_si128((const __m128i *)(const void *)from), backwards);
        __m128i high = _mm_shuffle_epi8(
            digits, _mm_and_si128(_mm_srli_epi16(bytes, 4), low_bits));
        __m128i low = _mm_shuffle_epi8(digits, _mm_and_si128(bytes, low_bits));
        _mm_storeu_si128((__m128i *)(void *)(to + 32 * half),
                         _mm_unpacklo_epi8(high, low));
        _mm_storeu_si128((__m128i *)(void *)(to + 32 * half + 16),
                         _mm_unpackhi_epi8(high, low));
    }
}

/* The answer of the processor, asked once: cpuid is slow, and much slower
 * in a virtual machine. -1 until asked. Two threads that ask at once
 * store the same answer. */
static atomic_int has_ssse3 = -1;

static int processor_has_ssse3(void)
{
    int known = atomic_load_explicit(&has_ssse3, memory_order_relaxed);
    if (known < 0) {
        unsigned int eax, ebx, ecx, edx;
        known = __get_cpuid(1, &eax, &ebx, &ecx, &edx) && (ecx & bit_SSSE3) != 0;
        atomic_store_explicit(&has_ssse3, known, memory_order_relaxed);
    }
    return known;
}

#endif /* HAVE_SSSE3 */

/* The function of "impl", or NULL when this processor cannot run it. */
static writer_fn writer(int impl)
{
    switch (impl) {
    case HASKOIN_INDEXER_HEX_PORTABLE:
        return write_portable;
#ifdef HAVE_SSSE3
    case HASKOIN_INDEXER_HEX_SSSE3:
        return processor_has_ssse3() ? write_ssse3 : NULL;
#endif
    default:
        return NULL;
    }
}

int haskoin_indexer_hex_list_with(int impl, uint8_t *to, const uint8_t *hashes,
                                  size_t count)
{
    writer_fn write = writer(impl);
    if (write == NULL)
        return 0;
    for (size_t i = 0; i < count; i++) {
        uint8_t *item = to + i * HASKOIN_INDEXER_HEX_ITEM;
        if (i > 0)
            item[-1] = ',';
        item[0] = '"';
        write(item + 1, hashes + i * HASH);
        item[65] = '"';
    }
    return 1;
}

void haskoin_indexer_hex_list(uint8_t *to, const uint8_t *hashes, size_t count)
{
    if (!haskoin_indexer_hex_list_with(HASKOIN_INDEXER_HEX_SSSE3, to, hashes, count))
        haskoin_indexer_hex_list_with(HASKOIN_INDEXER_HEX_PORTABLE, to, hashes, count);
}
