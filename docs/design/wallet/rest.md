# Reading through REST

Wallet mode reads the blocks, and the outputs that they spend, through
the REST interface of its node only, also from a node that keeps its
blocks: one way to build a wallet index, whatever the node. It reads no
file of the node, whose formats are not public and which a pruned node
deletes. The whole index keeps reading the files ("The first build").
Once the bytes are in memory, both modes read them with the same code:
the scanner of the first build gives the ids and the places, and its
address key function in C (`outputKey` of `Kernel.ScanRecords` binds it)
gives the address key of each script.

The code is in six modules, which the follower of wallet mode and its
routes call: `Node.Rest.Client` (HTTP), `Node.Rest` (the calls and the
formats of their answers), `Wallet.Rest.Block` (a block and its spent
outputs, checked), `Wallet.Rest.Range` (the blocks from a height on, in
order), `Wallet.Rest.Room` (the memory of a block, used again) and
`Wallet.Rest.Lent` (a block in such memory).

**The calls.** The node serves REST on the port of its RPC, with no
password, when it runs with `-rest=1`; with `-rest=0`, its default, every
path answers 404 with no words, which `restIsOff` tells apart. Wallet
mode asks, in binary form:

| Path | Answer |
|---|---|
| `/rest/chaininfo.json` | the height and the best block of the node's chain, and its prune height |
| `/rest/blockhashbyheight/H.bin` | the hash of the block at a height (Bitcoin Cash Node since 29.2.0) |
| `/rest/block/HASH.bin` | the bytes of the block |
| `/rest/spenttxouts/HASH.bin` | the output that each input of the block spends (Bitcoin Cash Node since 29.1.0) |
| `/rest/headers/1/HASH.bin` | the header, or nothing for a block out of the node's chain |
| `/rest/tx/TXID.bin` | a transaction of the mempool (of the chain too with `-txindex`) |
| `/rest/getutxos/TXID-N/….bin` | up to 15 outputs that the chain has not spent, without the mempool |

The spent outputs are not in the form of the undo files: for each
transaction, coinbase included, the count of its spent outputs, then each
as in a transaction, an amount of 8 bytes and the script field with its
length (`test/data/rest/README.md`). No height, nothing compressed, and
the token prefix of Bitcoin Cash inside the script field, as in a
transaction. So the scanner of the undo files does not read them, and
`spentOutputs` of `Wallet.Rest.Block` does. Both nodes answer 404 with a
line of words for what they do not have, and 503 while they start; the
words are kept in the failure.

**The checks.** Nothing proves that the bytes of an answer are those of
the block asked. A confused node, or a bug of the indexer, would give
wrong answers forever, so `checkBlock` refuses, each with its own failure:

- a header whose double SHA-256 is not the hash asked;
- a block that the scanner refuses, as it is;
- ids whose merkle root is not the one of the header: every byte that an
  id covers is then the one that the header commits to;
- spent outputs of another count of transactions than the block has, a
  transaction with another count of spent outputs than it has inputs (0
  for the coinbase), or bytes after them.

`readRange` checks that each block names the block before it. The spent
outputs are trusted as the whole index trusts the undo files: no hash
covers them, but the counts refuse a list that is shifted or cut.

**The walk.** Once the scanner has the places of the transactions,
`checkSpent` walks the block and its spent outputs: the place, the amount
and the address key of each output, and the place of the outpoint of each
input with the output that it spends. The walk is in C
(`cbits/haskoin_indexer_walk.c`), three calls a block: the form of the
spent outputs, which gives their counts; the block, into arrays of the
size that the scan and those counts give; the spent outputs, into the
same array of inputs. It allocates nothing for each output, and tests each
bound before it reads, also on bytes that do not match their scan. The
walk in Haskell that it replaced, `Wallet.Rest.Reference`, stays as its
definition: the specs compare both, byte for byte, on the blocks of both
fixtures, on blocks made at random, on both damaged at each byte, and on
the bytes of each fixture block with the scan of another; the same
records, or the same refusal with the same words. Records closer than an
output are refused before any write: a defect of the caller, which the
binding raises as an error, since no answer of the node causes it. A record keeps a
place in 32 bits, so spent outputs of 4 GiB or more are refused: wallet
mode would stop at such a block, not keep a wrong place. It refuses them
before it reads them: the bound of the answer, which follows from the
inputs of the block, never passes 4 GiB less one byte. The 780,000
inputs of a block of 32 MB reach that only if they spend 5,500 bytes
each on average; the spent outputs of both chains are a sixth of the
bytes of their blocks (below).

