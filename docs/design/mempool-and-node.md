# The mempool and the node

The indexer talks to the node in three ways:

- **Files**: `blk*.dat`, `rev*.dat` and `xor.dat`, read only.
- **ZeroMQ `sequence` channel** (`Node.Zmq`, `Node.Sequence`): every
  change of the best block and of the mempool, in the node's order, each
  message with a counter. A gap in the counter is a lost message. The
  subscriber is a copy of `NodeZmq.hs` of haskoin-store: ZMTP 3.0 with no
  encryption, on the sockets of the package `network`, so the user
  installs no library of ZeroMQ (decision 7). The indexer asks the node
  where it publishes (`getzmqnotifications`), so no option names it.
- **RPC** (`Node.Rpc`): `getbestblockhash`; `getrawmempool false true`,
  the ids of the mempool and the sequence of its next change;
  `getmempoolinfo` before that list, for whether the node has loaded
  the mempool of its drive;
  `getrawtransaction` and `getmempoolentry`, a transaction and the second
  it came, 500 in one request; `getconnectioncount` and
  `getblockchaininfo` every 10 s, and at once when blocks leave the
  chain, for `/health`; `getnetworkinfo` at the
  start and every 10 s, for the program and the version of the node: the
  start refuses a node of the other chain (decision 2, edge case 24);
  `sendrawtransaction` for `POST /transactions`. The RPC gives the reason when the node refuses a
  transaction, which a peer never learns. The indexer reads an error of
  `sendrawtransaction` by its code (`nodeSaid`): −27, which both nodes give
  when a block of their chain holds the transaction, is answered 200 with
  the id alone, as haskoin-store answers it; −26 with the reason
  `txn-already-known` is the same, and with `txn-already-in-mempool` the
  node has it (202); any other error is a refusal (400), also one whose
  words say "already". A node that is still loading (error −28), or a
  Bitcoin Cash Node past its date of expiry (−100), did not look at the
  transaction: the indexer answers 500, as for a node that cannot be
  reached. Decision 4 lists where haskoin-store differs. The indexer reads the node's
  cookie file at each request, so the user sets no password, and a node
  that starts again is reached with its new cookie. A node of Bitcoin
  Cash has no channel `sequence` and is followed another way: see
  "Following a node of Bitcoin Cash" below.

**What the node says.** A regtest node of Bitcoin Core 32.1 recorded the
messages of each case (`test/data/sequence/README.md`): `C` when a block
joins the best chain, `D` when one leaves it, `A` when a transaction
enters the mempool and `R` when one leaves it for another reason than a
block, the last two with the sequence of the mempool. The transactions
that a block confirms leave with no message. A replacement by fee is the
`R` of the old transaction, then the `A` of the new one. A transaction in
conflict with a new block leaves with an `R` before the `C` of the block.
After a block leaves the chain, its transactions that the new chain does
not hold come back with an `A` each, after the `C` of the new chain.

**The order of the changes** (`Follow.Node`). The mempool and the best
block change together, and an answer must count each transaction once.
So one thread, the loop of the follower, makes every change of the
layers in the order of the node. A second thread only listens: it reads
the channel into a queue as fast as the node writes, so that the node
drops nothing while the loop follows a block, and it connects again when
the connection ends. The loop takes the messages up to the next change of
the chain, makes the changes of the mempool before it with one request
for the transactions that came, and then follows the block; of several
`C` in a row, the last one only, since the loop reads the node's chain
up to it anyway. Each block
takes its transactions out of the mempool, and those that spend what it
spends, in the same value of the layers. This gives:

- **Nothing counted twice.** A transaction is read from the node when its
  change is made, after the blocks before it. One that a block confirmed
  meanwhile is no longer in the node's mempool, so it does not join. A
  `C` of a block that the layers hold already is skipped: after a `D`,
  the loop follows the best block that the RPC names, which may be ahead
  of the messages.
- **Nothing lost.** A message that the node dropped shows in the counter.
  The indexer then reads the whole mempool again, as at each connection,
  and as after a new block while a transaction is held (below):
  the list of ids between two reads of the best block that agree, then
  that block followed, then the transactions read, 500 in a request and 4
  requests at once, then the outputs that they spend found, and the new
  mempool replaces the old one whole. The messages that came meanwhile
  wait in the queue, and a change below the sequence of the list is in
  it already, so it is skipped.
