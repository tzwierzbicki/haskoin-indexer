/*
 * The start of the node that haskoin-indexer runs.
 * haskoin_indexer_spawn.h says why, the order of the calls, and how to
 * use it.
 */

#define _GNU_SOURCE

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <linux/audit.h>
#include <linux/filter.h>
#include <linux/seccomp.h>
#include <pthread.h>
#include <signal.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/prctl.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/stat.h>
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

/* Two numbers into a pipe, again after a signal */
static void tell(int pipe_end, int first, int second)
{
    int message[2] = {first, second};
    ssize_t written;
    do
        written = write(pipe_end, message, sizeof message);
    while (written < 0 && errno == EINTR);
}

/* In the child: the step and errno into the pipe, then the end. */
static void report_and_exit(int report, int step, int error)
{
    tell(report, step, error);
    _exit(127);
}

/* The size of a message of tell */
#define MESSAGE (2 * sizeof(int))

/* Two numbers out of a pipe: the bytes read, MESSAGE for both, fewer at
 * its end or on a failure */
static size_t heard(int pipe_end, int message[2])
{
    size_t got = 0;
    while (got < MESSAGE) {
        ssize_t read_now = read(pipe_end, (char *)message + got, MESSAGE - got);
        if (read_now > 0)
            got += (size_t)read_now;
        else if (read_now == 0 || errno != EINTR)
            break;
    }
    return got;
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

/*
 * Landlock, with its numbers and structures as the kernel's ABI fixes
 * them, so that a system whose headers are older than its kernel still
 * confines.
 */
#if defined(__NR_landlock_create_ruleset)
#define HAVE_LANDLOCK 1
#define LANDLOCK_CREATE __NR_landlock_create_ruleset
#define LANDLOCK_ADD __NR_landlock_add_rule
#define LANDLOCK_RESTRICT __NR_landlock_restrict_self
#elif defined(__x86_64__) || defined(__aarch64__) || (defined(__riscv) && __riscv_xlen == 64)
/* The numbers of the table that these processors share, since Linux 5.13 */
#define HAVE_LANDLOCK 1
#define LANDLOCK_CREATE 444
#define LANDLOCK_ADD 445
#define LANDLOCK_RESTRICT 446
#else
/* No number known: every call answers ENOSYS, as a kernel without
 * Landlock */
#define LANDLOCK_CREATE 0
#define LANDLOCK_ADD 0
#define LANDLOCK_RESTRICT 0
#endif

#define FS_EXECUTE (1ULL << 0)
#define FS_WRITE_FILE (1ULL << 1)
#define FS_READ_FILE (1ULL << 2)
#define FS_READ_DIR (1ULL << 3)
#define FS_REMOVE_DIR (1ULL << 4)
#define FS_REMOVE_FILE (1ULL << 5)
#define FS_MAKE_CHAR (1ULL << 6)
#define FS_MAKE_DIR (1ULL << 7)
#define FS_MAKE_REG (1ULL << 8)
#define FS_MAKE_SOCK (1ULL << 9)
#define FS_MAKE_FIFO (1ULL << 10)
#define FS_MAKE_BLOCK (1ULL << 11)
#define FS_MAKE_SYM (1ULL << 12)
/* ABI 2 */
#define FS_REFER (1ULL << 13)
/* ABI 3 */
#define FS_TRUNCATE (1ULL << 14)
/* ABI 5 */
#define FS_IOCTL_DEV (1ULL << 15)
/* ABI 9: a connection to a Unix socket that has a path. Not in the
 * headers of Linux 7.0, the last kernel that this was run on: the next
 * bit, since the documentation of ABI 9 to 12 adds no other right of
 * files. A kernel that does not know the bit refuses the ruleset, which
 * is then made without it (make_ruleset): the filter still refuses the
 * sockets. */
#define FS_RESOLVE_UNIX (1ULL << 16)
/* ABI 6 */
#define SCOPE_ABSTRACT_UNIX_SOCKET (1ULL << 0)
#define SCOPE_SIGNAL (1ULL << 1)

#define CREATE_RULESET_VERSION (1U << 0)
#define RULE_PATH_BENEATH 1

/* The rights that a rule may give a file, not a folder */
#define FILE_RIGHTS (FS_EXECUTE | FS_WRITE_FILE | FS_READ_FILE | FS_TRUNCATE | FS_IOCTL_DEV)

/* The attributes of a ruleset: always the three fields of ABI 6, which a
 * kernel of an earlier ABI takes while the fields that it does not know
 * are 0 */
struct ruleset_attr {
    uint64_t handled_access_fs;
    uint64_t handled_access_net;
    uint64_t scoped;
};

struct path_beneath_attr {
    uint64_t allowed_access;
    int32_t parent_fd;
} __attribute__((packed));

static long landlock_call(long number, long first, long second, long third)
{
#ifdef HAVE_LANDLOCK
    return syscall(number, first, second, third);
#else
    (void)number, (void)first, (void)second, (void)third;
    errno = ENOSYS;
    return -1;
#endif
}

/* The Landlock ABI of the kernel, or -1 with errno */
static int landlock_abi(void)
{
    return (int)landlock_call(LANDLOCK_CREATE, 0, 0, CREATE_RULESET_VERSION);
}

/* The rights of files that a ruleset of an ABI handles: all that the ABI
 * knows. A right that a ruleset does not handle is not restricted. */
static uint64_t handled_of(int abi)
{
    uint64_t rights = (FS_MAKE_SYM << 1) - 1;
    if (abi >= 2)
        rights |= FS_REFER;
    if (abi >= 3)
        rights |= FS_TRUNCATE;
    if (abi >= 5)
        rights |= FS_IOCTL_DEV;
    if (abi >= 9)
        rights |= FS_RESOLVE_UNIX;
    return rights;
}

/*
 * A ruleset of an ABI, which handles every right of files that it knows,
 * and, from ABI 6, scopes the signals and the abstract Unix sockets to the
 * child and what it starts. Its descriptor, close-on-exec, and the rights
 * that it handles in "handled"; or -1 with errno.
 */
static int make_ruleset(int abi, uint64_t *handled)
{
    struct ruleset_attr attr = {handled_of(abi), 0, abi >= 6 ? SCOPE_ABSTRACT_UNIX_SOCKET | SCOPE_SIGNAL : 0};
    int ruleset = (int)landlock_call(LANDLOCK_CREATE, (long)&attr, sizeof attr, 0);
    if (ruleset < 0 && errno == EINVAL && (attr.handled_access_fs & FS_RESOLVE_UNIX)) {
        /* See FS_RESOLVE_UNIX */
        attr.handled_access_fs &= ~FS_RESOLVE_UNIX;
        ruleset = (int)landlock_call(LANDLOCK_CREATE, (long)&attr, sizeof attr, 0);
    }
    *handled = attr.handled_access_fs;
    return above_streams(ruleset);
}

/* The rights of a kind of path, for a folder or a file */
static uint64_t rights_of(int reach, int folder)
{
    uint64_t read = FS_READ_FILE | FS_READ_DIR;
    uint64_t rights = 0;
    if (reach == HASKOIN_INDEXER_READ)
        rights = read;
    else if (reach == HASKOIN_INDEXER_READ_RUN)
        rights = read | FS_EXECUTE;
    else if (reach == HASKOIN_INDEXER_READ_WRITE)
        rights = read | FS_WRITE_FILE | FS_TRUNCATE | FS_REMOVE_DIR | FS_REMOVE_FILE | FS_MAKE_DIR | FS_MAKE_REG |
                 FS_MAKE_SOCK | FS_MAKE_FIFO | FS_MAKE_SYM | FS_REFER;
    return folder ? rights : rights & FILE_RIGHTS;
}

/*
 * The rule of a path added to a ruleset: 0, or -1 with errno. A path that
 * is not there is left out, as a folder of the system that another layout
 * does not have: the child cannot reach it either.
 */
static int add_path(int ruleset, uint64_t handled, const char *path, int reach)
{
    int fd = open(path, O_PATH | O_CLOEXEC);
    if (fd < 0)
        return errno == ENOENT || errno == ENOTDIR ? 0 : -1;
    struct stat status;
    int result = fstat(fd, &status);
    if (result == 0) {
        struct path_beneath_attr rule = {rights_of(reach, S_ISDIR(status.st_mode)) & handled, fd};
        if (rule.allowed_access != 0)
            result = (int)landlock_call(LANDLOCK_ADD, ruleset, RULE_PATH_BENEATH, (long)&rule);
    }
    int saved = errno;
    close(fd);
    errno = saved;
    return result;
}

/*
 * The filter of system calls, for the processors whose numbers this file
 * knows. On another, the build works and the child is confined by
 * Landlock alone: haskoin_indexer_probe says that there is no filter.
 */
#if defined(__x86_64__) && defined(AUDIT_ARCH_X86_64)
#define FILTER_ARCH AUDIT_ARCH_X86_64
#elif defined(__aarch64__) && defined(AUDIT_ARCH_AARCH64) && defined(__AARCH64EL__)
#define FILTER_ARCH AUDIT_ARCH_AARCH64
#elif defined(__riscv) && __riscv_xlen == 64 && defined(AUDIT_ARCH_RISCV64)
#define FILTER_ARCH AUDIT_ARCH_RISCV64
#endif

#ifdef FILTER_ARCH
#ifndef __NR_io_uring_setup
/* The same on the three processors, since Linux 5.1 */
#define __NR_io_uring_setup 425
#endif
#ifndef SECCOMP_FILTER_FLAG_SPEC_ALLOW
#define SECCOMP_FILTER_FLAG_SPEC_ALLOW (1UL << 2)
#endif
#ifndef SYS_seccomp
#define SYS_seccomp __NR_seccomp
#endif

/* The low 32 bits of the first argument, which is an int: the kernel
 * reads those only, whatever the high bits hold. The three processors are
 * little-endian. */
#define FIRST_ARGUMENT offsetof(struct seccomp_data, args[0])

/*
 * The filter refuses, with an error that a program survives:
 *
 * - every call of another table of calls than this processor's own, as
 *   those of 32-bit programs (int 0x80 on x86-64) and, on x86-64, those
 *   of x32: the numbers below are this table's. A node makes none;
 * - socket(AF_UNIX, ...), with EACCES: Landlock up to ABI 8 lets a socket
 *   reach the services of the user's session. socketpair stays: its two
 *   ends are connected to each other only, and reach no other process;
 * - io_uring_setup, with ENOSYS, as a kernel without io_uring: a ring
 *   makes sockets without the call socket (IORING_OP_SOCKET).
 */
static struct sock_filter unix_filter[] = {
    BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, arch)),
    BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, FILTER_ARCH, 1, 0),
    BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | ENOSYS),
    BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, nr)),
