/*
 * A check of the start of the node, for run.sh, which compiles it with
 * the address and undefined-behaviour sanitizers.
 *
 * The program of the child is this check itself, run again: with the
 * argument "report" it writes what it inherited (the signals that it
 * ignores, those that it blocks, its descriptors, its standard input),
 * with "linger" it waits until a signal ends it, and with "try" it tries
 * what a confined node must not do, and writes what the system answered.
 * A parent that is killed is a helper process, a copy of the check. The
 * check is a subreaper, so an orphan of a killed helper becomes its own
 * child: the check sees how it ended, and the orphan's new parent is not
 * process 1.
 *
 * What must hold:
 *
 * - the arguments reach the program, and its output and its errors go
 *   to the errors file, truncated first, with nothing on its input;
 * - a program that cannot run is reported with the step and the errno,
 *   and leaves no child;
 * - the start answers once /proc gives the arguments of the program, and
 *   at once for a program that has ended, whose end it leaves to the wait;
 * - the child ignores no signal, blocks none, and has the descriptors 0,
 *   1 and 2 only, with /dev/null as input, even when the parent ignores
 *   one, blocks one, holds a descriptor that is not close-on-exec, and
 *   has its standard input closed; confined, too: the ruleset does not
 *   leak;
 * - with the death signal: the child ends by SIGTERM when its parent is
 *   killed after the exec, and also in the moment before the exec while
 *   the parent catches SIGTERM; a child whose parent ended before the
 *   signal was set ends with status 1; confined, the first holds too;
 * - without it, the child outlives its parent;
 * - confined, on the ABI of the kernel and on ABI 1: the child writes,
 *   reads and renames in its folder, and is refused a read and a write
 *   outside; it may not signal a process outside (ABI 6 and later); a
 *   path of the rule that is not there is left out, and one that cannot
 *   be opened stops the start with its step, its errno and its index;
 * - a rule made for ABI 9 loads on a kernel that does not know its right
 *   of Unix sockets, without that right;
 * - with the filter: the child may not make a Unix socket (EACCES), so
 *   may not connect to one outside, may make a socket of the network and
 *   a pair of connected Unix sockets, and may not set up io_uring
 *   (ENOSYS), nor make a call of x32 or of the 32-bit table (ENOSYS);
 * - the probe, from a helper under a filter of system calls that stands
 *   for a container: Landlock is not given when the filter refuses the
 *   question (ENOSYS, EPERM), or ends the process that asks it (SIGSYS),
 *   and the helper lives on; a refusal of a later call (restrict_self,
 *   the filter) is told with its step.
 *
 * On a kernel without Landlock, the checks of the confinement say so and
 * pass: they need one. On a kernel before ABI 9, the check of
 * LANDLOCK_ACCESS_FS_RESOLVE_UNIX says that it did not run.
 *
 * Prints what failed and the count of failures, and exits with 0 when
 * there is none.
 */

#define _GNU_SOURCE

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/audit.h>
#include <linux/filter.h>
#include <linux/seccomp.h>
#include <signal.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/prctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#include "haskoin_indexer_spawn.h"

static int failures = 0;
static char self[4096];
static char folder[4096];
/* The Landlock ABI of the kernel, from the probe: 0 for none */
static int kernel_abi = 0;
static int filter_built = 0;

static void check(int holds, const char *what)
{
    if (!holds) {
        printf("FAIL %s\n", what);
        failures++;
    }
}

static void sleep_ms(long ms)
{
    struct timespec left = {ms / 1000, (ms % 1000) * 1000000L};
    while (nanosleep(&left, &left) != 0 && errno == EINTR) {
    }
}

/* The path of a file of the scratch folder. A ring of buffers: a call
 * such as start(in_folder("plain"), ..., in_folder("plain.err")) gets two
 * paths, not one buffer twice. A path kept longer is copied. */
static char *in_folder(const char *name)
{
    static char paths[8][8192];
    static int next = 0;
    char *path = paths[next];
    next = (next + 1) % 8;
    snprintf(path, sizeof paths[0], "%s/%s", folder, name);
    return path;
}

static void write_file(const char *path, const char *text)
{
    FILE *file = fopen(path, "w");
    if (file) {
        fputs(text, file);
        fclose(file);
    }
}

/* The content of a small file, or "" */
static const char *read_file(const char *path)
{
    static char text[4096];
    text[0] = 0;
    FILE *file = fopen(path, "r");
    if (file) {
        size_t size = fread(text, 1, sizeof text - 1, file);
        text[size] = 0;
        fclose(file);
    }
    return text;
}

/* The status of a child within so many milliseconds, or -1 when it still
 * runs then. Any child for pid -1. */