- **No part of a mempool taken for the whole.** After its start, a node
  answers its RPC while it still loads the mempool that it kept on its
  drive (`mempool.dat`), for up to some minutes on mainnet. Its list is
  then the part loaded so far, and nothing says later that it was not
  whole: a regtest node of Bitcoin Core 32.1 that started again with
  1,880 transactions on its drive listed 40 of them 0.13 s after its
  start, and said `"loaded": false` (2026-12-19). A wallet that syncs
  then takes its unconfirmed payment for one that the network forgot.
  So the indexer asks `getmempoolinfo` before each whole read, and on
  Bitcoin Cash before each comparison after a connection: while the node
  says `"loaded": false`, the indexer lists nothing, the stage stays
  that of a mempool being read (0 of 0 transactions), which `/health`
  shows as `restoring`, and it asks again every 5 seconds. An answer
  with no such field counts as loaded. Wallet mode has the same rule: it
  is in the follower of the node, which both modes run.
- **A queue with a bound** (`Node.Inbox`). The loop reads the queue only
  at its wakes, and a wake may wait for minutes: while the node of a
  wallet index downloads the chain, the index reads its blocks in one
  long catch-up, and the node connects hundreds of blocks a second.
  Bitcoin Cash Node also says a `hashtx` for each transaction of each
  block. With no bound, the queue kept a message for each block, and a
  first sync of wallet mode with the indexer's own node held 21 GB on
  Bitcoin mainnet (2026-12-14), against 1 GB from a node that had the
  chain. A waiting message holds about 2 kB of resident memory, far more
  than its objects: their bytes are pinned, and a block of pinned memory
  stays while one of its objects lives. The queue now keeps 20,000
  messages at most, about 40 MB. Past that it keeps a mark, and drops
  the messages after it until the loop takes the mark, as the node does
  for a slow reader. The loop takes the mark for a lost message, and
  reads the whole mempool again (Bitcoin Cash: compares it): cheap while
  the node downloads, since its mempool is empty. On testnet4, the first
  sync with the indexer's own node held at most 309 MB with the bound
  and 634 MB without, and 292 MB from the user's node. On mainnet, the
  first 20 minutes of the same sync (to height 442,123) held at most
  633 MB with the bound, where the run without it held 10.4 GB at the
  same time. The whole sync with the bound held at most 895 MB
  (2026-12-15, to height 980,233), as much as a sync from a node that
  has the chain.

Two short windows remain, where an answer misses a transaction for a
moment, and never counts one twice. A transaction in conflict with a new
block leaves with its `R`, which comes before the block: until the call
that follows the block ends, 0.2 s on mainnet, the output that both
spend shows as unspent. The transactions of a block that left the chain
come back with their `A` after the new chain: between the call that
drops the block and the request for those transactions, they are in no
layer. Both are the order in which the node says the changes; making the
changes of the mempool and the block in one publication would close the
first window, at the cost of holding the mempool changes during the
call.

**What follows the node, and what keeps the state** (`Keeper` of
`Follow.Node`). The follower of the node talks to the node: the channel,
its counters and gaps, the whole reads of the mempool, the hints and the
comparisons of Bitcoin Cash, and the RPC reads of the transactions that
came. What it changes is kept by a keeper, a record of functions given
at the start: the state of now, whether it holds a block, or a
transaction in a block above the settled ones, its best block and its
mempool, and four changes of the mempool, made from the bytes and the
seconds that the node gave. The keeper of the whole index
(`wholeIndex`) is its layers, with the code that made these changes
before. Wallet mode is to follow the same node with this code and a
keeper of its own. A record and not a class: the calls through it are a
few for each run of the node's changes, beside the RPC request of that
run, and with no class the module is compiled once. Measured on regtest
(2026-12-07, 2,000 transactions sent one by one, then blocks), the
record showed no cost: processor time and allocation were the same as
before within the spread of the runs.

**The mempool layer** (`Layers.Mempool`). For each transaction: its
bytes, the second it came, as the node's `getmempoolentry` gives it, the
amount and script of each output that it spends, and where each of its
own outputs starts in its bytes, 4 bytes for each output
(`Layers.Outputs`). These outputs are found in the transactions that come
with it, then in the mempool layer, then in the tip layer and the settled
files. An output of the first two is read in the bytes of its
transaction, at its place, with no decode of the transaction. The walk
that finds the places takes the bytes only when they are one whole
transaction, as the decoder of haskoin-core does: a transaction can
never take an output from bytes that do not decode. A transaction that
spends an output found nowhere is left out and counted ("held" in
`/health`): it cannot happen with a node whose chain the index follows,
except while the node changes between two questions of the indexer. The
case that matters: a block confirms a parent just before the indexer
asks the node for the parent and its child, in a read of the whole
mempool or after their messages. The node then gives the child alone,
and the output that it spends is in a block that the index has not
followed yet. The node says nothing more of the child. So, on Bitcoin,
while the whole index holds a transaction, it reads the node's whole
mempool again once it has followed a new block
(`Follow.Node.heldAtNewBlock`): the child joins, and the count is set
anew. It reads once for each new block, not at once and not on a clock:
a transaction that can never join costs one read of about 2 s every
block, and not a load of the node's RPC without end. On Bitcoin Cash,
the comparison after each new best block does the same; wallet mode
keeps the transactions that wait, and tries them again at each change
of the mempool.
Maps by id, by spent output, and by address key give each answer what it
joins: the history of an address, newest first, then the chain; its
balance, by the rules of haskoin-store (`applySummary` of its
`Pooled.hs`); its unspent outputs; the spender of an output; the
transaction itself, with `MemRef` and the second it came.

