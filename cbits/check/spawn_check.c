/*
 * A check of the start of the node, for run.sh, which compiles it with
 * the address and undefined-behaviour sanitizers.
 *
 * The program of the child is this check itself, run again: with the
 * argument "report" it writes what it inherited (the signals that it
 * ignores, those that it blocks, its descriptors, its standard input),
 * and with "linger" it waits until a signal ends it. A parent that is
 * killed is a helper process, a copy of the check. The check is a
 * subreaper, so an orphan of a killed helper becomes its own child: the
 * check sees how it ended, and the orphan's new parent is not process 1.
 *
 * What must hold:
 *
 * - the arguments reach the program, and its output and its errors go
 *   to the errors file, truncated first, with nothing on its input;
 * - a program that cannot run is reported with the step and the errno,
 *   and leaves no child;
 * - the child ignores no signal, blocks none, and has the descriptors 0,
 *   1 and 2 only, with /dev/null as input, even when the parent ignores
 *   one, blocks one, holds a descriptor that is not close-on-exec, and
 *   has its standard input closed;
 * - with the death signal: the child ends by SIGTERM when its parent is
 *   killed after the exec, and also in the moment before the exec while
 *   the parent catches SIGTERM; a child whose parent ended before the
 *   signal was set ends with status 1;
 * - without it, the child outlives its parent.
 *
 * Prints what failed and the count of failures, and exits with 0 when
 * there is none.
 */

#define _GNU_SOURCE

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/prctl.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#include "haskoin_indexer_spawn.h"

static int failures = 0;
static char self[4096];
static char folder[4096];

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

/* The path of a file of the scratch folder */
static const char *in_folder(const char *name)
{
    static char path[8192];
    snprintf(path, sizeof path, "%s/%s", folder, name);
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
 * "linger", writes its pid into the pipe, and waits to be killed.
 */
static pid_t helper(int death_signal, unsigned before_signal_ms, unsigned before_exec_ms, int *pid_pipe)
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
        int step = 0, failure = 0;
        pid_t child = haskoin_indexer_spawn_paused(self, arguments, in_folder("helper.err"), death_signal,
                                                   before_signal_ms, before_exec_ms, &step, &failure);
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
    pid_t pid = haskoin_indexer_spawn("/bin/sh", arguments, in_folder("run.err"), 0, &step, &failure);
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
    pid_t pid = haskoin_indexer_spawn("/a/path/that/is/not/there", arguments, in_folder("missing.err"), SIGTERM,
                                      &step, &failure);
    check(pid == -1 && step == HASKOIN_INDEXER_SPAWN_EXEC && failure == ENOENT,
          "a program that is not there is reported by exec with ENOENT");
    check(waitpid(-1, NULL, WNOHANG) == -1 && errno == ECHILD, "the child of a failed exec is reaped");
    write_file(in_folder("plain"), "not a program\n");
    chmod(in_folder("plain"), 0644);
    pid = haskoin_indexer_spawn(in_folder("plain"), arguments, in_folder("plain.err"), 0, &step, &failure);
    check(pid == -1 && step == HASKOIN_INDEXER_SPAWN_EXEC && failure == EACCES,
          "a file that may not run is reported by exec with EACCES");
    pid = haskoin_indexer_spawn("/bin/sh", arguments, in_folder("no/folder/errors"), 0, &step, &failure);
    check(pid == -1 && step == HASKOIN_INDEXER_SPAWN_ERRORS && failure == ENOENT,
          "an errors file that cannot be made is reported before any child");
    check(waitpid(-1, NULL, WNOHANG) == -1 && errno == ECHILD, "no child is left by a failure before fork");
}

static void gives_a_clean_child(void)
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
    int step = 0, failure = 0, status = 0;
    pid_t pid = haskoin_indexer_spawn(self, arguments, in_folder("report.err"), SIGTERM, &step, &failure);

    dup2(saved_input, 0);
    close(saved_input);
    close(leaked);
    sigprocmask(SIG_SETMASK, &before_mask, NULL);
    sigaction(SIGUSR1, &before_usr1, NULL);

    check(pid > 0 && haskoin_indexer_wait(pid, &status) == 0 && WIFEXITED(status) && WEXITSTATUS(status) == 0,
          "the child that reports runs, from a parent whose standard input is closed");
    const char *said = read_file(in_folder("report.err"));
    check(strcmp(said, "ignored:\nblocked:\ndescriptors: 0 1 2\ninput: /dev/null\n") == 0,
          "the child ignores no signal, blocks none, and has the descriptors 0, 1 and 2, with /dev/null as input");
    if (strcmp(said, "ignored:\nblocked:\ndescriptors: 0 1 2\ninput: /dev/null\n") != 0)
        printf("the child said:\n%s", said);
}

static void ends_with_its_parent(void)
{
    int pid_pipe;
    pid_t child = -1;
    pid_t parent = helper(SIGTERM, 0, 0, &pid_pipe);
    check(read(pid_pipe, &child, sizeof child) == sizeof child && child > 0, "the helper starts the child");
    close(pid_pipe);
    kill_helper(parent);
    int status = child > 0 ? end_within(child, 5000, NULL) : -1;
    check(by_sigterm(status), "with the death signal, the child ends by SIGTERM when its parent is killed");
    stop_children();
}

static void ends_before_exec(void)
{
    int pid_pipe;
    pid_t parent = helper(SIGTERM, 0, 1500, &pid_pipe);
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
    pid_t parent = helper(SIGTERM, 1500, 0, &pid_pipe);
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
    pid_t parent = helper(0, 0, 0, &pid_pipe);
    check(read(pid_pipe, &child, sizeof child) == sizeof child && child > 0, "the helper starts the child");
    close(pid_pipe);
    kill_helper(parent);
    int status = child > 0 ? end_within(child, 500, NULL) : 0;
    check(status == -1, "without the death signal, the child outlives its parent");
    stop_children();
}

int main(int argc, char **argv)
{
    if (argc > 1 && strcmp(argv[1], "report") == 0)
        return report();
    if (argc > 1 && strcmp(argv[1], "linger") == 0) {
        for (;;)
            pause();
    }
    ssize_t size = readlink("/proc/self/exe", self, sizeof self - 1);
    const char *temporary = getenv("TMPDIR");
    snprintf(folder, sizeof folder, "%s/spawn_check.XXXXXX", temporary ? temporary : "/tmp");
    if (size <= 0 || mkdtemp(folder) == NULL) {
        printf("FAIL the check cannot find itself or make its folder\n");
        return 1;
    }
    self[size] = 0;
    prctl(PR_SET_CHILD_SUBREAPER, 1);

    runs_the_program();
    reports_failures();
    gives_a_clean_child();
    ends_with_its_parent();
    ends_before_exec();
    ends_without_a_parent();
    outlives_its_parent();

    const char *files[] = {"run.err", "missing.err", "plain", "plain.err", "report.err", "helper.err"};
    for (size_t i = 0; i < sizeof files / sizeof files[0]; i++)
        unlink(in_folder(files[i]));
    rmdir(folder);
    /* Every child is reaped: a child that ran on would be one */
    check(waitpid(-1, NULL, WNOHANG) == -1 && errno == ECHILD, "no child of the checks runs on");
    printf("spawn: %d failures\n", failures);
    return failures == 0 ? 0 : 1;
}
