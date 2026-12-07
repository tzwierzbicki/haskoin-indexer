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
 * The order, which is part of the contract:
 *
 *  1. Before fork, in the calling thread: the descriptors that the child
 *     needs, each close-on-exec and at 3 or above: /dev/null to read,
 *     the errors file, truncated, to write, and a pipe that reports a
 *     failure of the child. The child of a program with many threads may
 *     not allocate, nor take a lock that another thread held.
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
 *  9. Every other descriptor closed but the pipe: close_range, or a loop
 *     up to the limit of descriptors on a kernel before Linux 5.9.
 * 10. execv, with the environment of the program.
 * 11. If execv returns, or a step of the child fails, the child writes
 *     the step and errno into the pipe, and ends with _exit(127).
 * 12. In the parent: its copies closed, and the pipe read to its end. No
 *     byte: exec succeeded. A step and errno: the child failed, and is
 *     reaped before the call answers.
 *
 * The child keeps its death signal across exec: Linux clears it only for
 * a program that is set-user-ID, set-group-ID or has file capabilities.
 * The signal comes when the thread that called fork ends, not only the
 * process. The caller must call from a thread that lives as long as the
 * child, and waits for it: haskoin_indexer_wait, from the same thread.
 *
 * The contract. "path" is the program, as execv takes it; "arguments"
 * its argument vector, ended by NULL; "errors" the file of its standard
 * output and error, made with mode 0666 less the umask. "death_signal" is
 * 0 for none. The call answers the pid of the child, or -1 with the step
 * that failed in "step" and its errno in "failure".
 *
 * Haskoin.Indexer.Managed.Spawn is the Haskell binding.
 */

#ifndef HASKOIN_INDEXER_SPAWN_H
#define HASKOIN_INDEXER_SPAWN_H

#include <sys/types.h>

/* The steps that can fail, as "step" gives them */
enum haskoin_indexer_spawn_step {
    HASKOIN_INDEXER_SPAWN_NULL = 1,   /* open /dev/null */
    HASKOIN_INDEXER_SPAWN_ERRORS = 2, /* open the errors file */
    HASKOIN_INDEXER_SPAWN_PIPE = 3,   /* the pipe of the reports */
    HASKOIN_INDEXER_SPAWN_FORK = 4,   /* fork */
    HASKOIN_INDEXER_SPAWN_CHILD = 5,  /* a call of the child before exec */
    HASKOIN_INDEXER_SPAWN_EXEC = 6    /* execv */
};

pid_t haskoin_indexer_spawn(const char *path, char *const arguments[], const char *errors,
                            int death_signal, int *step, int *failure);

/*
 * haskoin_indexer_spawn with two pauses of the child, for the checks: one
 * before step 6, one before step 10, in milliseconds. The indexer pauses
 * for 0.
 */
pid_t haskoin_indexer_spawn_paused(const char *path, char *const arguments[], const char *errors,
                                   int death_signal, unsigned before_signal_ms,
                                   unsigned before_exec_ms, int *step, int *failure);

/*
 * Waits for the end of a child, again after a signal. Answers 0 and its
 * status as waitpid gives it, or -1 with errno.
 */
int haskoin_indexer_wait(pid_t pid, int *status);

#endif