**The cost of a change.** Bitcoin Core limits how many unconfirmed
ancestors and descendants a transaction may have. A node of Bitcoin Cash
does not: its mempool may hold a parent with thousands of children, or a
chain of thousands. So a change of the layer costs what it changes, not
what the family of the transaction holds. A transaction that comes costs
the lookups of its inputs and outputs in the maps, and one walk of its
bytes for the places of its outputs. An output that it spends in the
mempool is read at its place: a child costs the same whatever the size of
its parent. A whole mempool read costs the bytes of its transactions
once. A block that conflicts with a transaction of the mempool removes it
with its descendants, found in one walk that takes each of them, and each
input that spends one of them, once (`descendants`).

An answer for an address costs what the mempool holds for it, as in
haskoin-store: its unspent outputs are read each at its place, and its
balance sums what the mempool pays it and spends of it, which
haskoin-store keeps as a sum (`MemSummary`).

The indexer keeps no transaction that left the mempool without a block.
haskoin-store keeps it and marks it deleted. `hw` treats both the same:
`deadTransactions` of `Sync.hs` of haskoin-wallet marks dead a
transaction that the store reports deleted or does not return.

**Health.** `/health` answers in the format of Haskoin Store 3, the
type `Health` of `Haskoin.Store.Data` in haskoin-client, in the
bytes of its encoder: a list of checks, each with a type, a state (passing,
degraded, failing), a text for people and data for programs. The status
is 200 when no check fails, and 503 with `Retry-After: 5` when one
does; every answer has `Cache-Control: no-store`. haskoin-wallet reads
the indexer and Haskoin Store with the same code: it needs the check
`service`, for the network, refuses a report with a check that fails,
with a reason from the data of that check, and waits while the check
`mempool` says that the mempool is not synced.

Each state of the indexer is said with the check and the data that
Haskoin Store has for the same state (`Web.Health`), and the state of
each check is the one that haskoin-core judges from its data
(`nodeCheck`, `blocksCheck`, `mempoolCheck`). The texts are the
indexer's own, since those of haskoin-core name Haskoin Store, its
database and its fleet.

The report is written by the indexer (`healthJson` of `Web.Json`), as
the other answers of the routes, with the bytes of the encoder of
haskoin-core: the encoding alone of a healthy report of 1,052 bytes took
1.04 µs and 16.0 kB allocated, against 2.68 µs and 35.9 kB for
haskoin-core (`-O2`, one core, 2026-12-15). Its texts are escaped by
the writer of a string of aeson, then in use (bytewise's now): a copy with no escape at all took only
0.1 µs less. The time of the check `service` comes from the calendar of
the library `time` (`toGregorian`), as in haskoin-core.

From 2026-12-13 to 2026-12-15 the indexer wrote only the object of the
report and the check `service`, with aeson: the encoder of haskoin-core
then wrote the time of the check `service` with `formatTime` of the
library `time`, which reads its format at each call, 2.9 µs and 22.9 kB
allocated of the 7.7 µs of a report. A whole answer of the application,
called in the process with no server, took 3.8 µs and 49.1 kB, against
8.3 µs and 67.0 kB (release build, one core, quiet machine, 2026-12-13).
haskoin-core 4.0.0 writes that time from the calendar (its
`isoTime`), and that copy was then slower than haskoin-core. The whole
answer was not timed again. The specs compare `healthJson` with
haskoin-core on generated reports of every type of check and on the
reports of every stage of the node at 2,011 times that cross leap days,
ends of years, centuries that are no leap years and the year 10000; they
pin whole answers as literals.

- `service`: the version, the network, the time.
- `node`: `rpc`, the node answered the last time that the indexer asked
  for its peers and its best header (`getnetworkinfo`,
  `getblockchaininfo`, every 10 s); `zmq`, the indexer hears the node's
  notifications (it reads the whole mempool or follows it); `synced`,
  the node is past its first download. Each fails the check when false.
  The text is the line of the log for the stage of the node.
- `blocks`: the node's best header and the best block of the layers. It
  fails more than 3 blocks behind, when the best block is older than the
  limit, and while the node's best header is not known (`headers` is
  `null`), as in Haskoin Store. The node's best header is asked every 10
  s, so a block may come after it: the indexer then gives that block as
  the best header, which the comparison with haskoin-store showed after
  a reorganisation. The best header can also go down: a node lowers it
  at once when it takes blocks back by hand (`invalidateblock`). Until
  the next question, the check judged the new, lower best block against
  the old header, and failed more than 3 blocks below it. So when blocks
  leave the chain, the follower asks the node again for its best header
  before it publishes the new best block (`Follow.Node.renewFacts`), in
  both modes: no answer sees the new best block with the old header. A
  block that only joins the chain costs no question.
