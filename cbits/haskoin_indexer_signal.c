/*
 * The action of a signal. haskoin_indexer_signal.h says why and how to
 * use it.
 */

/* sigaction, under -std=c11 too, which cbits/check/run.sh compiles with */
#define _XOPEN_SOURCE 700

#include <signal.h>
#include <stddef.h>

#include "haskoin_indexer_signal.h"

int haskoin_indexer_signal_action(int signal)
{
    struct sigaction now;
    if (sigaction(signal, NULL, &now) != 0)
        return -1;
    /* A handler with SA_RESETHAND that ran once is the default action
     * again, with its flags still set. sa_handler and sa_sigaction share
     * their place: SIG_DFL in one is no handler in the other */
    if (now.sa_handler == SIG_DFL)
        return HASKOIN_INDEXER_SIGNAL_DEFAULT;
    if (now.sa_flags & SA_RESETHAND)
        return HASKOIN_INDEXER_SIGNAL_ONCE;
    return HASKOIN_INDEXER_SIGNAL_OTHER;
}
