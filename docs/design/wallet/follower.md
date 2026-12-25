# The follower of wallet mode

**The problem.** The wallet index is a library of steps; something must
drive it from its node, from an empty folder to the node's best block,
and then for ever: blocks through REST, the node's mempool, the
reorganisations, a node that is behind, the prunes behind the folds,
and stops at any moment. The answers read its state from other threads
meanwhile, and must see the blocks, the mempool and the files of one
moment.

**The parts.** `Haskoin.Indexer.Wallet.Follow` is the one entry,
`followWallet`: it takes its settings, the node, the readers of the
answers, a log and a signal of a stop, and runs until the signal or a
failure that lasts, which it returns with its sentence. Under it, by
feature, with the pure rules apart:

- The state is a `Follower`: the wallet, the mempool layer with its
  pending entries, the ids of the blocks of the tip layer, the node's
  height and the stage, with strict fields. It is the value of the
  readers of the wallet index (`Wallet.Index.Readers`): the answers read
  the state of one moment, whose files stay open until its last reader
  is done, and the follower keeps no state of its own. It reads the last
  state that it gave, and gives each step's state before the next step
  that commits: before the merges that a fold makes due, after each step
  of a merge, after each undo, and after each change of the mempool. A copy of its own would
  drift from what the answers saw: after a step that failed half way, it
  would go back to a state older than one that an answer had shown.
- `Follow.Steps`: a block that comes, the folds that it makes due, a
  block that leaves, and the changes of the mempool, each given to the
  readers before the next.
- `Follow.Chain`: the node's chain: follow it, undo, wait, prune, and
  turn its network off and on.
- `Follow.SeenMerges`: the merges of the seen set while a range of
  blocks is read, with a worker thread that writes the file of a step
  beside the thread of the steps (below).