- `mempool`: `synced`, the indexer has the node's whole mempool;
  `primed`, it had it once since its start; `restoring`, the answers may
  lack transactions of the node's mempool (below); `pending`, the transactions
  of a whole read still to read, against 10,000; `held`, those that
  spend outputs found nowhere; the age of the last transaction or block
  against `--tx-timeout`. It never fails, as in Haskoin Store: it is
  degraded past either limit.

So while the whole mempool is read, the report is healthy, not synced
and `restoring`, and `hw` waits; while the RPC does not answer or the
notifications are not heard, the check of the node fails.

**`restoring`.** A later `hw` syncs from a server whose mempool is only
not `synced`, and refuses one whose mempool is `restoring` or whose
checks fail. A sync while the answers lack one of the wallet's
unconfirmed transactions takes it for a transaction that the network
forgot. So every state where the answers may lack a transaction of the
node's mempool fails a check or says `restoring`
(`Web.Health.mempoolHealth`): the read of the whole mempool, at a start
and after a lost message; transactions held for an output found
nowhere; in wallet mode, a node behind the index and a node that
disagrees with itself (`Web.Health.Course`). No state is only not
`synced`. Haskoin Store 3 says `restoring` only from a reorganisation
to the end of its next whole read of the node's mempool. The indexer
makes no such read: Bitcoin Core names the transactions that come back
in its notifications, and Bitcoin Cash Node is compared after each new
best block. Between the step that takes a block off the chain and the
next change of the mempool the answers lack them for a moment, which
`/health` does not say; to say it would change the follower of the
node, and is left open. Before
haskoin-core 4.0.0, the format of haskoin-store-data had no such state:
the indexer counted no peer of the node then, to fail the report.

What the indexer does not copy from Haskoin Store 3, and why:

- No check `database`, `fleet` or `prices`: the indexer has none of
  them, and the rules of the format ask a reader to need no check.
- No check of the node's peers, as Haskoin Store 3: a node with no peer
  shows in its best block, which gets old.
- The age of the best block is never negative, as in Haskoin Store,
  which also counts the age of a block dated ahead of the clock from
  when it first heard of it. The indexer does not keep that time: a
  node that stops getting blocks after one dated ahead fails the check
  up to 2 hours later than there.
- The text of a healthy report is the text of the check of the blocks,
  then those of the mempool when it is not synced or may lack
  transactions. The sentences of haskoin-core speak of a store, and of a
  reorganisation as the one reason that the mempool may lack
  transactions.

`synced` of a regtest node is true, as in Haskoin Store since 2026-12-13
(`nodeSynced`; `Follow.Node.inFirstDownload`): the node's
`initialblockdownload` says only that its best block is more than a day
old, and a node of a new regtest chain gives it as true until a block is
mined. Before, the indexer took it on regtest from a node with peers.

The limit of the age of the best block follows the network, with the
figures of Haskoin Store, unless `--block-timeout` gives one, or `-1`
for no limit: 4 hours on Bitcoin, 8 hours on Bitcoin Cash, and 90
minutes on Bitcoin Cash once its blocks are one minute apart, in May
2027. On regtest there is none, as in Haskoin Store: its blocks come only
when asked for. With no limit, `max-age` is `-1`. The report takes
that switch from the layers, which hold it for the subsidy of a block
too ("The one-minute blocks of Bitcoin Cash"): it reads no block.

**Without the channel.** A node that publishes no `sequence` channel, or
whose RPC does not answer, is followed through its files every 5 seconds,
as before step 5, with no mempool. The indexer logs the trouble once,
with the line to add to `bitcoin.conf` when the channel is missing, asks
the node again every 5 seconds, and connects by itself when it can.