#ifdef __x86_64__
    /* __X32_SYSCALL_BIT */
    BPF_JUMP(BPF_JMP | BPF_JGE | BPF_K, 0x40000000U, 0, 1),
    BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | ENOSYS),
#endif
    BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, __NR_io_uring_setup, 0, 1),
    BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | ENOSYS),
    BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, __NR_socket, 0, 3),
    BPF_STMT(BPF_LD | BPF_W | BPF_ABS, FIRST_ARGUMENT),
    BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, AF_UNIX, 0, 1),
    BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | EACCES),
    BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW),
};
#endif

/*
 * The filter set on the calling thread: 0, or -1 with errno (ENOSYS
 * without a filter for this processor). With SPEC_ALLOW: a filter would
 * otherwise turn on the mitigation of speculative store bypass for the
 * process on some kernels (before Linux 5.16 on x86), which costs a node
 * speed and which it does not have today.
 */
static int set_filter(void)
{
#ifdef FILTER_ARCH
    struct sock_fprog program = {(unsigned short)(sizeof unix_filter / sizeof unix_filter[0]), unix_filter};
    return (int)syscall(SYS_seccomp, SECCOMP_SET_MODE_FILTER, SECCOMP_FILTER_FLAG_SPEC_ALLOW, &program);
#else
    errno = ENOSYS;
    return -1;
#endif
}