- `Follow.Course`, `Follow.Pool`, `Follow.TipTxids`: the pure rules of
  the node's chain, of the mempool, and the ids of the tip layer. The
  ids tell exactly whether a block of the tip layer holds a transaction
  that the node names, which the tip layer alone cannot. They take 32
  bytes a transaction: 36 MB on Bitcoin for the 243 newest blocks of
  December 2026 (1,126,694 transactions), measured, and about 79 MB at
  that rate for the 531 blocks of a layer far behind the node ("The tip
  layer").
- `Follow.Web`: the routes of wallet mode ("The answers of wallet
  mode") over the readers of the follower, and what a question reads in
  its state.

**A start.** It refuses a node of another network ("The node's
network" above), and decides the node's kind from its own setting (a
node that keeps its blocks: the journal keeps the folds of the 288
newest; a node pruned by hand: the indexer prunes it behind its folds,
and on a node of the user's says so once in the log); turns the node's
network on, if the mode file says that the indexer turned it off and
the node prunes by hand ("The ceiling" above); reads the node's
chain by height to its best block, or waits while the node is behind;
and only then subscribes to the node's notifications,
through the follower of the node of the whole index
(`Haskoin.Indexer.Follow.Node`), which reads the node's best block and
then its whole mempool. So the blocks that came during the first sync
come first, then the mempool, then the notifications in their order;
the same order runs after each loss of the notifications. Subscribed
first, the node's messages would wait unread for the time of a first
sync. While it hears no notification, the follower of the node wakes
the follower every 5 seconds, as it wakes the whole index to follow
the node's files; while the RPC does not answer, wallet mode reads no
block, since it asks the RPC for the node's chain. The lines of the
troubles of the node say so in the words of each mode
(`Follow.Node.BlocksFrom`).

**The node's download.** At a first start on the node of the indexer,
the node has no block: the index is at its best block at once, and
follows each block that the node gets, for as long as the node's first
download takes, days on mainnet. The index has the node's chain only
once the node no longer downloads it (`Course.nodeDownloads`): the node
says that its first download is over (`initialblockdownload`, which
`/health` asks every 10 seconds with the peers), and it has no header
more than 3 blocks above the index, the most that `/health` allows. On
regtest the flag of the first download does not count, as in Haskoin
Store: a node of a new chain says that it downloads until a block is
mined, and the flag says only that the best block is more than a day
old; the headers still count. Until then the log says why, then how far
the index has read every 30 seconds, by the rule of a new first sync that waits
(`Course.syncWaitLine`), and the line that the index has the node's
chain comes once the download is over. Unlike a first build, the index
does not wait for the download to read: the follower reads each block
as it comes, and the log only tells.

**A restart of the node.** A node of the user's may restart under a
running program with other settings, such as a prune target, or another
node may answer on its port. The follower asks the node's `uptime` with
its chain at each wake, and its uptime first at a start. The uptime of a
node that runs grows as the clock does: when it grew otherwise between
two looks, less after a restart, more on a node that ran before, the
follower checks the node again as a start does (`restarted` of
`Follow.Course`): the node's network, its kind and its flag. The node
counts whole seconds, and counted them at a moment between the ask and
the answer: so the follower notes the time of both, and its margin is
1 second plus the time that the answers took. A node replaced 3 seconds
after the old one started always shows, and a slow answer is no
restart. Rejected: a fixed margin of 5 seconds, which missed a node
replaced up to 6 seconds after the old one started, as when a node dies
at once and another starts; a margin that the slowest answer needs
misses more. A failure to reach the node between two looks needs no
rule of its own: the same node, back, has the same start, and another
has another. A node that a start refuses ends the follower with the
sentence of the start, and the program with code 1. Else the follower
goes on in place, with the kind of the node now, and keeps what it knows
of the blocks that the index read. It stays subscribed to the node's
notifications, whose follower reads the whole mempool again, as after
each loss of the notifications. The notifications may then come from
another node than the RPC that answers: a proxy or a balancer in front
of two nodes, or a port that another node took during the restart. So
the follower looks again by itself, every 5 seconds, until two looks in
a row end at the same best block, and then waits for the notifications
again (`Looks` of `Follow.Course`): a quiet node costs a few calls after
a restart, and nothing more. Without it, the index stayed on the chain
of the node that answered until the next notification, up to a block
interval on mainnet. A start again from the first step would leave the
follower of the notifications for a time, and `/health` would say that
the indexer does not hear its node while the node is behind. The node
counts its uptime on the clock of the system, and the follower on a
clock that stops while the computer sleeps: after a sleep, the follower
checks a node that did not restart, which costs a few calls. The check
of the program in `Follow.Node.watchFacts` sees only a node of another
program.

**The chain.** At each wake, the follower asks the node for its chain
(`getblockchaininfo`):

- at the index's newest block: nothing;
- with less chain work than the last folded block: the node is behind,
  after `-reindex` or from an older copy of its folder, not on another
  branch. The index waits, reads nothing, answers from its blocks
  without the mempool ("What the routes read"), and on a node that it
  prunes, prunes it at each new best block past the budget to the
  block below the bottom of the journal. Such a node catches up through
  blocks that the index holds, which the index follows in no step: so
  while it waits, each block that the node connects wakes it, at most
  once a second, and once the node is level, the transactions that the
  node's mempool no longer holds leave the mempool layer, since those
  blocks confirmed them. The limit of once a second keeps the follower
  out of a loop: with the hints of Bitcoin Cash Node, the follower of
  the node compares the mempool at each wake until the index stands at
  the node's best block, and names that block again, which wakes the
  follower at once; without the limit, a regtest node behind was called
  some 2,000 times a second;
- else the two chains part at the highest height where both hold the
  same block, by the hashes that the RPC names. The index undoes its
  blocks above it, through the tip layer and then the journal, and reads
  the node's from there with four connections, up to the best block that
  the RPC named. A fork below the journal is a failure that lasts: only a
  new first sync can go on ("A new first sync"), and no answer
  is ever wrong meanwhile.

Within the tip layer the index follows the node down, also when the node
is only behind there: the transactions of a block that the node
disconnected come back to its mempool, and the tip layer must not hold
them then. Such a node costs the blocks that it gives again, never a
wrong answer. A block that the tip layer holds is read again when keys
enter the window: the node still has it, since the index prunes only up
to its folded height, and the node deletes a file only when every block
in it is at or below the height asked.

A step that undid blocks says so in one line: how many, at which
heights, and the node's best block (`leftLine` of `Follow.Course`), as
the whole index writes a line for the blocks that leave its chain. Also
for one block that the node replaced at its height, the ordinary race
of two miners: the answers took back a confirmation that they gave, and
the line says why.

**One statement of the chain for each step.** The follower asks the RPC
for the node's best block, and reads the blocks through REST by height.
An honest node answers both from one chain state, but for the instant
between two requests when its tip moves. A node whose REST and RPC
disagree, broken or behind a proxy (`--node-rpc` may name another
machine, over plain HTTP), could name by height the blocks of another
branch: the index then undid its blocks to the fork that REST gave, read
that branch past the RPC's best height and folded it, for good. So the
best block that the RPC names, and its height, decide a step
(`Follow.Statement`), and REST carries only the bytes, each checked
against its hash:

- the fork is found on the RPC's hashes (`getblockhash`, in batches of
  32 heights), and the index undoes only blocks that the RPC no longer
  names;
- each block must have the hash that the RPC names for its height before
  it is connected, and so before any fold; the hashes come in batches of
  500 heights;
- no height above the best block is read (the top of `Rest.Range`);
- each batch asks the best height too, and holds only while the RPC
  names the best block there: a chain that holds that block at that
  height holds its ancestors below it. A batch that does not, or that
  finds no block at a height at or below the best one, is a node that
  moved, or one whose RPC contradicts itself.

A block of another hash, a REST chain that ends or turns below the
best block, or an RPC that names at the best height another block than
its best block, is a disagreement. It is read again at once, from a new
best block: the race of a tip that moves gives another best block, and
agrees. The same disagreement under the same best block twice in a row
is a stage of the follower: `/health` warns of it, the log says it once,
the index stays where it is and answers as it stands, and asks again
every minute. The first sync is a step like the others: under such a
REST, it stops at the first block of another hash. Without the check of
the RPC's own answers, a node whose `getblockhash` named another block
at its best height than `getbestblockhash` was asked again at once,
about 100 times a second on regtest, and nothing said it. Rejected: a
check of REST's hash at the best height alone, before the undo. A REST
that names the best block right and another branch below it passes it,
and its blocks would be connected, and folded, before the end of the
reading.

The index does not check the proof of work of a header: a block must
have the hash that the node names, and the node checked it. The work of
the index's blocks is the sum of the work that their headers claim
(`headerWork` of their bits, in the tip layer), and the node's comes
from its RPC (`chainwork` of `getblockchaininfo`); `isBehind` compares
the two. Since each block that the index connects is one that the RPC
names, both count the work of one chain.

**The mempool.** The mempool layer holds every transaction of the
node's mempool whose spent outputs are found, not only the wallet's: an
address that is not watched is "never used" only when no key map holds
it. The outputs come from a parent in the layer, else from the node's
chain (`/rest/getutxos`), else from the parent in the node's mempool
(`/rest/tx`). A transaction that lacks one, and that the node still
holds, waits as a pending entry, out of the layer, with the transactions
of the layer that spend it; it is tried again with each change. A
block's transactions leave the layer before the block's steps. The
wallet's own are found from the layer and the window: a transaction that
pays or spends a watched address, and one that spends an output of a
wallet transaction. An output pays a watched address by the rule of the
blocks: its key is watched and its whole script is the address's. The
layer indexes its transactions by key alone, and is the whole index's,
so the follower reads the scripts itself, those of the outputs in the
bytes of the transaction and those that it spends in its coins: a
stranger's script with the key of a watched address makes no record
and no use, also when its key enters the window. Their ids go to the
recent ids before the value that shows
them is given to the readers; a transaction that leaves with no block
goes to the left ids. The first mempool step of a start, a whole list
from Bitcoin Core or a comparison with Bitcoin Cash Node, also names
left every recent id that neither the layer nor the index holds any
more: what left while the index was stopped.

**The merges of the seen set.** A fold makes merges of the seen set due,
and a step of a merge is mostly work of the processor: it reads files
that no one changes, merges, and writes one new file. Run in line after
each fold, the steps took 42 s of the 146 s that the thread of the
steps worked over blocks 855,663 to 895,583 of Bitcoin, with folds of
144 blocks (2026-12-11), and that thread was the limit of a first sync.
So while the follower reads a range of blocks, a worker thread writes
the file of a step, and the thread of the steps connects the next
blocks. The worker lives for the read of one range: every way out of it,
a halt, a stop or a block off the chain, cancels the worker and waits
for it, and its result is then never read. No step is in flight outside
the read of a range, so the undo of a folded block, the mempool and the
close of the store never meet one. The thread of the steps keeps at most
one step in flight, and decides by a pure function (`decide`):

1. after a block, it commits the step that has ended, and gives the
   next step that is due to the worker: it plans the step, gives the
   readers the state that holds the names of the step ("The seen set"),
   and only then hands the step to the worker;
2. a fold that is due commits beside the step in flight, under later
   names, and the step goes on; with no step in flight, the next step
   is given after the fold;
3. after a block, while the pile, the runs outside the merge of several
   steps that runs, holds more than 32 runs, it waits for the step in
   flight, commits it, and runs the steps that are due in line: a check
   of a key reads one block of 4 kB in each run. The next blocks wait
   for these steps, so up to 4 parts of a merge are written at once, one
   a core, and committed together ("The seen set");
4. for the last block of a range it gives no step: near the tip each
   block is a range of its own, and its merges run in line after it, as
   before;
5. at the end of a range, it commits the step in flight, and level with
   the node's best block, it runs every step that is still due in line:
   at rest no merge is due. On another end the steps wait for the next
   range, also over the bound: the read may have ended for a failure,
   which they would hold back.

The thread of the steps is two threads in turn: `afterBlock` runs in
the thread that `readRange` starts for its action, and `rangeEnds` in
the thread of the follower, which waits for the reading meanwhile.
`race` of the `async` library ends the thread of the action, and waits
for it, before it returns or throws, also on a stop. So the two never
run at once, and the worker's variables need no lock.

It commits a step as one that it ran in line, on the wallet of the
moment, with the folds since its plan. The worker forgets the file of a
step when the thread of the steps takes its result, before the checks
and the manifest of the commit. Once the worker has stopped, the file of
a step whose result was never taken is deleted, under the checks of
"The seen set"; a check that fails, or a delete that fails, stops the
index for good, also when a failure that may mend ended the range: the
follower would go on beside a file that the checks kept. A halt that
lasts that ended the range keeps its sentence, and a stop of the program
still ends it. The delete is not a `finally`, in which a failure of the
delete would take the place of the stop: the follower would then take
the stop for a failure that may mend, and try the range again.

Rejected: one change of the seen set at a time, a fold that waits for
the step in flight (17 s of 105 s over blocks 857,000 to 899,000 of
Bitcoin); every step that is due ended before the next fold, which
hides little of a flush of the base, about 100 s on Bitcoin; folds that
wait for the step with their blocks kept in the tip layer meanwhile,
about 100 kB a late block; one run for each fold, about 100 MB for a
fold of 432 late blocks in place of 25 MB, which leaves the larger
merges; and the names reserved in the manifest on the drive, a commit of
its own for each plan.

The worker is one more thread that works during a first sync, on the
cores of `--cores`; it holds the memory of one step. A fold and the
write of a step overlap, so the peak of the heap can rise by the memory
of one step, up to about 30 MB, and the peak of the open file
descriptors by the inputs of one step at most: the worker opens each
file of an input run that meets the part of the step (a file of each
fresh run, and one or two of the base) while a fold opens the files of
its new generation. On Bitcoin the largest resident memory rose by about
30 MB on blocks 857,000 to 899,000 ("The speed"); the descriptors were
not counted on a real set. The pile of the seen set can be larger during
a long step, as the folds go on; the bound of the pile stays, and the
thread of the steps waits for the step at it.

**Stops and failures.** The signal of a stop ends the follower at once,
wherever it is. Each write of the wallet index is one that a start
survives, so a stop anywhere is a stop at one of its points: the next
start finds the store as before the step or after it, reads the blocks
above its folded height again, and the whole mempool. A failure to read
the node (a lost connection, a block that the node no longer has) is
tried again after a pause. So is a fold or an undo through the journal
that the wallet index refuses: it refuses one only before its commit,
so the state that the follower gave last still matches the files. A
step of a merge of the seen set that is refused is logged once, and the
follower goes on from the wallet of the last commit, which it gives the
readers; no step starts before the next fold, which runs that merge
again. An exception of such a step stops the index, as a failure that
lasts, also when the worker wrote the step: after a commit, it says
that the files do not read back, and no wallet in memory matches them;
before, a write of the drive failed.
The next start opens what was committed. On every way out of the
follower, a failure too, the indexer turns the node's network on again
if it had turned it off, and closes its connections (`finallyEach` of
`Exceptions`): a node of the user's would stay offline otherwise. A
failure of these closes does not hide the one that ended the follower.

**What the routes read.** A question takes from the follower's state its
wallet and its mempool layer. A pending entry is in no answer, since the
outputs that it spends are not all known. While the node is behind the
index, the answers read no mempool: the balances, the transactions and the
unspent outputs come from the wallet's blocks only. The node's mempool
then belongs to its older chain, and may hold again transactions that
blocks of the index above the node confirm, which the answers would count
twice, or that spend outputs that those blocks spent; a balance without
its unconfirmed part is safer than a wrong one. The layer keeps the node's
transactions, and nothing is published or dropped for this: once the node
is level, the sweep takes out those that its blocks confirmed, and the
answers read the mempool again. Meanwhile an address that only the node's
mempool pays reads as never used. An id of the node's mempool is then left
out of an answer that asks for it, and not refused (`heldBack` of
`Wallet.Web.Published`): `hw` asks for the parents of its pending
transactions at each sync (`recordStanding`), and took the refusal, which
says that the id is unknown, for a failure of the sync. A list that starts
at such an id starts at its newest entry. The ids are those of the mempool
layer, and those of the node's own list (`getrawmempool`), which the
follower reads again at most every 5 seconds while the node is behind
(`heldIds` of `Follow.Steps`). The layer alone missed a transaction that
came while the node was behind: on Bitcoin Core its notification waits
behind those of the node's blocks, one a second; Bitcoin Cash Node is
compared only at the index's best block; and at a start while the node is
behind, the notifications start only once the node is level. What `hw`
0.10.0 then sees, checked on regtest with a pending transaction that
spends the unconfirmed change of a payment P: its sync succeeds and shows
the balance of the blocks alone, as before P; P, which the answers leave
out, is dead in its history (`deadTransactions`); and the pending
transaction is in conflict (`deadAmong`). Once the node is level, the next
sync shows P unconfirmed again and the pending transaction out of
conflict. Since `/health` has the format of Haskoin Store 3, it says that
the mempool is not synced while the node is behind, and a `hw` that reads
that format waits instead. While the follower reads the node's chain by
height, at a first sync and at each start, `/health` says how far it is:
the wallet's newest height, and the node's best height, which the follower
records before it reads the blocks. A node that is behind the index is a
warning of the check `wallet` of `/health`, with the follower's sentence:
its height and the height of the newest block of the index, which the user
compares with it, and not the height of the last fold, which decides that
the node is behind. A follower that ended fails the check of the node,
with its reason.

**Checked on regtest.** A throwaway program drove a regtest node of each
program, 60 rounds each, and a pruned node of Bitcoin Core, 40 rounds:
payments to 30 addresses of the node's wallet, blocks, reorganisations
of 1 to 9 blocks (below the fold, through the journal), replacements
on Bitcoin Core, restarts of the follower and of the node, and readers
that asked during the steps. On the nodes that keep their blocks, also:
the first sync while a miner mines and reorganises; `-reindex` while
the follower runs and while it is stopped; an older copy of the node's
folder, which the index waits for, and which then gets the newer chain
again; a key that a mempool payment makes enter the window, paid by a
block that leaves the chain while the follower is stopped; and a
reorganisation deeper than the journal, which stops the index with the
sentence of a new first sync. After each round, once the state stood at
the node's best block with the node's mempool, every watched address that
is not unknown gave the transactions, the coins and the mempool
transactions of a ledger computed apart from the node's blocks and
mempool. While the index waited for the older copy, the routes answered
every watched address from the index's blocks alone, with no transaction
twice, and the follower called the node 3 times in 10 seconds on Bitcoin
Core and 40 times on Bitcoin Cash Node. The node's log showed no prune
and no change of its network on the nodes that keep their blocks, and
the prunes on the pruned one; no line of the follower named a watched
address, its script or its key. During each first sync, `/health`,
sampled every 2 ms, named a first sync short of the node's best height,
never a height of the node below the one of its start.

Specs stop the follower at each write of several scenarios, two of
which are the end of a first sync and of a new one, and between their
steps, then start it again, with each of the two first mempool steps:
the store ends as the store of a follower that never stopped, and
every transaction that an answer showed is answered again or named among
the left ids. They do so too for blocks read in ranges, with a small
policy of the seen set that makes merges of one step, flushes of the
base and a merge of a tier in several steps beside the steps, in four
fixed orders of the two threads: the worker writes a step as soon as it
is given, or only when the thread of the steps waits for it, or at once
but puts its result only when the thread of the steps waits for it, so
that a stop at a write between two folds finds the whole file of a step
that no state names, or at once but puts its result once a fold
committed beside it, so that each step in flight sees one fold. The last
two are also stopped by an exception from another thread, as a stop of
the program. There the files of the seen set may differ from those of a
follower that never stopped, as a stop moves where a range of the start
ends, and so when the merges run; the answers, the keys of the seen set
and the rest of the checks are the same, and no file of the seen set
that its state does not name stays. Another spec makes a merge of the
seen set fail after a fold committed: the follower reads every block
after it and folds again, and a start then finds in the seen set the key
of every block that the folds took. The spec of the merges beside the
steps also covers a worker that stops, fails or is refused, a range that
fails with a step in flight, the commit of each kind of step beside a
fold, and a pile bound of 2 runs. A third asks the routes through the
readers of the follower after each of 12 blocks and 12 transactions of
the mempool: each answer is the answer of the routes on the wallet and
the mempool of that moment.

**Checked on testnet4.** A first sync from an empty folder to height
165,192, for 400 addresses of the chain with 103,451 transactions in
all, gave for each address the balance, the transactions and the
unspent outputs that the whole index gave at the same block, across
four runs of the release build, the first three ended by a signal. The
last run held 178 MB at most, and the folder holds 127 MB.

**Checked on mainnet.** On 2026-12-12, the release build of f5048f5 ran
wallet mode with `--node` on a Bitcoin Core node of mainnet that keeps
its blocks, on a quiet machine of 24 cores, with the three accounts of
the test wallet of BIP 39 and `--yes`:

| What | Measured |
|---|---|
| First sync, blocks 0 to 979,857 | 1,351 s (23 minutes) |
| Processor during the sync | 2,920 s, 2.16 cores on average |
| Largest resident memory | 950 MB (885 MB in the samples of the sync, one a minute) |
| Largest memory written by the program (`Private_Dirty`) | 532 MB during the sync |
| The folder at the end | 7.44 GB, its largest size in the samples, of which 7.14 GB of the seen set (1.57 billion fingerprints of 64 bits, in 167 files) |
| `/health`, then a balance | 503 and 400 in each of 22 samples of the sync, 200 and 200 after it |

The speed costs memory: more blocks wait for the thread of the action,
with their sorted arrays; the tip layer is larger before a fold of 432
blocks; and the worker writes a step while the blocks go on.

On 2026-12-25 the same sync, to height 980,305 of a node with its network
off, compared the program of 5a2f893 with the one whose readers use the
memory of a block again ("The memory of a block"), ask earlier, and whose
merges do not wait ("The merges of the seen set"), and whose hand-over of a
block wakes one thread ("A range"). One run each; a run of the second program
before its new hand-over took 991 s, with 791 MB at most:

| What | Before | After |
|---|---|---|
| First sync | 1,245 s | 946 s (16 minutes) |
| Processor during the sync | 2,808 s | 2,168 s |
| Largest resident memory | 915 MB | 902 MB |
| Mean resident memory | 687 MB | 460 MB |
| Longest time with no new block | 40 s | 8.5 s |

The files of the wallet index had the same bytes, but for the runs of the
seen set, which merge in another order now, and the manifest that names
them.

Later that day the sync no longer wrote `recent-ids` at each block of the
wallet ([wallet-index.md](wallet-index.md), "The recent ids during a
sync"): 887 s (15 minutes), against 966 s for the program before it, one
run each, one after the other. That evening the readers also asked for each
block ahead ([rest.md](rest.md), "The next block asked ahead"): 771 and 763 s
(13 minutes), against 909 and 907 s without it. The files outside the seen
set had the same bytes each time.

Then it followed the node for a minute, and stopped on SIGTERM with
the exit code 0. The node kept its blocks and its network in each of
24 samples. Under the node's folder, the program opened only the
cookie, 2,341 times, to read it: no call that can write, and no lock
(`strace`). In the folder, only the node's own files changed (its log,
its peers). The answers at height 978,084, the height of a whole index
of the same node, were those of the whole index for the 90 addresses of
the window that have transactions (one of them only above that height)
and for 50 that have none: 496 transactions, 60,043 fields, no
difference; 4 transactions above that height were left out. The seen
set of that sync held the fingerprint of each of the 1,566,177,080 keys
of the address file of the whole index, none missing: the benchmark
`seen-set check` walked that file against the set, in a folder of links
to its files. The whole index, opened read-only by the benchmarks
`answers` and `seen-set`, was unchanged after the checks. Not tried:
the node that the indexer runs, on mainnet.
