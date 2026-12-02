/*
 * A check of haskoin_indexer_read_start, for run.sh. It writes files of
 * sizes that are and are not multiples of the alignment, one larger than
 * a call of the system, in a new folder of TMPDIR (or /tmp), and reads
 * their start with sizes below, at and above the size of the file, past
 * the page cache and through it. Each buffer has exactly the room that
 * the header asks for, so that the address sanitizer catches a read past
 * it. A file system that refuses reads past the cache is read through it:
 * both give the same bytes, so the check holds on either.
 *
 * Prints what failed and exits with 1, or exits with 0.
 */

#define _GNU_SOURCE
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "haskoin_indexer_read.h"

#define ALIGN HASKOIN_INDEXER_READ_ALIGN

static int failures = 0;

static void fail(const char *what, size_t file, size_t size, int direct)
{
    if (failures++ < 20)
        printf("FAIL %s: file of %zu bytes, %zu asked, direct %d\n", what, file,
               size, direct);
}

static unsigned char byte_at(size_t i) { return (unsigned char)(i * 131 + i / 4096); }

static void write_file(const char *path, size_t size)
{
    FILE *f = fopen(path, "wb");
    for (size_t i = 0; i < size; i++)
        fputc(byte_at(i), f);
    fclose(f);
}

static void check_read(const char *path, size_t file, size_t size, int direct)
{
    size_t room = (size + ALIGN - 1) / ALIGN * ALIGN;
    unsigned char *buffer = aligned_alloc(ALIGN, room > 0 ? room : ALIGN);
    int64_t got = haskoin_indexer_read_start(path, buffer, size, direct);
    size_t want = size < file ? size : file;
    if (got != (int64_t)want) {
        fail("count of bytes", file, size, direct);
    } else {
        for (size_t i = 0; i < want; i++)
            if (buffer[i] != byte_at(i)) {
                fail("bytes", file, size, direct);
                break;
            }
    }
    free(buffer);
}

int main(void)
{
    const char *tmp = getenv("TMPDIR");
    char folder[4096];
    snprintf(folder, sizeof folder, "%s/read_check.XXXXXX", tmp ? tmp : "/tmp");
    if (mkdtemp(folder) == NULL) {
        printf("FAIL no folder: %s\n", strerror(errno));
        return 1;
    }
    char path[4200];
    snprintf(path, sizeof path, "%s/file", folder);

    const size_t files[] = {0, 1, 123, ALIGN, 3 * ALIGN + 123,
                            ((size_t)8 << 20) * 2 + 777};
    for (size_t f = 0; f < sizeof files / sizeof files[0]; f++) {
        size_t file = files[f];
        write_file(path, file);
        const size_t sizes[] = {0, 1, 100, ALIGN, file, file + 1, file + 5000};
        for (size_t s = 0; s < sizeof sizes / sizeof sizes[0]; s++)
            for (int direct = 0; direct <= 1; direct++)
                check_read(path, file, sizes[s], direct);
        unlink(path);
    }

    unsigned char buffer[ALIGN] __attribute__((aligned(ALIGN)));
    errno = 0;
    if (haskoin_indexer_read_start(path, buffer, 10, 1) != -1 || errno != ENOENT)
        fail("a missing file gives -1 and ENOENT", 0, 10, 1);

    rmdir(folder);
    printf("read: %d failures\n", failures);
    return failures > 0;
}