/* Step 9 in the child: no new privileges, the ruleset, the filter */
static void confine(int report, int ruleset, int filter)
{
    if (prctl(PR_SET_NO_NEW_PRIVS, 1L, 0L, 0L, 0L) != 0)
        report_and_exit(report, HASKOIN_INDEXER_SPAWN_PRIVILEGES, errno);
    if (ruleset >= 0 && landlock_call(LANDLOCK_RESTRICT, ruleset, 0, 0) != 0)
        report_and_exit(report, HASKOIN_INDEXER_SPAWN_RESTRICT, errno);
    if (filter && set_filter() != 0)
        report_and_exit(report, HASKOIN_INDEXER_SPAWN_FILTER, errno);
}

/* The longest wait of step 14, in milliseconds */
#define ARGUMENTS_WAIT_MS 10000

/* 14. Until /proc gives the arguments of the child, or the child has
 * ended: haskoin_indexer_spawn.h says why. */
static void await_arguments(pid_t child)
{
    char path[32];
    snprintf(path, sizeof path, "/proc/%d/cmdline", (int)child);
    for (int waited = 0; waited < ARGUMENTS_WAIT_MS; waited++) {
        int fd = open(path, O_RDONLY | O_CLOEXEC);
        if (fd < 0)
            return;
        char byte;
        ssize_t got;
        do
            got = read(fd, &byte, 1);
        while (got < 0 && errno == EINTR);
        close(fd);
        if (got != 0)
            return;
        /* An empty answer is also that of a zombie */
        siginfo_t ended;
        memset(&ended, 0, sizeof ended);
        if (waitid(P_PID, (id_t)child, &ended, WEXITED | WNOHANG | WNOWAIT) != 0 || ended.si_pid == child)
            return;
        pause_ms(1);
    }
}