## Measured on mainnet

The program, built for release, inside 4 cores and 8 GB (`systemd-run
--scope -p MemoryMax=8G`, `taskset -c 0-3`), on a copy of the index of
978,084, with a node of Bitcoin Core 32.1 at 978,230, on a machine that
was not idle (a load of 0 to 7):

- **The start.** The server listened 20 to 22 s after the start: the walk
  of the node's files and the 146 blocks of the tip layer. The walk then
  read 8 files at once; with the 64 files at once of the program now it
  takes 4.4 s instead of 14.4 s with the node's files out of the cache
  ("Following the chain"). The whole mempool, 32,093 to 32,511
  transactions, was then read in 1.9 to 2.0 s: `/health` said `syncing`
  for that time, then `synced`. None was held.
- **The memory of the mempool.** The live data of the heap after the
  start (`+RTS -S`) was 648 MB with a mempool of 32,256 transactions:
  the mempool layer holds about 55 MB, 1.7 kB for each transaction, its
  bytes included. The read of the whole mempool raised the live data to
  722 MB for a moment.
- **Over 1.6 hours.** The node published 29,259 messages with no gap in
  the counter. The indexer followed the 11 blocks at their message, read
  the whole mempool only at its start, held no transaction, and `/health`
  answered 200 at each of 192 asks. Its resident memory went from 1,775 MB
  after the start to 837 to 1,095 MB, with a mempool of 25,500 to 33,000
  transactions.
- **The answers.** 1,000 transactions of the node's mempool, chosen at
  random, were asked of the indexer: all had the fee, the amount of each
  input and output, the size, the weight and the second that the node
  gives. Twice, the indexer was asked for every transaction of the node's
  mempool, 28,873 and 31,495: it gave each one, as unconfirmed.

## Measured in memory: the families of Bitcoin Cash

On 2026-12-06, a program apart (not in the repository) ran the code of
the mempool layer, built for release, on the regtest index, with
transactions that it made in memory: no node and no drive, 4 cores.
Processor time, before and after the change that made a child cost the
same whatever the size of its parent:

| Shape | N | Before | After |
|-------|---|--------|-------|
| A parent of N outputs, then its N children, one call each | 10,000 | 18.1 s | 0.094 s |
| | 50,000 | 517 s | 0.51 s |
| The same family read as a whole mempool | 10,000 | 16.4 s | 0.025 s |
| | 50,000 | 520 s | 0.135 s |
| The unspent outputs of an address that one parent pays N times | 50,000 | 2.09 s | 0.0012 s |
| A block in conflict with the parent of N outputs, which leaves with its N children | 50,000 | 18.7 s | 0.59 s |
| A chain of N, one call each | 50,000 | 0.68 s | 0.62 s |

Before, each child decoded its parent, whose size grows with N: the time
grew as N², and the parent of 50,000 outputs made 2.5 TB of allocation for
one read of the whole mempool. After, a child costs 8 to 10 µs whatever N.
Such a parent is not standard for Bitcoin Core, whose transactions are at
most 100 kB, about 3,000 outputs. In the block of the parent of 50,000
outputs, the walk that finds the descendants took 17.5 s before: it put
each child at the end of the list still to see, which it copied. It takes
0.054 s after.

On a mempool of 30,000 transactions shaped like the mempool of mainnet
(1 to 3 inputs and 1 to 3 outputs, a tenth in chains of 2 to 4), the
time did not change beyond the spread of the runs: a transaction that
comes, 1.4 s for all; a whole mempool read, 0.27 to 0.28 s. The walk of
the bytes for the places of the outputs takes 24 ns a transaction of this
shape, and 27 ns with a witness of two items for each input. The places
cost 48.6 bytes of live memory a transaction of this mempool: 3 words in
the member, and an array of 16 bytes and the places. On the 1.7 kB that a
transaction of mainnet costs ("Measured on mainnet"), that is 3%.

## Following a node of Bitcoin Cash

Bitcoin Cash Node has no channel `sequence`. It publishes `hashtx` and
`hashblock`, each topic with a counter of its own (`Node.Hints`). A
regtest node of Bitcoin Cash Node 29.2.0 recorded what it says
(`test/data/bch-notify/README.md`): a `hashtx` when a transaction enters
the mempool, for each transaction of a block that joins or leaves the
chain, and for each transaction of the mempool again when a block
leaves; a `hashblock` for the new best block only, and none when blocks
only leave the chain. No message says that a transaction left the
mempool without a block: in conflict with a block, expired, or evicted
from a full mempool. So the indexer follows such a node in a second way
(`Follow.Node`; the field `way` of the program in `Networks`): each
message is a hint that the RPC checks, and a comparison with the list
of the node's mempool finds what no message says. The way of Bitcoin
Core does not change: no new call, no timer.