**The client.** HTTP/1.1 GET on a connection that stays open from one
request to the next: three requests a block, a million blocks, would
otherwise be three million connections. The nodes close a connection
idle for 30 s (`-rpcservertimeout`): a request whose connection ended
before any byte of its answer is sent again once, on a new connection.
So is one whose answer waited for its reader, also when the node cut the
answer ("The next block asked ahead").
The body goes into one buffer of the size of its `Content-Length`,
straight from the socket, so a block is never copied; a body above what
the request takes is refused before any memory is taken for it. The
buffer is new, or memory of the caller (`getInto`, for the blocks of a
range: "The memory of a block"). A block
may have 256 MiB, eight times the 32 MB of Bitcoin Cash today. Its spent
outputs may have 10,300 bytes for each of its inputs (`largestSpent`),
which are known once the block is checked: a spent script has 10,000 bytes
at most, and one bound for all blocks would be too low for a block of
Bitcoin Cash of 32 MB, whose inputs can spend 7.8 GB. Every wait has a
bound (60 s). The
failures are kinds that a caller can act on: not found, busy, another
status, unreachable, closed, cut short, too large, timed out, unreadable.
No library: `http-client`, which the RPC uses, gives a body in pieces to
join, and keeps its connections open until the collector finds them,
while Bitcoin Cash Node waits for every open connection before it stops:
the indexer must close them first (`closeConnection`).

**A request sent before the check.** The spent outputs are asked as soon as
the bytes of the block are there. The reader then checks the block while the
node looks for them, and reads the answer after the check, which gives its
bound. Asked after the check, the node would wait for the reader, and then
the reader for the node. `getWhile` of the client does this in one call,
with the check as an action inside, so that the threads of the web server,
which share one connection, still take turns on it. A block that the check
refuses, or a stop of the program during the check, closes the connection:
an answer that nobody read would be the answer that the next request on the
connection gets. Each connection still has one request at a time. The answer
waits in the buffers of the system and of the node, not in memory of the
indexer.

**A range.** `readRange` reads the blocks from a height with one thread
for each connection, each taking the next height, and gives them to an
action in the order of the heights. The action runs in a thread of its
own while the caller waits, and the reading ends and joins it, with the
readers, on every way out. A thread reads a block into memory only within
a window as wide as the count of connections above the block that the
action takes next: with K connections, at most K blocks wait in memory
besides the one that the action has, whatever the speed of the action.
Each height has a slot that its reader fills and the thread of the action
empties, so a block that is ready wakes that thread alone, and a block
that is taken wakes one reader (`Wallet.Rest.HandOver`).
The threads also check the blocks, on as many cores, and apply a
function of the caller to each block, whose result they evaluate whole
before the action gets it beside the block. The follower of wallet mode
makes there what depends on the block alone: the sorted ids of its
transactions and its sorted key sets ("The tip layer"), with the sort
kernel of the first build. Its thread of the steps, which every block
goes through, then only inserts the ids and writes the key sets.
The function is not part of the checks of a block, which also serve
the reads of one block of the tip layer again: those sort nothing that
they would drop. The reading stops
at the first height that it cannot give, with the position to go on
from and why:

- `AtTip`: the node has no block there yet, and its chain still holds
  the block given last;
- `Pruned` or `Missing`: a 404 below or above the prune height of
  `chaininfo`, with the node's words; that is as far as the node tells
  a deleted block from one that it never had;
- `Reorganised`: the block there does not name the block given before it,
  also when read again, and the node's chain no longer holds that block,
  or the chain now ends below without it;