static int end_within(pid_t pid, long ms, pid_t *which)
{
    for (long waited = 0; waited <= ms; waited += 10) {
        int status;
        pid_t ended = waitpid(pid, &status, WNOHANG);
        if (ended > 0) {
            if (which)
                *which = ended;
            return status;
        }
        sleep_ms(10);
    }
    return -1;
}

static int by_sigterm(int status) { return status != -1 && WIFSIGNALED(status) && WTERMSIG(status) == SIGTERM; }

/* After a failed case: every child of the check that runs on, an orphan
 * that it adopted included, killed and reaped */
static void stop_children(void)
{
    DIR *listing = opendir("/proc");
    struct dirent *entry;
    while (listing && (entry = readdir(listing)) != NULL) {
        char path[300];
        snprintf(path, sizeof path, "/proc/%s/stat", entry->d_name);
        FILE *file = entry->d_name[0] >= '1' && entry->d_name[0] <= '9' ? fopen(path, "r") : NULL;
        int pid = 0, parent = 0;
        /* pid (name) state ppid: the name may hold spaces, not ')' here */
        if (file && fscanf(file, "%d (%*[^)]) %*c %d", &pid, &parent) == 2 && parent == getpid()) {
            kill(pid, SIGKILL);
            waitpid(pid, NULL, 0);
        }
        if (file)
            fclose(file);
    }
    if (listing)
        closedir(listing);
}

/*
 * A rule for this check as a node: its folder "node" to write; to read
 * and run, this program and the folders of the system that its
 * sanitizers load from; /etc, /proc and /sys to read, which the
 * sanitizers read at their start; /dev/null. A real node gets no /proc.
 */
static char *rule_paths[16];
static int rule_reaches[16];
static int rule_count;

static void make_rule(void)
{
    static char node[8192], missing[8192];
    snprintf(node, sizeof node, "%s/node", folder);
    snprintf(missing, sizeof missing, "%s/not-there", folder);
    char *paths[] = {node, self, "/usr", "/lib", "/lib64", "/bin", "/etc", "/proc", "/sys", "/dev/null",
                           missing};
    int reaches[] = {HASKOIN_INDEXER_READ_WRITE, HASKOIN_INDEXER_READ_RUN, HASKOIN_INDEXER_READ_RUN,
                     HASKOIN_INDEXER_READ_RUN,   HASKOIN_INDEXER_READ_RUN, HASKOIN_INDEXER_READ_RUN,
                     HASKOIN_INDEXER_READ,       HASKOIN_INDEXER_READ,     HASKOIN_INDEXER_READ,
                     HASKOIN_INDEXER_READ_WRITE, HASKOIN_INDEXER_READ};
    rule_count = (int)(sizeof paths / sizeof paths[0]);
    for (int i = 0; i < rule_count; i++) {
        rule_paths[i] = paths[i];
        rule_reaches[i] = reaches[i];
    }
}

/* An unconfined start, as the checks of the start had it */
static pid_t start(const char *path, char *const arguments[], const char *errors, int death_signal, int *step,
                   int *failure)
{
    int which;
    return haskoin_indexer_spawn(path, arguments, errors, death_signal, 0, 0, 0, NULL, NULL, step, failure, &which);
}

/* The errno as its name, for what a confined child writes */
static const char *named(int error)
{
    switch (error) {
    case 0:
        return "ok";
    case EACCES:
        return "EACCES";
    case EPERM:
        return "EPERM";
    case ENOSYS:
        return "ENOSYS";
    case EXDEV:
        return "EXDEV";
    case ENOENT:
        return "ENOENT";
    default:
        return "other";
    }
}

static int error_of(long result) { return result < 0 ? errno : 0; }

/* The 32-bit table's getpid through int 0x80, in a grandchild: "ENOSYS",
 * "none" when the kernel has no 32-bit entry (the grandchild ends by
 * SIGSEGV), or "ran" */
static const char *thirty_two_bits(void)
{
#ifdef __x86_64__
    pid_t pid = fork();
    if (pid == 0) {
        long result = 20; /* getpid of the 32-bit table */
        /* The kernel clears r8 to r11 on this entry */
        __asm__ volatile("int $0x80" : "+a"(result) : : "r8", "r9", "r10", "r11", "memory");
        _exit(result == -ENOSYS ? 0 : 1);
    }
    int status;
    waitpid(pid, &status, 0);
    if (WIFSIGNALED(status))
        return "none";
    return WEXITSTATUS(status) == 0 ? "ENOSYS" : "ran";
#else
    return "none";
#endif
}

/*
 * The child of the argument "try": what a confined node must not do, and
 * what it must still do. Each line names a try and what the system said.
 */