- **A hint of a transaction that the indexer has costs nothing.** A
  `hashtx` of a transaction of the mempool layer or of a block of the
  tip layer makes no call, and a transaction of the mempool keeps the
  second it came. The others are asked of the node, 500 at most in one
  request of `getmempoolentry`, then one of `getrawtransaction` for
  those that the node's mempool has. With no index of transactions,
  Bitcoin Cash Node answers `getrawtransaction` of a confirmed
  transaction by reading its whole block, under its main lock
  (`GetTransaction` of its `validation.cpp`), and most ids that the
  indexer does not know are those of a block that the node has just
  connected. More than 500 unknown ids at once, as a block of
  transactions that the indexer never saw gives, make a comparison
  instead.
- **The block first.** The node names each transaction of a block before
  the block, on the same address, so the indexer needs both topics on
  one address. A `hashblock` of a block that the layers do not have
  makes the loop follow that block first, and the hints that came with
  it are dropped: those of the block are known then, and the comparison
  after the block covers the others. A reorganisation of several blocks
  has one `hashblock`, of its last block, which the loop follows as any
  best block that the RPC names, from the fork. A block that only leaves
  the chain has no `hashblock`, but the node names its coinbase again: a
  hint of a transaction of the tip layer makes the indexer ask the RPC
  for the best block, and the loop follows it.
- **Hints commute with blocks.** A hint asks the node for the state of a
  transaction now, and adds it only if the node's mempool has it and the
  layers do not. The loop makes both the hints and the follow of each
  block, which takes the transactions of the block and those in conflict
  with it out of the mempool. A transaction read just before the node
  connects its block joins, and leaves with the block: nothing is counted
  twice. A transaction of a block that left the chain at the node is not
  asked while the tip layer holds the block: the comparison after the
  loop follows the change adds it.
