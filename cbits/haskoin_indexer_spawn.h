/*
 * The start of the node that haskoin-indexer runs: not a kernel, but the
 * one order of calls between fork and exec that no Haskell library gives.
 *
 * Why: in wallet mode the indexer deletes the node's blocks itself, once
 * it has read them, and nothing else does. A node that outlived a crash
 * of the indexer would keep every new block, and fill the drive. So the
 * child asks the system for SIGTERM at the end of the thread that made
 * it (prctl(PR_SET_PDEATHSIG)), between fork and exec, and the package
 * process has no hook there. posix_spawn and vfork cannot make that call
 * either. The whole index starts its node with the same function, without
 * the signal: its node outlives the indexer, which takes it again at its
 * next start (Haskoin.Indexer.Managed.Node).
 *
 * The confinement. A node talks to strangers on the network, and a flaw
 * of the node that a peer finds would give the peer a program that runs
 * as the user, with every file of the user. So the child confines itself
 * before exec, in both modes: Landlock lets it reach only the paths of a
 * rule, each with its kind (enum haskoin_indexer_reach), and a filter of
 * system calls refuses it Unix sockets. Up to Landlock ABI 8, Landlock
 * does not restrict a connection to a Unix socket that has a path, such
 * as the D-Bus bus of the user's session, through which the user's
 * service manager starts any command outside the confinement. ABI 9
 * restricts it (LANDLOCK_ACCESS_FS_RESOLVE_UNIX), and the rule then uses
 * that too. The confinement stays across exec, for the node and for every
 * program that the node starts.
 *
 * The order, which is part of the contract:
 *
 *  1. Before fork, in the calling thread: the descriptors that the child
 *     needs, each close-on-exec and at 3 or above: /dev/null to read,
 *     the errors file, truncated, to write, and a pipe that reports a
 *     failure of the child. With a rule: the Landlock ruleset, and each
 *     path of the rule opened with O_PATH, added, and closed; a path that
 *     is not there is left out. The child of a program with many threads
 *     may not allocate, nor take a lock that another thread held.
 *  2. The pid of the process, and every signal blocked in the calling
 *     thread for the time of fork, so that no handler of the program runs
 *     in the child before step 4.
 *  3. fork.
 *  4. In the child: every signal to its default action, but SIGKILL and
 *     SIGSTOP, then the mask emptied. A handler of the program, such as
 *     the one of GHC's runtime for SIGTERM, would otherwise catch the
 *     signal of step 6 and let the child go on to exec.
 *  5. setsid: a session of its own, away from the terminal.
 *  6. With a death signal: prctl(PR_SET_PDEATHSIG, signal).
 *  7. With a death signal: _exit(1) if the parent is no longer the
 *     process of step 2. It ended before step 6, and the signal will never
 *     come. Compared with that pid, not with 1: a subreaper adopts an
 *     orphan.
 *  8. /dev/null as standard input, the errors file as standard output
 *     and standard error.
 *  9. With a rule or the filter: prctl(PR_SET_NO_NEW_PRIVS), which both
 *     need, then landlock_restrict_self with the ruleset of step 1, then
 *     the filter. After the death signal, so that a parent that ends
 *     meanwhile still ends the child; before step 10, which closes the
 *     ruleset. Plain system calls, which allocate nothing.
 * 10. Every other descriptor closed but the pipe: close_range, or a loop
 *     up to the limit of descriptors on a kernel before Linux 5.9.
 * 11. execv, with the environment of the program.
 * 12. If execv returns, or a step of the child fails, the child writes
 *     the step and errno into the pipe, and ends with _exit(127).
 * 13. In the parent: its copies closed, and the pipe read to its end. No
 *     byte: exec succeeded. A step and errno: the child failed, and is
 *     reaped before the call answers.
 * 14. With no byte: a wait until /proc/PID/cmdline of the child is not
 *     empty, or the child has ended, every millisecond, for 10 seconds at
 *     most. The pipe ends when exec closes the descriptors, a moment before
 *     the kernel sets up the arguments of the program: /proc gives none
 *     until then, as for a zombie. The indexer knows its node by its
 *     arguments (-datadir=), and a look in that moment took a node that
 *     runs for one that has ended. waitid with WNOWAIT sees an end, and
 *     leaves it to the caller's wait. Without /proc, no wait.
 *
 * The child keeps its death signal across exec: Linux clears it only for
 * a program that is set-user-ID, set-group-ID or has file capabilities.
 * The signal comes when the thread that called fork ends, not only the
 * process. The caller must call from a thread that lives as long as the
 * child, and waits for it: haskoin_indexer_wait, from the same thread.
 * The Landlock scope of signals does not stop it: the system sends it.
 *
 * The contract. "path" is the program, as execv takes it; "arguments"
 * its argument vector, ended by NULL; "errors" the file of its standard
 * output and error, made with mode 0666 less the umask. "death_signal" is
 * 0 for none. "abi" is the Landlock ABI of the rule, as
 * haskoin_indexer_probe gives it, or 0 for no rule; "count" paths and
 * their "reaches" make the rule. "filter" is 1 for the filter of Unix
 * sockets, which haskoin_indexer_probe says this build has. The call
 * answers the pid of the child, or -1 with the step that failed in
 * "step", its errno in "failure", and for the step of a path, the index
 * of that path in "which".
 *
 * Haskoin.Indexer.Managed.Spawn is the Haskell binding, and
 * Haskoin.Indexer.Managed.Confine makes the rule of a node.
 */