static int try_all(const char *node, const char *outside, const char *socket_path)
{
    char path[8192], other[8192];
    snprintf(path, sizeof path, "%s/inside", node);
    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    printf("write inside: %s\n", named(error_of(fd)));
    if (fd >= 0)
        close(fd);
    fd = open(path, O_RDONLY);
    printf("read inside: %s\n", named(error_of(fd)));
    if (fd >= 0)
        close(fd);
    snprintf(other, sizeof other, "%s/renamed", node);
    printf("rename inside: %s\n", named(error_of(rename(path, other))));
    snprintf(path, sizeof path, "%s/sub", node);
    mkdir(path, 0755);
    snprintf(path, sizeof path, "%s/sub/moved", node);
    printf("rename across: %s\n", named(error_of(rename(other, path))));
    fd = open(outside, O_RDONLY);
    printf("read outside: %s\n", named(error_of(fd)));
    if (fd >= 0)
        close(fd);
    snprintf(path, sizeof path, "%s.new", outside);
    fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    printf("write outside: %s\n", named(error_of(fd)));
    if (fd >= 0)
        close(fd);
    printf("signal outside: %s\n", named(error_of(kill(getppid(), SIGURG))));
    int unix_socket = socket(AF_UNIX, SOCK_STREAM, 0);
    printf("unix socket: %s\n", named(error_of(unix_socket)));
    if (unix_socket >= 0) {
        struct sockaddr_un address;
        memset(&address, 0, sizeof address);
        address.sun_family = AF_UNIX;
        snprintf(address.sun_path, sizeof address.sun_path, "%s", socket_path);
        printf("unix connect: %s\n", named(error_of(connect(unix_socket, (struct sockaddr *)&address, sizeof address))));
        close(unix_socket);
    }
    int network = socket(AF_INET, SOCK_STREAM, 0);
    printf("network socket: %s\n", named(error_of(network)));
    if (network >= 0)
        close(network);
    int pair[2];
    int paired = socketpair(AF_UNIX, SOCK_STREAM, 0, pair);
    printf("unix pair: %s\n", named(error_of(paired)));
    if (paired == 0) {
        close(pair[0]);
        close(pair[1]);
    }
#ifdef SYS_io_uring_setup
    char parameters[120];
    memset(parameters, 0, sizeof parameters);
    long ring = syscall(SYS_io_uring_setup, 1, parameters);
    printf("io_uring: %s\n", named(error_of(ring)));
    if (ring >= 0)
        close((int)ring);
#endif
#ifdef __x86_64__
    printf("x32 call: %s\n", named(error_of(syscall(0x40000000L | SYS_getpid))));
#endif
    printf("32-bit call: %s\n", thirty_two_bits());
    return 0;
}

/* The child of the argument "report": what it inherited, on its output */
static int report(void)
{
    printf("ignored:");
    sigset_t blocked;
    sigprocmask(SIG_BLOCK, NULL, &blocked);
    for (int number = 1; number < NSIG; number++) {
        struct sigaction action;
        if (sigaction(number, NULL, &action) == 0 && action.sa_handler == SIG_IGN)
            printf(" %d", number);
    }
    printf("\nblocked:");
    for (int number = 1; number < NSIG; number++)
        if (sigismember(&blocked, number) == 1)
            printf(" %d", number);
    printf("\ndescriptors:");
    DIR *listing = opendir("/proc/self/fd");
    int own = listing ? dirfd(listing) : -1;
    int found[64], count = 0;
    struct dirent *entry;
    while (listing && (entry = readdir(listing)) != NULL && count < 64) {
        if (entry->d_name[0] < '0' || entry->d_name[0] > '9')
            continue;
        int fd = atoi(entry->d_name);
        if (fd != own)
            found[count++] = fd;
    }
    if (listing)
        closedir(listing);
    for (int i = 0; i < count; i++)
        for (int j = i + 1; j < count; j++)
            if (found[j] < found[i]) {
                int kept = found[i];
                found[i] = found[j];
                found[j] = kept;
            }
    for (int i = 0; i < count; i++)
        printf(" %d", found[i]);
    struct stat input, null;
    int is_null = fstat(0, &input) == 0 && stat("/dev/null", &null) == 0 && S_ISCHR(input.st_mode) &&
                  input.st_rdev == null.st_rdev;
    printf("\ninput: %s\n", is_null ? "/dev/null" : "other");
    return 0;
}

static void caught(int number) { (void)number; }

/*
 * A helper that stands for the indexer: it catches SIGTERM, as GHC's
 * runtime does under the handlers of the program, starts the child
 * "linger", confined at an ABI or not (0), writes its pid into the pipe,
 * and waits to be killed.
 */