- **The comparison.** The indexer lists the node's mempool
  (`getrawmempool`) between two reads of its best block that agree, and
  applies the list only when the layers end at that block: else the loop
  follows that block first. While the node is behind the settled blocks
  of the index, the layers never end at its block: no list is applied,
  and the timing waits 5 seconds between two lists ("A node that is
  behind" of "Following the chain"). The node changes its mempool and its best
  block under one lock, so a list of the best block of the layers holds
  no transaction of their chain. The ids of the list that the indexer
  does not have are read as a whole mempool is read; the transactions of
  the mempool layer that the list lacks leave, with every transaction
  that spends their outputs. A comparison runs at each connection, from
  an empty mempool at the first, and when the RPC answers again after a
  failure: `/health` says that the mempool is not synced until it ends. It
  runs too after each change of the best block of the layers, every 30
  seconds, and at once when a counter shows a lost message.
- **The time of a transaction** is the node's (`getmempoolentry`), read
  when the transaction joins, as with Bitcoin Core, and kept while the
  transaction stays: a comparison after the node starts again keeps it
  too, though the node may then give the transaction a later second
  (seen on a regtest node). With Bitcoin Core the indexer reads the
  whole mempool again at that connection, and takes the node's seconds.
  haskoin-store times a transaction by its own clock when it hears of
  it.

What the indexer cannot know, and for how long. A transaction that left
the node's mempool without a block stays in the mempool layer until the
next comparison: 30 seconds at most. A lost message shows in the counter
at the next message of its topic, which starts a whole comparison at
once; a lost `hashblock` with no message after it waits for the next
comparison.

**Lost messages are normal operation.** The node keeps 1,000 messages at
most for the indexer, the default of its ZeroMQ library, which Bitcoin
Cash Node has no option for: on a busy day, each block of more
transactions loses some. So a lost message does not make `/health`
fail: the indexer is already up to 30 seconds behind the node on the
transactions that leave its mempool with no message, and a gap adds
less doubt than that, for the time of one comparison. The log says it
once, at the first gap since the indexer connected to the node: that
messages were lost, that the indexer compared its whole mempool, and
that this is expected at each block of more than 1,000 transactions.
`/health` says that the mempool is not synced while the first
comparison of a connection runs, and fails while the notifications are
not heard, while the RPC fails, and when the node is past its date of
expiry; a comparison after a gap that fails is a
failure of the RPC.

While the notifications are not heard, the indexer follows the node's
files every 5 seconds and compares its mempool every 30 seconds. A node
that does not publish both topics on one address is followed so, and the
indexer says which lines of its `bitcoin.conf` to set: the address of
the topic that it publishes, or port 28342 when it publishes neither,
which no default of Bitcoin Core or of Bitcoin Cash Node uses.

**A node past its date of expiry.** A release of Bitcoin Cash Node
expires at the next upgrade of the network: on mainnet, 29.2.0 on
2027-05-15 at 12:00 UTC (`software_expiration_time` of
`getblockchaininfo`). From then it refuses every call of its RPC, with
the error -100, until it is updated or started with `expire=0`. The
indexer finds it at its next call, within 30 seconds, and then says so
in its log and in `/health`, which fails: the
mempool may lack transactions and miss blocks. It keeps its layers as
they are and answers from them, follows neither the node's files nor
its messages, and asks the node every 5 seconds until it answers, to
compare its whole mempool then. Its log warns once a day from 30 days
before the date, as the node's own log does. A node that is still
loading (-28) is a node whose RPC does not answer yet, as with Bitcoin
Core. The node that the indexer runs expires the same way, and the
lines then say what to do in its case ("The node that the indexer
runs").

Rejected:

- **The whole mempool at each block**, as at a connection: the bytes of
  every transaction for each block, where a list of ids costs 67 bytes a
  transaction.
- **`rawtx` instead of `hashtx`**: it saves one request for a new
  transaction, but brings the bytes of every transaction of each block
  again, and the second it came still needs `getmempoolentry`.
- **`getrawtransaction` alone for each hint**: a whole block read from
  the node's drive for each id of a block that the indexer does not have
  yet.
- **`hashds`**, the proofs of a double spend: they say that a conflict
  was seen, not which transaction left.
- **A comparison on a timer alone**: a block in conflict with the
  mempool would leave the spent outputs of its conflicts in the mempool
  layer until the next comparison. One after each block costs a list.
- **Each topic on its own address**: two sockets give no order between
  the messages of a block and its `hashblock`.

Measured on 2026-12-06, with the indexer built for release on 4 cores
(`bench/check/mempool_measure.py` on regtest). On the mainnet node of
Bitcoin Cash, the list of a mempool of 206 transactions was 13,835 bytes,
read in 0.26 to 1.68 ms. On a regtest node of Bitcoin Cash Node 29.2.0
with mempools of transactions of one input and one output:

| Mempool | List | Read of the list | Start, whole mempool read | Processor time of a comparison |
|---------|------|------------------|---------------------------|--------------------------------|
| 1,000 | 67,033 bytes | 0.24 to 0.38 ms | 0.6 s | 0.002 s |
| 10,000 | 670,033 bytes | 1.49 to 1.90 ms | 0.6 s | 0.038 s |
| 100,000 | 6,700,033 bytes | 26.9 to 28.1 ms | 3.8 s | 0.67 s |

At 100,000 transactions, 500 times the mempool of mainnet that day, the
comparisons every 30 seconds take 2.2% of one core; at the size of
mainnet, less than 1 ms each. A block of 10,000 transactions of the
mempool was followed 0.64 s after the node made it, and one of 10,000 that
the indexer never saw 0.04 s after the node took it. Each of these blocks
made the node drop messages, and the indexer compared its whole mempool:
no call for each transaction. On regtest nodes of Bitcoin Cash Node
(`bench/check/mempool_trial.py --net bchreg`, which also runs on Bitcoin
Core), the indexer agreed with the node at the first check, 0.02 to 0.1 s
after a transaction came, a block, a reorganisation, a block that only
left the chain, and a block of 600 transactions never seen; 0.33 s after
messages were lost; 21.8 and 29.2 s after transactions were evicted or
expired, with no message; and 2.4 s after the node started again. It
found the node past its date of expiry 18.8 s after the date.

**haskoin-store does not see these departures.** haskoin-store 2.1.0
hears of the transactions of Bitcoin Cash Node as its peer and through
its RPC, and keeps a transaction that the node evicted or let expire as
unconfirmed, not deleted, though it reads the node's whole mempool every
minute. On a regtest node, it still gave such a transaction after four
of these reads, 2.5 minutes after the node evicted it, and forgot it
only when its shared mempool started again, because its chain moved by
more than 50 blocks at once. Meanwhile `hw` sees through it a payment
that no block will hold. The indexer forgets the transaction at its
next comparison, and agrees with the node's unspent outputs. The
comparison with haskoin-store counts these answers apart (decision 4).
Haskoin Store 3 reads the node's mempool again after each of its blocks,
and keeps such a transaction until then (its `docs/mempool-mirror.md`):
in the comparison of 2026-12-12 it still gave the evicted transaction
90 s after the node evicted it.

## The one-minute blocks of Bitcoin Cash

**The problem.** The upgrade of May 2027 makes the blocks of Bitcoin
Cash one minute apart (CHIP-2025-03 "Faster Blocks" 1.3.1). A chain
switches at its first block whose median time, of that block and of the
10 below it, is at or after 1,810,382,400 (2027-05-15 at 12:00 UTC):
the activation block. That block is still a ten-minute block, and each
block above it a one-minute block. The subsidy no longer follows the
height alone. A ten-minute block adds 600 ticks to its chain and a
one-minute block 60; the chunk of a block is (ticks + 599) / 600; its
halvings are chunk / 210,000 (150 on regtest); its subsidy is 50 coins
halved so many times, then a tenth for a one-minute block. So the
subsidy of a block above the switch needs the height of the switch,
which is a fact of the chain, not of the network: a reorganisation can
move it, or take it away, until the activation block is final.

**The design.** `Network.Ticks` of haskoin-core has the arithmetic
(`blockSubsidy`) and the search of the height of the switch from the
times of a chain (`fasterBlocksHeight`), which Haskoin Store uses too:
the indexer rewrites neither. `FasterBlocks` keeps the height from one
chain to the next (`switchAfter`): the chain after a change has the
switch of the chain before it when it still holds the activation
block, since the median time of a block depends on that block and the
10 below it only; otherwise the height is searched again. The layers
hold the height (`Layers`), found by the thread that changes the chain
and published with it, so a question reads it and searches nothing:
the subsidy of `/block/best`, `/block/heights` and `/block/latest`
(`Settled.Blocks`), and the limit of the age of the best block of
`/health`. The table of blocks holds no subsidy, in the settled files
or in the tip layer: the format of the files does not change.

Wallet mode does the same in the value of its follower
(`Wallet.Follow.Steps`): each step that adds or removes a block finds
the switch of the chain after it, before it changes the files of the
wallet, and gives it to the readers with the wallet
(`Wallet.View.walletSwitch`).

**The cost.** On Bitcoin, nothing: the network has no time of a switch,
and no time is read. On Bitcoin Cash before the switch, each change of
the chain reads the times of its 11 newest blocks, in memory. After the
switch, a new block reads nothing; the search, a bisection of 11 times
at each of about 20 heights on mainnet, all in memory in the whole
index, runs at a start, after a fold or a join, which open another
index, and after a reorganisation that takes the activation block out.
In wallet mode the search reads the lines of `blocks.dat` of the folded
blocks, at a start only, or after such a reorganisation.

**Checked against the specification.** The test vectors of the CHIP
(`tests/subsidy`, `tests/ticks`) are the bytes of the files of
haskoin-core. Its spot checks, worked again by hand, are the literals
of `Settled.BlocksSpec`: on a mainnet chain that switched at block
1,000,000, block 1,000,000 pays 312,500,000 satoshis, block 1,000,001
31,250,000, and the next halving comes at block 1,499,991, not at
1,050,000. `FasterBlocksSpec` has the chains of times of the tests of
Haskoin Store, with the heights that they expect, and the routes on the
regtest chain of Bitcoin Cash Node, read on a network that switches it
inside its times: a switch in the settled files, in the tip layer,
taken out by a reorganisation, and settled by a fold. The stale
branches of that chain are 2 blocks long and cannot move the switch, so
`Wallet.Follow.FasterBlocksSpec` moves it with blocks made in the test.
No released node makes one-minute blocks (Bitcoin Cash Node 29.2.0
expires at the upgrade): until one does, no answer about such a block
is compared with a node. Haskoin Store 3 gives the same subsidy for
every block of a regtest chain whose times cross the switch, also after
a reorganisation that moves it (decision 4), on a Bitcoin Cash Node that
takes such blocks with the whole subsidy.

**What was rejected.**

- **The subsidy in the table of blocks**, written when a block joins
  the chain, as Haskoin Store keeps it. It would be right, since the
  subsidy of a block follows from the blocks below it alone. But it
  adds a field to the files, and a search of the switch to the first
  build, for a number that the height of the block and the height of
  the switch give; and `/health` needs the switch all the same.
- **A search at each question**, or at each report of `/health`: about
  230 reads of a time for an answer that reads one line of a table.
- **The height of the switch as a constant, once the upgrade is
  final**: it would need a release of the indexer after the upgrade,
  and would be wrong on testnet4 and regtest.