- `PreviousDiffers`: the same, while the node's chain still holds the
  block given before: the node contradicts itself;
- `Stopped`: a request failed, or a block was refused.

What to do then, wait, go back, stop, is the caller's.

**The next block asked ahead.** After the answers of a block, its reader
walks the spent outputs and sorts, and then it waits for the window. All
that time its connection had nothing to do. So a reader takes its next
height as soon as it has both answers of the present block, asks for its
hash, and sends the request for the block (`askAhead` of the client). It
reads the answer after the present block, once the height is in the window.
There are two bounds:

- **Blocks in memory: the window, as before.** With K connections, an answer
  is read only for the K heights from the lowest one that the action has not
  taken. The memory of the indexer does not change.
- **Requests ahead: one unread answer for each connection.** These answers
  wait in the buffers of the system and in the node. With 6 connections,
  these are the bytes of 6 blocks at most: 24 MB on Bitcoin, and 192 MB if 6
  blocks in a row have the 32 MB of Bitcoin Cash. So there is at most one
  height for each reader above the window, and no request goes out for a
  height more than 2K − 1 above the lowest one not taken. No code counts
  this distance: it follows from the one unread answer.

The distance matters. In a trial on 2026-12-25 (readers alone, 20,000 blocks
of mainnet from 880,000 on, two runs each), 12 heights took 22.4 s, where the
readers without early requests took 27.1 s. With early requests inside the
window of 6 they took 27.2 s: the window is full most of the time, so
a reader finds no height to ask for. In the same trial, a real sync of blocks
878,000 to 918,000 took 47.2 s against 56.8 s (two runs each), with the same
largest memory of the indexer. A whole sync took 15 % less time ("The
speed").

The readers cannot lock up. The lowest height that the action has not
taken is always in the window. If a reader has it as its next height, the
present height of that reader was lower, so it is done, and the reader goes
on; and to take a height never waits (`Wallet.Rest.HandOver`).

*An answer that the node cuts.* When the action stands still for long (a
fold, a merge, a slow drive, a laptop that sleeps), nobody reads the
answers. The node then closes the connection after its 30 s. On a node of
testnet4, blocks of 4 MB were whole after 29 s, and cut at 2.6 MB after 32
s. Bitcoin Cash Node does the same: a block of 10.8 MB was whole after 20 s,
and cut at 1.9 MB after 34 s. The client cannot see why a connection ended.
So it asks again, once, on a new connection, where it reads the answer at
once. If that answer ends early too, nobody was late to read it, and it is a
failure of the node, with the same words as for any request. With an action
that stood still for 45 s beside six such answers, a reading of testnet4
went on, where the trial, with no second request, stopped. If the node is
gone, the new connection is refused, which is also what a request gave
before. A node that keeps the connection open and sends nothing is given up
after 60 s and not asked again. Only the answer asked ahead has this second
request: a hash, a mempool transaction or a single block that is cut stays a
failure.

*An answer that nobody will read.* The reading may stop, or read again from
an earlier height. The connection remembers which request has no reader yet,
and any other request closes it and opens a new one. So no answer is taken
for the one of another request, whatever the caller forgets. A reader that is
stopped also closes its connection, or the system would keep up to 4 MB for
it until its next request.

*The chain that changes* between the early request and its answer is the
change between two requests that the reading already handles: the hash is older,
by the time of a few blocks. A node still gives a block that left its chain,
and the next block does not follow it, so the reading ends with
`Reorganised`, as before. No request is made above the top of the range. A
reading that stops before the top has asked for a few blocks for nothing, at
most one hash and one block for each connection.

Rejected:

- A larger window. It gives the readers the same freedom, but each height
  is then a whole block in memory of the indexer, with its records.
- More connections. Each has its reader, its room and a thread of the node,
  and the window grows with them ("The speed").
- Several requests sent on one connection before the first answer. A cut
  would lose all of them, and it would rest on how each node treats a request
  that comes during another one. Now a node never sees that: the next request
  goes out when the answer before it was read whole.
- A clock that tells an answer that waited too long from one that was cut for
  another reason. It would need the timeout of the node, which its owner may
  change, to save one request.

**The memory of a block.** A block of Bitcoin takes 2 to 4 MB in five
arrays while it is read and checked: its bytes, its spent outputs, and the
records of its transactions, outputs and inputs. The arrays were new for
each block. Most of them lived through two small collections, while their
block waited for the action, so only a full collection found them dead:
hundreds of megabytes of dead arrays waited for the next one. The runtime
of GHC then gave their memory back to the system, which cleared it again,
page by page, for the next blocks.

So the arrays of a range are used again. A `Room` holds the memory of the
five arrays of one block, and each serves the next block from its start. A
reader takes a room for each block, and the room is free again when the
action returns. A range has then as many rooms as blocks in memory at once,
7 with 6 connections, and they end with the range, so nothing is held for
long between two readings at the tip. One buffer for each connection would
not do: a connection reads its next block while the action has the one
before. An array above 4 MiB is new, and not kept, so a block of 32 MB of
Bitcoin Cash leaves nothing behind. No block of Bitcoin needs one, but for
spent scripts of a size that nobody uses.

The memory of a room is outside the heap of the collector (`malloc`). The
runtime of GHC takes room for garbage in proportion to the live data: the
old generation grows to twice its live data before a full collection, and
the runtime keeps three to four times the live data after one. So rooms in
the heap cost more than their size. Measured on 2026-12-25 on 40,000 blocks
of mainnet from 878,000 on (6 connections, 4 cores), in MiB; "given back" is
memory that the runtime gave back with `MADV_FREE`, which the system takes
only when it needs it, and counts as resident until then:

| Arrays of a block | Time | Live data | Heap | Given back | Resident memory, mean | Peak |
|---|---|---|---|---|---|---|
| New for each block | 73.1 and 73.9 s | 76 | 373 | 150 | 465 and 476 | 544 and 559 |
| Rooms in the heap | 63.3 to 63.8 s | 115 | 438 | 91 | 476 to 536 | 629 to 662 |
| Rooms outside the heap | 63.6 and 64.3 s | 73 | 332 | 138 | 476 and 479 | 583 and 586 |

The live data, the heap and the memory given back are means of one run each,
with the event log of the collector. A room takes memory for an array in
powers of two, so it grows a few times at most in a whole sync. The collector
frees it, by the finalizer of its pointer, once nothing points to it: also
after an exception, and never while a slice of a block still points there.
A mistake could then show wrong bytes, but never memory that is gone.

Such a mistake is a value that still reads a block after the room has the
next one, which is easy in a lazy language and shows no failure. So the
action does not get the block but a `Lent` one, and can do two things with
it: `look`, whose answer is evaluated whole before anything else runs, or
`copied`, a copy of its own. For nearly every block the action only looks:
the match kernel says that the block has no key of the wallet. A block that
may have one is copied first, so the code that takes its records out may
stay lazy. A single read of a block (`readBlock`) has a new room that nobody
uses again.

**The mempool.** `spentCoins` finds the outputs that a transaction of
the mempool spends: those that the chain has not spent with
`/rest/getutxos`, then the others in their transactions with `/rest/tx`,
which looks in the mempool first. Both are needed: after a
reorganisation, a child in the mempool spends an output of a transaction
that came back to the mempool, which the chain no longer has.

**The tests.** The REST answers of both regtest fixtures were recorded
from scratch nodes of Bitcoin Core 32.1 and Bitcoin Cash Node 29.2.0
started on copies of their block files (`test/data/rest`, 94 KB). A node
in the test process (Warp) serves them, and a test may change what it
holds between two requests, cut an answer, close a connection or keep
silent. Read through it, every block of both chains gives the ids, the
key and amount of every output with an address, the count and sum of all
outputs, and the key and amount of every spent output, that the scan of
the whole index gives from the block and undo files.

**The speed.** Measured on 2026-12-07, the release build on 24 cores, the
node on the same machine, each run alone on a quiet machine. Each connection
works on one block at a time: the hash of the height, the block and its
checks, then its spent outputs and theirs. The reader held 112 to 377 MB of
resident memory in every run. On mainnet, 500 blocks from each height, read
a second time (the first read, partly from the drive, took up to 42 % longer):

| 500 blocks from | MB, with spent outputs | 8 connections | 4 | 1 |
|---|---|---|---|---|
| Bitcoin 500,000 | 609 | 1,237 MB/s | 739 | 208 |
| Bitcoin 781,893, the heaviest 500 | 1,266 | 2,062 MB/s | 1,304 | 412 |
| Bitcoin 977,500 | 948 | 1,312 MB/s | 754 | 198 |
| Bitcoin Cash 500,000 | 46 | 402 MB/s | 291 | 82 |
| Bitcoin Cash 512,572, the heaviest 500 | 1,665 | 1,109 MB/s | 668 | 235 |
| Bitcoin Cash 977,500 | 69 | 486 MB/s | 345 | 102 |

The whole testnet4 chains, from the page cache: Bitcoin Core, 165,193 blocks
and 13.8 GB, in 25.5 s with 8 connections (6,480 blocks a second) and 160.2 s
with 1; Bitcoin Cash Node, 335,516 blocks of 0.9 kB on average, in 10.5 s
with 8 connections (31,887 blocks a second) and 245.4 s with 1. On both
mainnets, the 500 blocks from 500,000 and from 977,500 gave the counts of
outputs and inputs that the whole index has for them.

The processor time of the reader follows the outputs and the inputs more
than the bytes. The walk in C, measured on 2026-12-12 alone on one core of
the development machine, on 16 blocks of Bitcoin mainnet from heights
478,000 to 895,003: 0.65 ms a block and 48 ns for each output or input,
where the walk in Haskell took 1.47 ms and 108 ns, with 0.4 to 0.8 MB
allocated for each block (the arrays of the answer) against 9 to 17 MB. The
address keys took 36 ns of the 48: one SHA-256 of each script. Since
2026-12-25 the walk hashes two scripts at once. On the blocks of 3 files of
mainnet, that took it from 38 to 46 ns an output to 31 to 41 on a
performance core, and changed little (35 to 45 ns) on an efficiency core.
In the program, the check of the spent outputs of
a block took 1.2 ms of a reader's time with the walk in C, against 3.9 ms
(6 readers on 4 cores, blocks 857,000 to 899,000). The node takes 30 to 70 %
of that. With one connection, large blocks keep the reader's thread busy all
the time, and small ones leave it waiting for the node: 730 µs a block on
the testnet4 of Bitcoin Cash Node, for three requests and 200 µs of checks.
With 8 connections the reader takes 2 to 5 cores and the node 1 to 1.7: no
side fills the processors, each connection waits for the node, then checks,
in turn. More connections would read faster, up to the 16 requests that
both nodes serve at once by default (`-rpcthreads`).

A whole first sync, the reading alone: Bitcoin has 787 GB of blocks, about
118 GB of spent outputs (33 bytes an input), 4.04 billion outputs and 3.58
billion inputs, so about 3,200 s of the reader's processor: 12 to 16 minutes
with 8 connections, 1.2 to 1.4 hours with one. Bitcoin Cash has 218 GB of
blocks, about 35 GB of spent outputs, 1.16 billion outputs and 1.03 billion
inputs, about 1,000 s of the processor: 5 to 7 minutes with 8 connections,
25 to 30 with one. What wallet mode does with each block comes on top.

The thread of the action, which does that work, was the limit of a first
sync: with 4 connections and all the work of a block in that thread, the
sync of Bitcoin mainnet took 4,513 s. Changes took work out of it, each
timed by whole syncs of the release build ("Checked on mainnet"):

- The readers sort the ids and the key sets of each block, a fold takes 432
  blocks while the index is far behind the node, and a worker writes the
  merges of the seen set beside the thread: 2,511 s with 6 connections.
- A kernel in C asks the keys of the whole block against the window first
  ("The tip layer", "The match of a block"), and the walk of a block is in
  C: 2,111 s. The kernels cut the processor time by a third and a block by
  a fifth on blocks 857,000 to 899,000.
- A fold commits beside a merge step of the seen set that the worker writes,
  since a step takes the name of its file and the number of its run when it
  is planned ("The seen set"): 1,712 s. The wait of the folds for a step
  fell from 16 s to 1.5 s in that stretch.
- The fingerprints of the seen set merge as words of 64 bits ("The seen
  set"): 1,518 s. A merge step fell from 1,135 ms to 431 ms.
- A fold syncs all its small files together, not each alone ("The fold and
  the journal"): 1,421 s. Each alone took 81 ms a fold.
- The runs of the seen set of a fold are sorted and coded in threads at the
  same time ("The seen set"): 1,361 and 1,351 s, with 2,928 s of processor.
  The same program took 1,245 s on 2026-12-24.
- The memory of a block is used again ("The memory of a block"), its spent
  outputs are asked before its check ("A request sent before the check"),
  the blocks share the files of their key sets ("The tip layer"), and a
  merge of the seen set that the thread waits for writes up to 4 parts at
  once ("The seen set"): 991 s, with 2,186 s of processor (2026-12-25).
- The readers and the thread of the action hand the blocks over through a
  slot for each height ("A range"), and no longer through one transaction of
  STM, whose every commit woke all of them. Mainnet took 946 s,
  with 2,168 s of processor. A first sync of testnet4 on 4 cores, most of
  whose blocks are small, took 34.4 s with 36.6 s of processor, against 52.3 s
  and 82.5 s with STM (means of four syncs, 2026-12-25).
- Each reader asks for its next block before it works on the present one
  ("The next block asked ahead"): 771 and 763 s, with 2,205 and 2,209 s of
  processor. The program before it took 909 and 907 s that evening, with
  2,174 and 2,177 s; it already kept the recent ids in memory
  ([wallet-index.md](wallet-index.md), "The recent ids during a sync"). The
  four syncs ran in turns (before, after, after, before; 2026-12-25), and
  the files outside the seen set had the same bytes.

The largest resident memory of a sync moves much from one run to the next:
852 to 950 MB on 2026-12-12, and 791 to 1,070 MB on 2026-12-25 (899 and
1,040 MB without the early request, 1,050 and 914 MB with it), as one short
peak decides it (99 % of the samples of a run with 902 MB were below 665 MB).
Before the memory of a block was used again, the thread of the action still
waited much: with the timers, blocks 853,000 to 893,000 took 92 s, in which
it worked 50 s and waited 40 s for a block.

The readers alone, with an action that throws each block away, show how
much of a sync is theirs. Measured on 2026-12-25 with the release build, 6
connections on 4 cores, blocks 880,000 to 899,999, two runs each:

| Spent outputs asked | Node reads its drive | Node's files in memory |
|---|---|---|
| after the check of the block | 1.21 and 1.18 ms a block | 0.84 ms (one run) |
| before it | 1.03 and 1.02 ms | 0.70 ms (one run) |

A sync gained less, since a reader could do nothing for a block more than 6
above the action, and waited for it ("The next block asked ahead" came later): blocks 878,000 to 918,000 took 63.3 to 63.8 s with
the request after the check, and 58.7 to 63.3 s with it before (three runs
each). On the small blocks of testnet4 the early request gains no time.

The program reads with 6 connections. Since the sorts of each block moved
into the readers, they are the limit between two folds: on blocks 856,000 to
897,000 the thread of the action waited for a block 28 % of the time with 4
connections and 10 % with 6, and a block took 4.2 to 4.3 ms with 4 and 3.9
ms with 6 (4 cores, release build). Two more blocks then wait in memory (the
peak written rose from 389 MB to 445 MB). With 8 connections, the whole
syncs show no gain that one run of each can tell from chance (1,691 s
against 1,712 s, 1 %), for a largest resident memory of 992 MB against 887
MB. 6 is well below the 16 requests that a node serves at once, and the
follower makes its RPC calls one at a time, so they find a free thread.