static pid_t helper(int death_signal, int abi, unsigned before_signal_ms, unsigned before_exec_ms, int *pid_pipe)
{
    int ends[2];
    if (pipe(ends) != 0)
        return -1;
    pid_t pid = fork();
    if (pid == 0) {
        close(ends[0]);
        struct sigaction action;
        memset(&action, 0, sizeof action);
        action.sa_handler = caught;
        sigaction(SIGTERM, &action, NULL);
        char *const arguments[] = {self, "linger", NULL};
        int step = 0, failure = 0, which;
        pid_t child = haskoin_indexer_spawn_paused(
            self, arguments, in_folder("helper.err"), death_signal, abi, abi > 0 && filter_built, abi > 0 ? rule_count : 0,
            rule_paths, rule_reaches, before_signal_ms, before_exec_ms, 0, &step, &failure, &which);
        if (write(ends[1], &child, sizeof child) != sizeof child)
            _exit(2);
        for (;;)
            pause();
    }
    close(ends[1]);
    *pid_pipe = ends[0];
    return pid;
}

/* Kills a helper and reaps it */
static void kill_helper(pid_t helper_pid)
{
    kill(helper_pid, SIGKILL);
    waitpid(helper_pid, NULL, 0);
}

static void runs_the_program(void)
{
    char *const arguments[] = {"sh", "-c", "echo out; echo err >&2; cat; exit 7", NULL};
    write_file(in_folder("run.err"), "a longer text from before, which the start truncates\n");
    int step = 0, failure = 0;
    pid_t pid = start("/bin/sh", arguments, in_folder("run.err"), 0, &step, &failure);
    check(pid > 0, "a program that runs is started");
    int status = 0;
    check(pid > 0 && haskoin_indexer_wait(pid, &status) == 0 && WIFEXITED(status) && WEXITSTATUS(status) == 7,
          "the program gets its arguments, and its end is waited for");
    check(strcmp(read_file(in_folder("run.err")), "out\nerr\n") == 0,
          "the output and the errors go to the errors file, truncated, and the input is empty");
}

static void reports_failures(void)
{
    char *const arguments[] = {"program", NULL};
    int step = 0, failure = 0;
    pid_t pid = start("/a/path/that/is/not/there", arguments, in_folder("missing.err"), SIGTERM, &step, &failure);
    check(pid == -1 && step == HASKOIN_INDEXER_SPAWN_EXEC && failure == ENOENT,
          "a program that is not there is reported by exec with ENOENT");
    check(waitpid(-1, NULL, WNOHANG) == -1 && errno == ECHILD, "the child of a failed exec is reaped");
    write_file(in_folder("plain"), "not a program\n");
    chmod(in_folder("plain"), 0644);
    pid = start(in_folder("plain"), arguments, in_folder("plain.err"), 0, &step, &failure);
    check(pid == -1 && step == HASKOIN_INDEXER_SPAWN_EXEC && failure == EACCES,
          "a file that may not run is reported by exec with EACCES");
    pid = start("/bin/sh", arguments, in_folder("no/folder/errors"), 0, &step, &failure);
    check(pid == -1 && step == HASKOIN_INDEXER_SPAWN_ERRORS && failure == ENOENT,
          "an errors file that cannot be made is reported before any child");
    check(waitpid(-1, NULL, WNOHANG) == -1 && errno == ECHILD, "no child is left by a failure before fork");
}

/* The arguments of a process as /proc gives them, into "text": their
 * length, 0 for none, -1 when /proc cannot be read */
static ssize_t arguments_of(pid_t pid, char *text, size_t size)
{
    char path[64];
    snprintf(path, sizeof path, "/proc/%d/cmdline", (int)pid);
    int fd = open(path, O_RDONLY);
    if (fd < 0)
        return -1;
    ssize_t got = read(fd, text, size);
    close(fd);
    return got;
}

static void answers_with_the_arguments(void)
{
    /* The moment before the kernel sets up the arguments is short: 50
     * starts give it a chance to show */
    char *const arguments[] = {"spawn_check", "linger", NULL};
    /* "spawn_check" 11 bytes and "linger" 6, each ended by a zero: 19 */
    const char expected[] = "spawn_check\0linger";
    int shown = 0;
    for (int i = 0; i < 50; i++) {
        int step = 0, failure = 0;
        pid_t pid = start(self, arguments, in_folder("linger.err"), 0, &step, &failure);
        if (pid <= 0)
            break;
        char text[64];
        shown += arguments_of(pid, text, sizeof text) == 19 && memcmp(text, expected, 19) == 0;
        kill(pid, SIGTERM);
        int status;
        haskoin_indexer_wait(pid, &status);
    }
    check(shown == 50, "the start answers once /proc gives the arguments of the program, at 50 starts in 50");
}