pid_t haskoin_indexer_spawn(const char *path, char *const arguments[], const char *errors, int death_signal,
                            int abi, int filter, int count, char *const paths[], const int reaches[],
                            int *step, int *failure, int *which)
{
    return haskoin_indexer_spawn_paused(path, arguments, errors, death_signal, abi, filter, count, paths, reaches, 0,
                                        0, 0, step, failure, which);
}

pid_t haskoin_indexer_spawn_paused(const char *path, char *const arguments[], const char *errors,
                                   int death_signal, int abi, int filter, int count, char *const paths[],
                                   const int reaches[], unsigned before_signal_ms, unsigned before_exec_ms,
                                   unsigned before_arguments_ms, int *step, int *failure, int *which)
{
    /* 1. Everything that the child needs, made before fork */
    *which = -1;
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

    int ruleset = -1;
    if (abi > 0) {
        uint64_t handled;
        ruleset = make_ruleset(abi, &handled);
        if (ruleset < 0) {
            *step = HASKOIN_INDEXER_SPAWN_RULESET;
            *failure = errno;
            return -1;
        }
        for (int i = 0; i < count; i++)
            if (add_path(ruleset, handled, paths[i], reaches[i]) != 0) {
                *step = HASKOIN_INDEXER_SPAWN_RULE;
                *failure = errno;
                *which = i;
                close(ruleset);
                return -1;
            }
    }
    int input = above_streams(open("/dev/null", O_RDONLY | O_CLOEXEC));
    if (input < 0) {
        *step = HASKOIN_INDEXER_SPAWN_NULL;
        *failure = errno;
        close(ruleset);
        return -1;
    }
    int output = above_streams(open(errors, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC | O_NOCTTY, 0666));
    if (output < 0) {
        *step = HASKOIN_INDEXER_SPAWN_ERRORS;
        *failure = errno;
        close(ruleset);
        close(input);
        return -1;
    }
    int report[2];
    if (pipe2(report, O_CLOEXEC) != 0) {
        *step = HASKOIN_INDEXER_SPAWN_PIPE;
        *failure = errno;
        close(ruleset);
        close(input);
        close(output);
        return -1;
    }
    report[0] = above_streams(report[0]);
    report[1] = above_streams(report[1]);
    if (report[0] < 0 || report[1] < 0) {
        *step = HASKOIN_INDEXER_SPAWN_PIPE;
        *failure = errno;
        close(ruleset);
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
        if (ruleset >= 0 || filter)
            confine(report[1], ruleset, filter);
        /* 10. */
        close_others(report[1], limit);
        pause_ms(before_exec_ms);
        /* 11. */
        execv(path, arguments);
        /* 12. */
        report_and_exit(report[1], HASKOIN_INDEXER_SPAWN_EXEC, errno);
    }
    int forked = errno;
    if (blocked == 0)
        pthread_sigmask(SIG_SETMASK, &before, NULL);

    /* 13. */
    close(ruleset);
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
    /* The end of the pipe, or a read that fails, says nothing of the
     * child: the caller sees its end, if any */
    size_t got = heard(report[0], message);
    close(report[0]);
    if (got == 0) {
        pause_ms(before_arguments_ms);
        await_arguments(child);
        return child;
    }
    int status;
    haskoin_indexer_wait(child, &status);
    *step = got == MESSAGE ? message[0] : HASKOIN_INDEXER_SPAWN_CHILD;
    *failure = got == MESSAGE ? message[1] : EIO;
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

/* What the child of the probe says before a call: its result follows */
#define PENDING INT_MIN

/*
 * The child of the probe: each call of the confinement, said into the
 * pipe before it is made, then its result (a value, or minus errno). Its
 * signals stay blocked from the fork: no handler of the program runs.
 */
static void probe_child(int report)
{
    tell(report, HASKOIN_INDEXER_SPAWN_QUERY, PENDING);
    int abi = landlock_abi();
    tell(report, HASKOIN_INDEXER_SPAWN_QUERY, abi < 0 ? -errno : abi);
    if (abi <= 0)
        _exit(0);
    uint64_t handled;
    tell(report, HASKOIN_INDEXER_SPAWN_RULESET, PENDING);
    int ruleset = make_ruleset(abi, &handled);
    tell(report, HASKOIN_INDEXER_SPAWN_RULESET, ruleset < 0 ? -errno : 0);
    if (ruleset < 0)
        _exit(0);
    tell(report, HASKOIN_INDEXER_SPAWN_PRIVILEGES, PENDING);
    int result = prctl(PR_SET_NO_NEW_PRIVS, 1L, 0L, 0L, 0L);
    tell(report, HASKOIN_INDEXER_SPAWN_PRIVILEGES, result < 0 ? -errno : 0);
    if (result < 0)
        _exit(0);
    tell(report, HASKOIN_INDEXER_SPAWN_RESTRICT, PENDING);
    result = (int)landlock_call(LANDLOCK_RESTRICT, ruleset, 0, 0);
    tell(report, HASKOIN_INDEXER_SPAWN_RESTRICT, result < 0 ? -errno : 0);
    if (result < 0)
        _exit(0);
#ifdef FILTER_ARCH
    tell(report, HASKOIN_INDEXER_SPAWN_FILTER, PENDING);
    result = set_filter();
    tell(report, HASKOIN_INDEXER_SPAWN_FILTER, result < 0 ? -errno : 0);
#endif
    _exit(0);
}

int haskoin_indexer_probe(int *abi, int *filter, int *step, int *failure, int *signal)
{
    *abi = 0;
#ifdef FILTER_ARCH
    *filter = 1;
#else
    *filter = 0;
#endif
    *step = 0;
    *failure = 0;
    *signal = 0;
    int report[2];
    if (pipe2(report, O_CLOEXEC) != 0)
        return -1;
    sigset_t all, before;
    sigfillset(&all);
    int blocked = pthread_sigmask(SIG_SETMASK, &all, &before);
    pid_t child = fork();
    if (child == 0) {
        close(report[0]);
        probe_child(report[1]);
    }
    int forked = errno;
    if (blocked == 0)
        pthread_sigmask(SIG_SETMASK, &before, NULL);
    close(report[1]);
    if (child < 0) {
        close(report[0]);
        errno = forked;
        return -1;
    }
    int message[2], pending = 0;
    while (heard(report[0], message) == MESSAGE) {
        if (message[1] == PENDING) {
            pending = message[0];
            continue;
        }
        pending = 0;
        if (message[0] == HASKOIN_INDEXER_SPAWN_QUERY && message[1] >= 0)
            *abi = message[1];
        else if (message[1] < 0) {
            *step = message[0];
            *failure = -message[1];
        }
    }
    close(report[0]);
    int status = 0;
    if (haskoin_indexer_wait(child, &status) == 0 && WIFSIGNALED(status)) {
        *signal = WTERMSIG(status);
        *step = pending;
    }
    return 0;
}
