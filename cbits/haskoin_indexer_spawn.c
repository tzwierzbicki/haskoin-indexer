/*
 * The start of the node that haskoin-indexer runs.
 * haskoin_indexer_spawn.h says why, the order of the calls, and how to
 * use it.
 */

#define _GNU_SOURCE

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <pthread.h>
#include <signal.h>
#include <string.h>
#include <sys/prctl.h>
#include <sys/resource.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#include "haskoin_indexer_spawn.h"

/* The highest count of descriptors when the limit of the process names
 * none: the default ceiling of Linux (nr_open). Only the loop of a kernel
 * without close_range uses it. */
#define MOST_DESCRIPTORS (1L << 20)

/*
 * A descriptor moved to 3 or above, still close-on-exec, so that the
 * dup2 of step 8 cannot write over it: a program started with its
 * standard input closed gets 0 from its next open. -1 stays -1.
 */
static int above_streams(int fd)
{
    if (fd < 0 || fd > 2)
        return fd;
    int moved = fcntl(fd, F_DUPFD_CLOEXEC, 3);
    int saved = errno;
    close(fd);
    errno = saved;
    return moved;
}

/* In the child: the step and errno into the pipe, then the end. */
static void report_and_exit(int report, int step, int error)
{
    int message[2] = {step, error};
    ssize_t written;
    do
        written = write(report, message, sizeof message);
    while (written < 0 && errno == EINTR);
    _exit(127);
}

/* A pause of the checks; none for 0. A signal ends it only by its action. */
static void pause_ms(unsigned ms)
{
    if (ms == 0)
        return;
    struct timespec left = {(time_t)(ms / 1000), (long)(ms % 1000) * 1000000L};
    while (nanosleep(&left, &left) != 0 && errno == EINTR) {
    }
}

/* close_range of the descriptors from first to last: 0, or -1 with errno,
 * ENOSYS where the system has no such call. */
static int close_between(unsigned first, unsigned last)
{
    if (first > last)
        return 0;
#ifdef SYS_close_range
    return (int)syscall(SYS_close_range, first, last, 0U);
#else
    errno = ENOSYS;
    return -1;
#endif
}

/* Every descriptor from 3 closed but "keep", which is 3 or above. Not a
 * listing of /proc/self/fd: it allocates. */
static void close_others(int keep, long limit)
{
    if (close_between(3, (unsigned)keep - 1) == 0 && close_between((unsigned)keep + 1, ~0U) == 0)
        return;
    for (long fd = 3; fd < limit; fd++)
        if (fd != keep)
            close((int)fd);
}

pid_t haskoin_indexer_spawn(const char *path, char *const arguments[], const char *errors,
                            int death_signal, int *step, int *failure)
{
    return haskoin_indexer_spawn_paused(path, arguments, errors, death_signal, 0, 0, step, failure);
}

pid_t haskoin_indexer_spawn_paused(const char *path, char *const arguments[], const char *errors,
                                   int death_signal, unsigned before_signal_ms,
                                   unsigned before_exec_ms, int *step, int *failure)
{
    /* 1. Everything that the child needs, made before fork */
    struct rlimit files;
    long limit = MOST_DESCRIPTORS;
    if (getrlimit(RLIMIT_NOFILE, &files) == 0 && files.rlim_cur != RLIM_INFINITY &&
        files.rlim_cur < (rlim_t)LONG_MAX)
        limit = (long)files.rlim_cur;
    struct sigaction initial;
    memset(&initial, 0, sizeof initial);
    initial.sa_handler = SIG_DFL;
    sigemptyset(&initial.sa_mask);
    sigset_t none, all, before;
    sigemptyset(&none);
    sigfillset(&all);

    int input = above_streams(open("/dev/null", O_RDONLY | O_CLOEXEC));
    if (input < 0) {
        *step = HASKOIN_INDEXER_SPAWN_NULL;
        *failure = errno;
        return -1;
    }
    int output = above_streams(open(errors, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC | O_NOCTTY, 0666));
    if (output < 0) {
        *step = HASKOIN_INDEXER_SPAWN_ERRORS;
        *failure = errno;
        close(input);
        return -1;
    }
    int report[2];
    if (pipe2(report, O_CLOEXEC) != 0) {
        *step = HASKOIN_INDEXER_SPAWN_PIPE;
        *failure = errno;
        close(input);
        close(output);
        return -1;
    }
    report[0] = above_streams(report[0]);
    report[1] = above_streams(report[1]);
    if (report[0] < 0 || report[1] < 0) {
        *step = HASKOIN_INDEXER_SPAWN_PIPE;
        *failure = errno;
        close(input);
        close(output);
        close(report[0]);
        close(report[1]);
        return -1;
    }

    /* 2. */
    pid_t parent = getpid();
    int blocked = pthread_sigmask(SIG_SETMASK, &all, &before);

    /* 3. */
    pid_t child = fork();
    if (child == 0) {
        /* 4. Some signals cannot be set (those that the C library keeps for
         * its threads): their action is not the program's to give. */
        for (int number = 1; number < NSIG; number++)
            if (number != SIGKILL && number != SIGSTOP)
                (void)sigaction(number, &initial, NULL);
        if (sigprocmask(SIG_SETMASK, &none, NULL) != 0)
            report_and_exit(report[1], HASKOIN_INDEXER_SPAWN_CHILD, errno);
        /* 5. */
        if (setsid() < 0)
            report_and_exit(report[1], HASKOIN_INDEXER_SPAWN_CHILD, errno);
        pause_ms(before_signal_ms);
        if (death_signal != 0) {
            /* 6. */
            if (prctl(PR_SET_PDEATHSIG, (unsigned long)death_signal) != 0)
                report_and_exit(report[1], HASKOIN_INDEXER_SPAWN_CHILD, errno);
            /* 7. */
            if (getppid() != parent)
                _exit(1);
        }
        /* 8. */
        if (dup2(input, 0) < 0 || dup2(output, 1) < 0 || dup2(output, 2) < 0)
            report_and_exit(report[1], HASKOIN_INDEXER_SPAWN_CHILD, errno);
        /* 9. */
        close_others(report[1], limit);
        pause_ms(before_exec_ms);
        /* 10. */
        execv(path, arguments);
        /* 11. */
        report_and_exit(report[1], HASKOIN_INDEXER_SPAWN_EXEC, errno);
    }
    int forked = errno;
    if (blocked == 0)
        pthread_sigmask(SIG_SETMASK, &before, NULL);

    /* 12. */
    close(input);
    close(output);
    close(report[1]);
    if (child < 0) {
        close(report[0]);
        *step = HASKOIN_INDEXER_SPAWN_FORK;
        *failure = forked;
        return -1;
    }
    int message[2] = {0, 0};
    size_t got = 0;
    for (;;) {
        ssize_t read_now = read(report[0], (char *)message + got, sizeof message - got);
        if (read_now > 0) {
            got += (size_t)read_now;
            if (got == sizeof message)
                break;
        } else if (read_now == 0 || errno != EINTR) {
            /* The end of the pipe, or a read that fails, which says
             * nothing of the child: the caller sees its end, if any */
            break;
        }
    }
    close(report[0]);
    if (got == 0)
        return child;
    int status;
    haskoin_indexer_wait(child, &status);
    *step = got == sizeof message ? message[0] : HASKOIN_INDEXER_SPAWN_CHILD;
    *failure = got == sizeof message ? message[1] : EIO;
    return -1;
}

int haskoin_indexer_wait(pid_t pid, int *status)
{
    for (;;) {
        if (waitpid(pid, status, 0) == pid)
            return 0;
        if (errno != EINTR)
            return -1;
    }
}