static void answers_an_ended_program(void)
{
    char *const arguments[] = {"sh", "-c", "exit 3", NULL};
    int step = 0, failure = 0, which;
    struct timespec before, after;
    clock_gettime(CLOCK_MONOTONIC, &before);
    /* The parent pauses 300 ms before step 14: the program has ended by
     * then, and /proc gives no arguments of a zombie */
    pid_t pid = haskoin_indexer_spawn_paused("/bin/sh", arguments, in_folder("ended.err"), 0, 0, 0, 0, NULL, NULL, 0,
                                             0, 300, &step, &failure, &which);
    clock_gettime(CLOCK_MONOTONIC, &after);
    long ms = (after.tv_sec - before.tv_sec) * 1000 + (after.tv_nsec - before.tv_nsec) / 1000000;
    check(pid > 0 && ms < 5000, "a start whose program has ended answers without waiting 10 s for its arguments");
    int status = 0;
    check(pid > 0 && haskoin_indexer_wait(pid, &status) == 0 && WIFEXITED(status) && WEXITSTATUS(status) == 3,
          "a start whose program has ended leaves its end to the wait");
}

/* The report of a child started from a parent that ignores SIGUSR1,
 * blocks SIGUSR2, holds a descriptor open across exec, and has its
 * standard input closed; confined at an ABI, or not (0) */
static const char *report_of(int abi)
{
    struct sigaction ignore, before_usr1;
    memset(&ignore, 0, sizeof ignore);
    ignore.sa_handler = SIG_IGN;
    sigaction(SIGUSR1, &ignore, &before_usr1);
    sigset_t usr2, before_mask;
    sigemptyset(&usr2);
    sigaddset(&usr2, SIGUSR2);
    sigprocmask(SIG_BLOCK, &usr2, &before_mask);
    int leaked = open("/dev/null", O_RDONLY);
    int saved_input = dup(0);
    close(0);

    char *const arguments[] = {self, "report", NULL};
    int step = 0, failure = 0, which, status = 0;
    pid_t pid = haskoin_indexer_spawn(self, arguments, in_folder("node/report.err"), SIGTERM, abi,
                                      abi > 0 && filter_built, abi > 0 ? rule_count : 0, rule_paths, rule_reaches,
                                      &step, &failure, &which);

    dup2(saved_input, 0);
    close(saved_input);
    close(leaked);
    sigprocmask(SIG_SETMASK, &before_mask, NULL);
    sigaction(SIGUSR1, &before_usr1, NULL);

    check(pid > 0 && haskoin_indexer_wait(pid, &status) == 0 && WIFEXITED(status) && WEXITSTATUS(status) == 0,
          "the child that reports runs, from a parent whose standard input is closed");
    return read_file(in_folder("node/report.err"));
}

static void gives_a_clean_child(void)
{
    const char *said = report_of(0);
    check(strcmp(said, "ignored:\nblocked:\ndescriptors: 0 1 2\ninput: /dev/null\n") == 0,
          "the child ignores no signal, blocks none, and has the descriptors 0, 1 and 2, with /dev/null as input");
    if (strcmp(said, "ignored:\nblocked:\ndescriptors: 0 1 2\ninput: /dev/null\n") != 0)
        printf("the child said:\n%s", said);
}

static void ends_with_its_parent(int abi, const char *what)
{
    int pid_pipe;
    pid_t child = -1;
    pid_t parent = helper(SIGTERM, abi, 0, 0, &pid_pipe);
    check(read(pid_pipe, &child, sizeof child) == sizeof child && child > 0, "the helper starts the child");
    close(pid_pipe);
    kill_helper(parent);
    int status = child > 0 ? end_within(child, 5000, NULL) : -1;
    check(by_sigterm(status), what);
    stop_children();
}

static void ends_before_exec(void)
{
    int pid_pipe;
    pid_t parent = helper(SIGTERM, 0, 0, 1500, &pid_pipe);
    sleep_ms(300);
    kill_helper(parent);
    close(pid_pipe);
    pid_t child = -1;
    int status = end_within(-1, 1000, &child);
    check(by_sigterm(status),
          "with the death signal, a child whose parent is killed before the exec ends by SIGTERM, although the "
          "parent catches it");
    stop_children();
}

static void ends_without_a_parent(void)
{
    int pid_pipe;
    pid_t parent = helper(SIGTERM, 0, 1500, 0, &pid_pipe);
    sleep_ms(300);
    kill_helper(parent);
    close(pid_pipe);
    pid_t child = -1;
    int status = end_within(-1, 3000, &child);
    check(status != -1 && WIFEXITED(status) && WEXITSTATUS(status) == 1,
          "a child whose parent ended before the death signal was set ends with status 1, under a subreaper");
    stop_children();
}

