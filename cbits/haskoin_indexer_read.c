/*
 * The read of the start of a file past the page cache: see
 * haskoin_indexer_read.h.
 */

#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <unistd.h>

#include "haskoin_indexer_read.h"

/* Bytes of one call of the system, a multiple of the alignment: the
 * measures of haskoin_indexer_read.h read past the cache in calls of
 * this size. */
#define CALL ((size_t)8 << 20)

static size_t round_up(size_t n)
{
    return (n + HASKOIN_INDEXER_READ_ALIGN - 1) / HASKOIN_INDEXER_READ_ALIGN *
           HASKOIN_INDEXER_READ_ALIGN;
}

/* Opens the file past the cache when asked and allowed, else through it.
 * Sets *direct to whether the file is open past the cache. */
static int open_file(const char *path, int *direct)
{
#ifdef O_DIRECT
    if (*direct) {
        int fd = open(path, O_RDONLY | O_CLOEXEC | O_DIRECT);
        if (fd >= 0 || errno != EINVAL)
            return fd;
    }
#endif
    *direct = 0;
    return open(path, O_RDONLY | O_CLOEXEC);
}

/* Turns a file open past the cache into one that reads through it, after
 * the file system refused a read. Returns 0, or -1 with errno set. */
static int through_cache(int fd)
{
#ifdef O_DIRECT
    int flags = fcntl(fd, F_GETFL);
    if (flags < 0)
        return -1;
    return fcntl(fd, F_SETFL, flags & ~O_DIRECT);
#else
    (void)fd;
    return 0;
#endif
}

int64_t haskoin_indexer_read_start(const char *path, void *buffer, size_t size,
                                   int direct)
{
    int fd = open_file(path, &direct);
    if (fd < 0)
        return -1;
    unsigned char *bytes = buffer;
    size_t got = 0;
    while (got < size) {
        /* Past the cache, "got" stays a multiple of the alignment until
         * the end of the file, so that each read starts at one, and the
         * last one ends at "size" rounded up, inside the buffer */
        size_t want = direct ? round_up(size - got) : size - got;
        ssize_t n = pread(fd, bytes + got, want < CALL ? want : CALL, (off_t)got);
        if (n > 0) {
            got += (size_t)n;
        } else if (n == 0) {
            break;
        } else if (errno == EINTR) {
            continue;
        } else if (errno == EINVAL && direct && through_cache(fd) == 0) {
            direct = 0;
        } else {
            int error = errno;
            close(fd);
            errno = error;
            return -1;
        }
    }
    close(fd);
    return (int64_t)(got < size ? got : size);
}