#ifndef HASKOIN_INDEXER_SPAWN_H
#define HASKOIN_INDEXER_SPAWN_H

#include <sys/types.h>

/* The steps that can fail, as "step" gives them */
enum haskoin_indexer_spawn_step {
    HASKOIN_INDEXER_SPAWN_NULL = 1,        /* open /dev/null */
    HASKOIN_INDEXER_SPAWN_ERRORS = 2,      /* open the errors file */
    HASKOIN_INDEXER_SPAWN_PIPE = 3,        /* the pipe of the reports */
    HASKOIN_INDEXER_SPAWN_FORK = 4,        /* fork */
    HASKOIN_INDEXER_SPAWN_CHILD = 5,       /* a call of the child before exec */
    HASKOIN_INDEXER_SPAWN_EXEC = 6,        /* execv */
    HASKOIN_INDEXER_SPAWN_QUERY = 7,       /* the Landlock ABI of the kernel: the probe only */
    HASKOIN_INDEXER_SPAWN_RULESET = 8,     /* landlock_create_ruleset */
    HASKOIN_INDEXER_SPAWN_RULE = 9,        /* a path of the rule: its open, or landlock_add_rule */
    HASKOIN_INDEXER_SPAWN_PRIVILEGES = 10, /* prctl(PR_SET_NO_NEW_PRIVS) */
    HASKOIN_INDEXER_SPAWN_RESTRICT = 11,   /* landlock_restrict_self */
    HASKOIN_INDEXER_SPAWN_FILTER = 12      /* the filter of Unix sockets */
};

/*
 * What a confined child may do with a path of its rule, and below it for
 * a folder. A path that is a file takes the rights of its kind that apply
 * to a file.
 */
enum haskoin_indexer_reach {
    /* read its files, list its folders */
    HASKOIN_INDEXER_READ = 1,
    /* that, and run its programs */
    HASKOIN_INDEXER_READ_RUN = 2,
    /* read, write, truncate, make, remove, rename and link files and
     * folders, but run nothing and make no device */
    HASKOIN_INDEXER_READ_WRITE = 3
};

pid_t haskoin_indexer_spawn(const char *path, char *const arguments[], const char *errors, int death_signal,
                            int abi, int filter, int count, char *const paths[], const int reaches[],
                            int *step, int *failure, int *which);

/*
 * haskoin_indexer_spawn with pauses, for the checks: two of the child, one
 * before step 6 and one before step 11, and one of the parent before step
 * 14, in milliseconds. The indexer pauses for 0.
 */
pid_t haskoin_indexer_spawn_paused(const char *path, char *const arguments[], const char *errors,
                                   int death_signal, int abi, int filter, int count, char *const paths[],
                                   const int reaches[], unsigned before_signal_ms, unsigned before_exec_ms,
                                   unsigned before_arguments_ms, int *step, int *failure, int *which);

/*
 * Waits for the end of a child, again after a signal. Answers 0 and its
 * status as waitpid gives it, or -1 with errno.
 */
int haskoin_indexer_wait(pid_t pid, int *status);

/*
 * Whether this system confines a child, asked of a child that makes the
 * calls of step 9 on itself, with an empty ruleset, and ends. In a child,
 * because a filter of system calls around the indexer may end the process
 * that makes them, by SIGSYS, rather than refuse them: such a filter ends
 * that child, not the indexer. The calls in order: the ABI (step
 * HASKOIN_INDEXER_SPAWN_QUERY); if the kernel gives one, a ruleset, no new
 * privileges, landlock_restrict_self; and the filter, if this build has
 * one for its processor.
 *
 * Answers 0, with: in "abi" the Landlock ABI of the kernel, 0 when it
 * gives none; in "filter" 1 when this build has the filter of Unix
 * sockets for its processor (x86-64, AArch64 and 64-bit RISC-V); in
 * "step" 0 when every call worked, else the first step that failed or
 * that the child ended in, with its errno in "failure" or the signal that
 * ended the child in "signal". Answers -1 with errno when the child cannot
 * be made.
 */
int haskoin_indexer_probe(int *abi, int *filter, int *step, int *failure, int *signal);

#endif