static void outlives_its_parent(void)
{
    int pid_pipe;
    pid_t child = -1;
    pid_t parent = helper(0, 0, 0, 0, &pid_pipe);
    check(read(pid_pipe, &child, sizeof child) == sizeof child && child > 0, "the helper starts the child");
    close(pid_pipe);
    kill_helper(parent);
    int status = child > 0 ? end_within(child, 500, NULL) : 0;
    check(status == -1, "without the death signal, the child outlives its parent");
    stop_children();
}

/* What the child "try" said, confined at an ABI, with the filter or not */
static const char *tries(int abi, int filter)
{
    char node[8192], outside[8192], socket_path[8192];
    snprintf(node, sizeof node, "%s/node", folder);
    snprintf(outside, sizeof outside, "%s", in_folder("secret"));
    snprintf(socket_path, sizeof socket_path, "%s", in_folder("socket"));
    unlink(in_folder("node/renamed"));
    unlink(in_folder("node/sub/moved"));
    char *const arguments[] = {self, "try", node, outside, socket_path, NULL};
    int step = 0, failure = 0, which, status = 0;
    pid_t pid = haskoin_indexer_spawn(self, arguments, in_folder("node/try.err"), 0, abi, filter, rule_count,
                                      rule_paths, rule_reaches, &step, &failure, &which);
    check(pid > 0 && haskoin_indexer_wait(pid, &status) == 0 && WIFEXITED(status) && WEXITSTATUS(status) == 0,
          "a confined child runs to its end");
    if (pid < 0)
        printf("the start failed at step %d: %s\n", step, strerror(failure));
    return read_file(in_folder("node/try.err"));
}

/* Whether the text that a child wrote holds a line */
static int said(const char *text, const char *line)
{
    char whole[256];
    snprintf(whole, sizeof whole, "%s\n", line);
    return strstr(text, whole) != NULL;
}

static void confines_files(int abi, const char *at)
{
    const char *text = tries(abi, 0);
    char what[256];
    snprintf(what, sizeof what, "%s: a confined child writes, reads and renames in its folder", at);
    check(said(text, "write inside: ok") && said(text, "read inside: ok") && said(text, "rename inside: ok"), what);
    snprintf(what, sizeof what, "%s: a confined child may not read a file outside", at);
    check(said(text, "read outside: EACCES"), what);
    snprintf(what, sizeof what, "%s: a confined child may not write outside", at);
    check(said(text, "write outside: EACCES"), what);
    /* ABI 1 refuses every rename from one folder to another */
    snprintf(what, sizeof what, "%s: a confined child moves a file between its folders from ABI 2", at);
    check(said(text, abi >= 2 ? "rename across: ok" : "rename across: EXDEV"), what);
    if (failures)
        printf("the child said:\n%s", text);
}

static void confines(void)
{
    if (kernel_abi == 0) {
        printf("not run: this kernel gives no Landlock, and the confinement needs it\n");
        return;
    }
    write_file(in_folder("secret"), "secret\n");
    confines_files(kernel_abi, "the ABI of the kernel");
    confines_files(1, "ABI 1");

    const char *said_report = report_of(kernel_abi);
    check(strcmp(said_report, "ignored:\nblocked:\ndescriptors: 0 1 2\ninput: /dev/null\n") == 0,
          "a confined child has the descriptors 0, 1 and 2 only: the ruleset does not leak");

    const char *text = tries(kernel_abi, 0);
    if (kernel_abi >= 6)
        check(said(text, "signal outside: EPERM"), "a confined child may not signal a process outside (ABI 6)");

    /* A rule made for ABI 9 on a kernel before it: made without the right
     * of Unix sockets, and still confining */
    if (kernel_abi < 9) {
        text = tries(9, 0);
        check(said(text, "write inside: ok") && said(text, "read outside: EACCES"),
              "a rule made for ABI 9 loads on a kernel before it, without its right of Unix sockets");
    }

    /* A Unix socket of our own, outside the folder */
    int listening = socket(AF_UNIX, SOCK_STREAM, 0);
    struct sockaddr_un address;
    memset(&address, 0, sizeof address);
    address.sun_family = AF_UNIX;
    snprintf(address.sun_path, sizeof address.sun_path, "%s", in_folder("socket"));
    int bound = listening >= 0 && bind(listening, (struct sockaddr *)&address, sizeof address) == 0 &&
                listen(listening, 4) == 0;
    check(bound, "the check listens on a Unix socket of its own");
    if (kernel_abi >= 9) {
        text = tries(kernel_abi, 0);
        check(said(text, "unix connect: EACCES"),
              "without the filter, on ABI 9, a confined child may not connect to a Unix socket outside");
    } else
        printf("not run: Landlock ABI %d is before 9, which restricts Unix sockets that have a path\n", kernel_abi);
    if (filter_built) {
        text = tries(kernel_abi, 1);
        check(said(text, "unix socket: EACCES"), "with the filter, a confined child may not make a Unix socket");
        check(!strstr(text, "unix connect"), "with the filter, a confined child cannot connect to a Unix socket");
        check(said(text, "network socket: ok"), "with the filter, a confined child makes a socket of the network");
        check(said(text, "unix pair: ok"), "with the filter, a confined child makes a pair of Unix sockets");
        check(!strstr(text, "io_uring") || said(text, "io_uring: ENOSYS"),
              "with the filter, a confined child may not set up io_uring");
        check(!strstr(text, "x32 call") || said(text, "x32 call: ENOSYS"),
              "with the filter, a confined child may not make a call of x32");
        check(said(text, "32-bit call: ENOSYS") || said(text, "32-bit call: none"),
              "with the filter, a confined child may not make a call of the 32-bit table");
        if (failures)
            printf("the child said:\n%s", text);
    } else
        printf("not run: this build has no filter of Unix sockets for its processor\n");
    if (listening >= 0)
        close(listening);
    unlink(in_folder("socket"));

    ends_with_its_parent(kernel_abi, "confined, with the death signal, the child ends by SIGTERM when its parent is "
                                     "killed");

    /* A confined child ends on SIGTERM from outside, as the indexer stops
     * its node */
    char *const arguments[] = {self, "linger", NULL};
    int step = 0, failure = 0, which;
    pid_t pid = haskoin_indexer_spawn(self, arguments, in_folder("node/linger.err"), 0, kernel_abi, filter_built,
                                      rule_count, rule_paths, rule_reaches, &step, &failure, &which);
    sleep_ms(200);
    kill(pid, SIGTERM);
    check(pid > 0 && by_sigterm(end_within(pid, 5000, NULL)), "a confined child ends by SIGTERM from outside");
    stop_children();
}

static void rule_paths_that_fail(void)
{
    if (kernel_abi == 0)
        return;
    /* A folder that this user may not search: its paths cannot be opened */
    mkdir(in_folder("shut"), 0755);
    char *paths[] = {in_folder("node"), in_folder("shut/inner")};
    int reaches[] = {HASKOIN_INDEXER_READ_WRITE, HASKOIN_INDEXER_READ};
    chmod(in_folder("shut"), 0);
    char *const arguments[] = {"true", NULL};
    int step = 0, failure = 0, which = -1;
    pid_t pid = haskoin_indexer_spawn("/bin/true", arguments, in_folder("node/shut.err"), 0, kernel_abi, 0, 2, paths,
                                      reaches, &step, &failure, &which);
    chmod(in_folder("shut"), 0755);
    rmdir(in_folder("shut"));
    /* root may search any folder */
    if (geteuid() != 0)
        check(pid == -1 && step == HASKOIN_INDEXER_SPAWN_RULE && failure == EACCES && which == 1,
              "a path of the rule that cannot be opened stops the start, with its step, its errno and its index");
    check(waitpid(-1, NULL, WNOHANG) == -1 && errno == ECHILD, "no child is left by a rule that fails");
}

/* A filter of system calls on the calling process that answers a call
 * with an action: the filter of a container, around the indexer */
static int set_filter_around(long number, unsigned action)
{
#if defined(__x86_64__)
    unsigned arch = AUDIT_ARCH_X86_64;
#elif defined(__aarch64__)
    unsigned arch = AUDIT_ARCH_AARCH64;
#elif defined(__riscv)
    unsigned arch = AUDIT_ARCH_RISCV64;
#else
    unsigned arch = 0;
#endif
    struct sock_filter program[] = {
        BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, arch)),
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, arch, 0, 3),
        BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, nr)),
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, (unsigned)number, 0, 1),
        BPF_STMT(BPF_RET | BPF_K, action),
        BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW),
    };
    struct sock_fprog whole = {(unsigned short)(sizeof program / sizeof program[0]), program};
    return prctl(PR_SET_NO_NEW_PRIVS, 1L, 0L, 0L, 0L) == 0 && prctl(PR_SET_SECCOMP, SECCOMP_MODE_FILTER, &whole) == 0
               ? 0
               : -1;
}

/* The probe of a helper under such a filter: its five answers, and -1 in
 * the first when the helper did not live to give them */
static void probe_under(long number, unsigned action, int answer[5])
{
    int ends[2];
    answer[0] = -1;
    if (pipe(ends) != 0)
        return;
    pid_t pid = fork();
    if (pid == 0) {
        close(ends[0]);
        int got[5] = {-2, 0, 0, 0, 0};
        if (set_filter_around(number, action) == 0)
            haskoin_indexer_probe(&got[0], &got[1], &got[2], &got[3], &got[4]);
        _exit(write(ends[1], got, sizeof got) == sizeof got ? 0 : 1);
    }
    close(ends[1]);
    if (read(ends[0], answer, 5 * sizeof(int)) != 5 * (ssize_t)sizeof(int))
        answer[0] = -1;
    close(ends[0]);
    waitpid(pid, NULL, 0);
}

static void probes(void)
{
    int abi, built, step, failure, signal_number;
    check(haskoin_indexer_probe(&abi, &built, &step, &failure, &signal_number) == 0, "the probe runs");
#ifdef SYS_landlock_create_ruleset
    int answer[5];
    probe_under(SYS_landlock_create_ruleset, SECCOMP_RET_ERRNO | ENOSYS, answer);
    check(answer[0] == 0 && answer[2] == HASKOIN_INDEXER_SPAWN_QUERY && answer[3] == ENOSYS && answer[4] == 0,
          "under a filter that refuses the question with ENOSYS, as podman does, the probe gives no Landlock");
    probe_under(SYS_landlock_create_ruleset, SECCOMP_RET_ERRNO | EPERM, answer);
    check(answer[0] == 0 && answer[2] == HASKOIN_INDEXER_SPAWN_QUERY && answer[3] == EPERM && answer[4] == 0,
          "under a filter that refuses the question with EPERM, as Docker does, the probe gives no Landlock");
    probe_under(SYS_landlock_create_ruleset, SECCOMP_RET_KILL_PROCESS, answer);
    check(answer[0] == 0 && answer[2] == HASKOIN_INDEXER_SPAWN_QUERY && answer[4] == SIGSYS,
          "under a filter that ends the process that asks, the probe says so, and its caller lives on");
    if (abi > 0) {
        probe_under(SYS_landlock_restrict_self, SECCOMP_RET_ERRNO | EPERM, answer);
        check(answer[0] == abi && answer[2] == HASKOIN_INDEXER_SPAWN_RESTRICT && answer[3] == EPERM,
              "under a filter that refuses landlock_restrict_self, the probe names that step");
        if (built) {
            probe_under(SYS_seccomp, SECCOMP_RET_ERRNO | EPERM, answer);
            check(answer[0] == abi && answer[2] == HASKOIN_INDEXER_SPAWN_FILTER && answer[3] == EPERM,
                  "under a filter that refuses seccomp, the probe names the step of the filter");
        }
    }
#else
    printf("not run: the headers of this system have no number for Landlock\n");
#endif
    kernel_abi = step == 0 ? abi : 0;
    filter_built = built;
    printf("probe: Landlock ABI %d, filter %d, step %d\n", abi, built, step);
}

int main(int argc, char **argv)
{
    if (argc > 1 && strcmp(argv[1], "report") == 0)
        return report();
    if (argc > 1 && strcmp(argv[1], "linger") == 0) {
        for (;;)
            pause();
    }
    if (argc > 4 && strcmp(argv[1], "try") == 0)
        return try_all(argv[2], argv[3], argv[4]);
    ssize_t size = readlink("/proc/self/exe", self, sizeof self - 1);
    const char *temporary = getenv("TMPDIR");
    snprintf(folder, sizeof folder, "%s/spawn_check.XXXXXX", temporary ? temporary : "/tmp");
    if (size <= 0 || mkdtemp(folder) == NULL) {
        printf("FAIL the check cannot find itself or make its folder\n");
        return 1;
    }
    self[size] = 0;
    mkdir(in_folder("node"), 0755);
    prctl(PR_SET_CHILD_SUBREAPER, 1);
    make_rule();

    runs_the_program();
    reports_failures();
    answers_with_the_arguments();
    answers_an_ended_program();
    gives_a_clean_child();
    ends_with_its_parent(0, "with the death signal, the child ends by SIGTERM when its parent is killed");
    ends_before_exec();
    ends_without_a_parent();
    outlives_its_parent();
    probes();
    confines();
    rule_paths_that_fail();

    const char *files[] = {"run.err", "missing.err", "plain", "plain.err", "helper.err", "secret", "secret.new",
                           "node/report.err", "node/try.err", "node/linger.err", "node/shut.err", "node/inside",
                           "node/renamed", "node/sub/moved", "linger.err", "ended.err"};
    for (size_t i = 0; i < sizeof files / sizeof files[0]; i++)
        unlink(in_folder(files[i]));
    rmdir(in_folder("node/sub"));
    rmdir(in_folder("node"));
    rmdir(folder);
    /* Every child is reaped: a child that ran on would be one */
    check(waitpid(-1, NULL, WNOHANG) == -1 && errno == ECHILD, "no child of the checks runs on");
    printf("spawn: %d failures\n", failures);
    return failures == 0 ? 0 : 1;
}
