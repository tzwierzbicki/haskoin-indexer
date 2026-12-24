# The cost of each question

Disk reads for one item, when nothing is in the cache of the system, on an
index with no recent files. Each recent file adds one read to the
questions that read its base file. A block of the tip layer needs no read
for what memory holds: its record, the places of its transactions, its
ids and its spenders.

| Question | Reads | How |
|---|---|---|
| Balance of an address | 1 | Its record in the address file |
| Balance of an address never used | 1 | The same read, which finds no record |
| Listing of an address | 1, then 1 for each run of transactions near each other | The record, and 1 or 2 reads more when the history is long; then the ids in `ids.dat`, one read for the records from one number to another when the gaps between them are 128 records at most. The table of blocks, in memory, gives the place of each transaction |
| Unspent outputs of an address | 1, then 1 for each run of transactions near each other; from a height, 1 more for each step of a search | The record, then for the transactions of the page their ids in `ids.dat`: one read for a run of numbers near each other, as for a listing. The record gives the amount, the place and the index of each output (a run with an output past the first 2,047 of its transaction reads `txs.dat` too, for its index); the script is the one of the address asked. No transaction is read from the node's files. An offset is passed over with no read: the record gives the transaction of each output, and the offset leaves out whole transactions by their counts. A start at a height or a transaction is found by a search of the unspent outputs, which the record keeps by falling transaction number: none when it falls in the 4,096 bytes that the first read took, else each step reads 256 outputs, 4,096 bytes, and halves the outputs left, 14 steps at most for 2.2 million outputs |
| Raw transaction by id | 3 | `txids`, `txs.dat`, the `blk` file. The scanner kernel checks the bytes of the transaction and hashes them, with nothing decoded, and the id is compared with the id asked |
| Full transaction by id | 6, then 1 for each run of spenders near each other | The 3 reads above, the records of its group of undo entries in `undo-groups.dat` and the group in the `rev` file (none for a coinbase), its part of `spenders.dat`, which names the input of each spender; then the ids of the spenders in `ids.dat`. Nothing of a spender is read, since 2026-12-05 |
| Transactions of a block | 3, then 1 for each run of spenders outside the block near each other | The block, its undo record, its part of `spenders.dat`, then the ids of the spenders outside the block in `ids.dat` |
| Best block, block at a height, latest blocks | 1 for each block, none for a block of the tip layer | The table of blocks, in memory, has every number of the answer. haskoin-store gives the id of the coinbase, or all the ids of the block: one read of `ids.dat`. The node's files are not read, since 2026-12-24 |


## Measured

`bench/Answers.hs` measured each question on mainnet (2026-12-05), on the
index at height 978,084 (95 GB): 24 cores, 60 GB of memory, a drive of
flash. The smallest machine is a scope of 8 GB and 4 cores of the same
machine (`systemd-run --scope -p MemoryMax=8G`, `taskset -c 0-3`, `+RTS
-N4`). Cold: the pages of every file of the index and of the node are
dropped from the cache of the system before each measure. Warm: the same
run again. The table gives 24 cores.

| Question | Cold | Warm |
|---|---|---|
| Open the index | 0.6 to 0.75 s | 0.6 to 0.72 s |
| Best block | 0.3 ms | 0.2 ms |
| 100 latest blocks | 2.0 ms | 2.1 ms |
| 100 blocks at random heights | 1.2 ms | 1.3 ms |
| Transactions of a block of about 5,000 transactions | 34 to 47 ms | 28 to 55 ms |
| One raw transaction: median, and the slowest of 100 | 0.74 ms, 1.7 ms | 0.03 ms, 0.17 ms |
| 100 raw transactions at once | 2.6 ms | 0.6 ms |
| One full transaction: median, and the slowest of 100 | 0.82 to 1.14 ms | 0.09 to 0.15 ms |
| 100 full transactions at once | 5.7 to 9.5 ms | 5.3 to 10.7 ms |
| A wallet of 5,000 addresses, 500 of them paid 20 times at most: the balances, by 100 | 38 ms | 18 ms |
| The newest 100 transactions of each paid address, 100 addresses at once: 1,879 transactions | 49 ms | 43 ms |
| 1,000 of these transactions in full, by 100 | 170 to 180 ms | 164 to 167 ms |
| The unspent outputs of the 5,000 addresses, by 100 | 44 ms | 20 ms |
| The busiest address, a script of pay to anchor with 8,298,196 transactions and no unspent output: its balance | 0.9 ms | 0.2 ms |
| Its newest 100 transactions | 1.2 ms | 1.3 ms |
| 100 of its transactions after the first 50,000 | 1.6 ms | 1.4 ms |
| Its newest 200,000 transactions, the largest page of haskoin-store | 0.94 s | 1.04 s |
| The largest record, 3,700,928 transactions and 1,533,184 unspent outputs: its balance | 0.7 ms | 0.1 ms |
| Its newest 100 transactions | 4.1 ms | 2.4 ms |
| Its newest 100 unspent outputs | 1.1 to 1.2 ms | 0.24 to 0.25 ms |
| Its newest 10,000 unspent outputs | 44 to 45 ms | 13 to 24 ms |
| 100 of its unspent outputs from height 800,000 or 950,000 | 1.5 to 1.8 ms | 0.42 to 0.43 ms |
| Its newest 200,000 transactions | 1.36 s | 1.21 s |
| Its newest 200,000 unspent outputs | 0.31 to 0.34 s | 0.23 to 0.24 s |
| All its 1,533,184 unspent outputs | 1.6 s | 1.2 to 1.5 s |

The rows for transactions of a block, a page of transactions and the
full transactions of a wallet were measured before the changes below that
made them faster (the groups of undo entries, the table of ids, the
spenders in `spenders.dat`); the next sections give their latest numbers,
on 4 cores.

The open index holds 498 MB of live data: the table of blocks, its
hashes and their index, and the two tables of first keys. It is 556 MB
resident. The warm runs of the questions of a sync stayed under 0.75 GB,
and the pages of 200,000 items under 0.95 GB. All the unspent outputs of
the largest record took 1.9 to 2.0 GB, with 0.82 GB of live data, as they
are taken a run of transactions at a time (`unspentParts`). Its newest
200,000 unspent outputs reached 1.09 to 1.10 GB, with 0.55 to 0.56 GB of
live data: the answer itself is most of what the page adds to the open
index. The estimate of 10,000 reads in well under a second for the
balances of a wallet holds: 5,000 balances took 38 ms with nothing cached.

**The undo data of a full transaction.** A full transaction reads the
undo record of its block, 248 kB on average in the last weeks of
mainnet, checks its checksum, and steps over the entries of the
transactions before it to reach its own. A loop on the bytes steps over
them (`Node.UndoFiles.entryOfBlock`). The decoder of the whole record
(`decodeStored`) made values of the heap for each number and was
rejected. On 4 cores and 8 GB, 2026-12-01, in turn A B B A: the step to
the middle entry of 300 blocks took 106 and 104 µs instead of 405 and 426;
one full transaction, warm, median, 0.16 and 0.15 ms instead of 0.33 and
0.30; 100 full transactions at once, warm, 13.8 and 13.9 ms instead of
19.8 and 19.7; cold, 20.1 and 19.4 ms instead of 25.7 and 26.1. Both ways
give the same entries: all 1,669,654 entries of 300 blocks of the last
weeks and of 300 blocks spread over the chain. The loop takes as long as
the same loop in C. Most of its time is the first pass over the bytes: the
same record stepped over again takes 23 µs.

**The groups of undo entries.** A settled full transaction reads its
group of undo entries, not the whole undo data of its block ("The settled
files"). The size K of a group was chosen on mainnet at height 978,084
(2026-12-02, 4 cores and 8 GB): a file of groups was written for each K
by a throwaway program, and the part that K changes, from the place of the
undo data of the block to the entry decoded, was timed alone on 5,000
random settled transactions that are not a coinbase:

| K | File | Warm: median | Warm: 99th percentile | Cold: median |
|---|---|---|---|---|
| 1 | 11.90 GB | 8.1 to 8.4 µs | 13.3 to 13.6 µs | 132 to 133 µs |
| 8 | 1.49 GB | 8.3 to 8.9 µs | 14.6 to 16.1 µs | 125 to 128 µs |
| 16 | 747 MB | 8.4 to 9.0 µs | 16.0 to 18.6 µs | 126 to 130 µs |
| 32 | 376 MB | 9.1 to 9.3 µs | 19.8 to 22.9 µs | 128 to 130 µs |
| 64 | 190 MB | 10.0 µs | 26 µs | 132 µs |
| 128 | 97 MB | 11.3 to 11.6 µs | 33 to 35 µs | 140 µs |
| 256 | 50 MB | 14.2 to 14.4 µs | 67 to 70 µs | 156 to 157 µs |
| the whole undo data | | 100 µs | 285 to 294 µs | 505 to 530 µs |

K = 16 is the smallest file whose time stays within the noise of K = 1:
its warm median is within the spread of two runs of the same K (0.4 µs),
and it is faster cold. K = 32 is 0.9 µs slower warm with every set of
transactions. On the questions of the bench (`answers`), each K from 1 to
256 gave the same times, within the spread of its runs.

With the groups, on indexes built at the same height, in turn A B B A,
after a trim of the drive, on 4 cores and 8 GB, one full transaction takes
0.06 to 0.07 ms warm instead of 0.15 to 0.17, and 1.46 to 1.71 ms cold
instead of 1.67 to 1.86; 100 full transactions 5.3 to 9.7 ms warm instead
of 8.8 to 14.0, and 10.3 to 15.2 ms cold instead of 15.3 to 19.8.

The open index holds 4 MB more, 502.2 MB of live data: the number of the
first group of each block. Both programs gave the same answers, byte for
byte, for the 176,693 transactions of 226 blocks with their 196,787
spenders, and for 60,000 transactions at random with theirs. The blocks
are blocks of two transactions chosen at random, the largest blocks of
the chain, blocks whose entries fill their last group of 8, 16, 32 or 64
entries or leave one entry in it, blocks of 2009 and 2010, and the last
10.

**With the tip layer joined.** The same questions on an index opened by a
follower with a tip layer of 100 blocks (`answers --follow`), on 4 cores
and 8 GB, against the index alone just before: the transactions of each
of the 6 newest blocks take 21 to 34 ms against 28 to 43 ms; one raw
transaction 0.02 ms at the median against 0.17; 100 full transactions 28
ms against 19; the balances of a wallet of 5,000 addresses 36 ms against
34; the newest 100 transactions of each paid address 42 ms against 43; the
unspent outputs by 100 addresses 28 ms against 26. The 6 newest blocks are
blocks of the tip layer, and the random transactions are drawn from both
layers. The spenders of the outputs of a block of the tip layer are found
by one walk of both lists, not one by one in a list, which took 150 ms for
some blocks. The start of the follower leaves the program at 1.8 GB
resident, and the index alone at 0.56 GB.

**Reads at a place against a file mapped in memory.** 20,000 reads of
4 kB at random places of the address file, 49 GB, with nothing cached,
on 24 cores:

| Threads | `pread` | `mmap` |
|---|---|---|
| 1 | 15,400 reads a second, median 0.061 ms | 5,100 reads a second, median 0.185 ms |
| 4 | 53,000 reads a second | 18,600 reads a second |
| 32 | 349,000 reads a second | 32,500 reads a second |

The mapped file read 64 kB for each page that it touched: 1.24 GB
resident for 20,000 reads, and 26 MB with `pread`. From the cache, both
take less than 10 µs a read. So the index reads with `pread`.

**A gate for all questions.** 100 questions at once of 135 reads each,
13,500 reads of `txs.dat`, on 24 cores: 42 ms with nothing cached and 21
to 28 ms from the cache, with no gate. A gate of 32 reads at once for the
whole index made them slower: 82 to 170 ms with a counter and a queue of
waiters, 0.7 to 1.1 s with a `QSem` of the base library, and 4.3 s with
nothing cached with a semaphore of STM, whose release wakes every waiter.
So a question bounds its own reads, and nothing bounds the reads of all
questions together: what serves the questions bounds their count.

**Cores.** The transactions of a block of 5,000 transactions take 30 to
50 ms with 4 cores of the runtime (`-N4`), and 45 to 180 ms with all 24
cores of the same machine, with any option of the garbage collector: the
reads are many short calls of the system, and the runtime spends more on
handing them between many cores. Decision 8.

**Reads from memory first, since 2026-12-05.** A question ran its reads
on threads of its own at each level: its items (`inParallel`), the two
halves of a full transaction (`together`), the spenders of each output
and the runs of their ids. On a drive, the reads that wait at once take
little more time than one. From memory, nothing waits, and the threads
only cost: on testnet4, warm, a full transaction took 84 µs of processor
time with them and 43.5 µs without. Each read was also a `safe` call of
the system, which hands the core of the runtime over to another system
thread. Now each read asks the system first for its bytes from the page
cache only (`preadv2` with `RWF_NOWAIT`, Linux 4.14), in an `unsafe`
call, which never waits (`Sediment.CacheFirst`). Each part of a
question first runs in an attempt, in the thread of its caller: a read
whose bytes are not in memory ends the attempt instead of waiting. What
happened next until 2026-12-24 was a thread for each part, whose reads
waited; "Cold reads in rounds" below has what replaced it. Warm, a question starts no
thread, but for its items when it has more than 8, which share the cores
that no other question works on ("The items on the free cores only" in
[http.md](http.md)), each thread with one attempt for all its items: an
attempt costs a few hundred nanoseconds, as much as a small item, and a page of 200,000
transactions has tens of thousands of them. A lone item, such as
the one transaction of a question, runs once, with no attempt: it has no
other part to wait with. Two halves about more than 1,000 transactions,
which take milliseconds each, still run at once on two threads
(`togetherFor`): a block, its undo data and its spenders. A page of an
address reads its ids and works out its places run by run ("A page run by
run"). The system cannot say on tmpfs, which holds its files in memory,
and on file systems that refuse such reads: tmpfs is read as memory, and
the others as a drive.

Measured on testnet4 inside 4 cores, in turn A B B A, 2026-12-05, against
the program before: the sync of a wallet got 1,828 answers a second with 1
client and 2,412 with 64, instead of 1,507 and 1,952; 100 full
transactions 592, 657 and 634 with 1, 4 and 16 clients, instead of 358,
431 and 430; the balances of 100 addresses 1,527 and 2,562 with 1 and 16
clients, instead of 1,259 and 2,300. The processor time of an answer that
reads the index fell by 11 to 42 %. Beside 2 and 8 clients that ask pages
of 200,000 transactions, light requests at 12,666 a second had a median of
1.2 to 1.7 ms instead of 7.1 to 8.2 once a page was worked run by run.
The 99th percentile rose where a request now waits for the others of its
core ("Each connection held on a core"): one transaction with 1 client,
0.24 ms against 0.16. On mainnet inside 4 cores and 8 GB, 64 clients got
10,028 to 10,118 single transactions a second warm instead of 5,047 to
8,710, and the same cold within the noise of cold runs. One question at a
time costs a little more cold, as each part first tries memory: one
transaction 0.59 to 0.60 ms against 0.51 to 0.54.

**Cold reads in rounds, since 2026-12-24.** The files of mainnet take
1,060 GB, so most requests there read the drive. A thread for each part whose
bytes were not in memory ("cold") was dear: 100 full transactions made some
700 `safe` calls that waited, each of which handed the core of the runtime
from one thread of the system to another, 8 to 15 µs of processor time a
read. The system itself needs 3 µs to bring 4 KiB from the drive, and a read
from memory takes 0.3 µs.

A read that misses its bytes now ends its item and says which bytes it needs,
in the kernels and in Haskell (`Haskoin.Indexer.Cold`). The thread goes on
with the other items, then waits for what all of them miss in one `safe`
call: the system is told of each read first (`posix_fadvise`), so that the
drive has them all at once, then each is waited for. The items then run
again (`Haskoin.Indexer.FanOut`). Their first reads now come from memory, and
each item ends one read further, until it has its answer: a full transaction
waits 4 times for its 7 reads, since those that do not depend on each other
are named together. A thread collects 128 reads before it waits, and an
answer of thousands of reads has at most some 128 on the drive for each core
that works for it.

The bytes can leave the memory again before their item reads them. After 6
rounds an item runs on a thread that waits, as before, so every question
ends. So do the items on a file system that cannot say what is in memory.

The area `cold` of the standard benchmark ([tests.md](tests.md)), on testnet4
with 4 cores, before and after. Every answer kept its bytes, and the drive
gave the same or up to 14 % less:

| Answer | Time, 1 client | Processor time, 1 client | Answers a second, 64 clients | Processor time, 64 clients |
|---|---|---|---|---|
| One full transaction | 0.33 to 0.29 ms | 0.081 to 0.063 ms | 42,300 to 50,000 | 0.081 to 0.069 ms |
| 100 full transactions | 2.86 to 1.89 ms | 8.51 to 4.73 ms | 1,050 to 1,690 | 3.01 to 2.02 ms |
| 100 raw transactions | 1.24 to 1.08 ms | 3.15 to 2.07 ms | 2,850 to 3,750 | 1.08 to 0.86 ms |
| Balances of 100 addresses | 0.61 to 0.49 ms | 1.61 to 0.88 ms | 2,700 to 4,460 | 1.23 to 0.71 ms |
| Unspent outputs of 100 addresses | 5.35 to 2.77 ms | 17.4 to 7.3 ms | 530 to 950 | 6.16 to 3.46 ms |
| 100 transactions of an address | 0.34 to 0.30 ms | 0.65 to 0.21 ms | 9,050 to 19,900 | 0.37 to 0.17 ms |
| The sync of a wallet | 0.64 to 0.51 ms | 1.31 to 0.77 ms | 4,060 to 6,220 | 0.79 to 0.52 ms |

The figures of 64 clients count the reads of the drive less: the files leave
the memory once, before a series of requests. With all bytes in memory, the
lists of 100 kept their speed and their processor time within 0.4 %.

Rejected: to tell the system of a read in the kernel itself, which saves a
call, as `posix_fadvise` can wait for the queue of the drive or for the file
system, and a collection of the memory waits for an `unsafe` call; and
`io_uring`, which many containers forbid.

**The node's files kept open, since 2026-12-05.** A full transaction
reads 4.3 places of the node's block and undo files on testnet4 and 5.0
on mainnet, and a question of 100 transactions 479 and 551 (counted with
`strace` on the benchmark `answers`). Each read opened its file by its
name, asked its size and closed it. Warm, a read of 300 bytes took 2.6
µs, of which the opening and the closing took 1.7 µs and the read 0.45
µs. Now a file is kept open between reads
(`Haskoin.Indexer.Node.OpenFiles`), and its bytes are unmasked where they
were read: 0.45 µs a read, and 0.18 µs for the size. (The library that
asks the size cost more than that around its call; since 2026-12-24 one C
function asks it, `haskoin_indexer_open_file.h`, and 100 raw transactions
take 5 % less processor time.) A process may open
only so many files, and a mainnet node has 11,800. A bound of 1,024 files
saved only 3 opens of 10 on mainnet, whose questions read its files at
random. So the process raises its limit of open files to the most that
the system allows, as the first build does, and keeps a quarter of it, up
to 65,536: the whole node under the hard limit of 524,288 that most
systems give, 256 files where the limit stays at 1,024. When the bound is
reached, of 8 kept files drawn at random, the one read the longest ago
that no read uses is let go, and a file in use is never closed, since the
system could give its number to another file at once. An exact choice
looked at every kept file, under the lock, at nearly every opening: with a
bound of 1,024 on mainnet, one client got 91 to 189 questions of 100
transactions a second, and 568 to 580 with 8 files drawn.

A read of a kept file takes no lock: it reads the map of the kept files,
an evaluated value, and counts itself among the users of its file in one
word, changed by a compare-and-swap; only a read that opens its file takes
a lock, to change the map. The word of a file let go only falls: a read
that finds it let go, in a map out of date, changes nothing and opens the
file by its name, and the change that takes the last user away closes the
file, once. A read that opens its file takes the lock of the map only when
no other read holds it, else it reads through its own descriptor and
closes it: a version that waited for the lock made 64 clients that ask
single transactions wait 10 to 14 ms at their 99th centile in runs in
which the process opens the 11,650 files of the node. A first version
changed a map of each stripe of files with `atomicModifyIORef'` at each
read: on testnet4, whose reads go mostly to its last few files, the sync
of a wallet lost 4 to 13 % of its answers with 4 to 64 clients, with cores
idle. The new map is a value that the thread which changed the `IORef`
evaluates after the change: pre-empted in between, it left a black hole,
on which every other read of the stripe blocked. A shorter slice of time
(`+RTS -V0.001 -C0.001`), a `yield` after each read, and heavy questions
on threads of their own did not remove the loss.

The node only appends to its files, also in a reorganisation, whose blocks
go at the end of the last files: a file kept open reads the bytes that a
file opened again would read. A name that names another file, or none, is
the one change that an open file would not see: a node that prunes deletes
files, which the indexer refuses at its start but cannot stop later. So
each reader in Haskell asks the count of names of its file with its size;
a file that has none is let go, and its name is opened again, which fails
as before when the file is gone. The fetch kernel, which answers the
settled transactions in memory, does not ask since 2026-12-24: it gives a
transaction only when its bytes hash to the id asked and its undo entries
have the checksum of the index, so the bytes of a file deleted since give
the right answer or none. The witness of a transaction is under neither
check, and is then that of the old file. 100 transactions ask the state of
2 files instead of 202, all of them in the sweep, and on testnet4, warm,
with 4 clients, take 4.4 % less processor time, 100 raw ones 4.6 %, the
sync of a wallet 1.9 % and one transaction 0.9 % (medians of 8 runs, in
turn A B B A). A sweep looks at the next 32 files kept, 16 times a second
at most, at a read, and lets go those that have no name, so that no file
that the node deleted stays held on the drive: the 11,800 files of mainnet
within 23 seconds of reads. A sweep of a sixteenth of the files once a
second cost the read that made it 0.6 to 1.8 ms on mainnet; 32 files cost
nothing that shows.

The system holds the descriptors of a process in a table that it makes
twice as large when a descriptor gets a number past its end, at 64, 128,
256 and so on, and in a process of several threads it then waits until no
processor may still read the old table: 5 to 7 ms at each step on
mainnet, for every thread that opens a file meanwhile (`strace -T`), and 8
steps to keep the whole node. So the table is made large enough for the
bound when the files are first kept (`newOpenFiles`): one wait, of about
8 ms, before the first read.

Measured on mainnet inside 4 cores and 8 GB, in turn A B B A, each run a
new process that opens each file at its first read (2026-12-05): against
the program that read its spenders in the node's files, the files kept
open gave 64 clients 11 to 44 % more answers; against the one just before
(a3b2c9a), 64 clients got 100 transactions 9 % more answers cold and 31 %
more warm, and single transactions 6 % more cold and 11 % more warm. No
99th centile is longer than the spread of the runs before. A process held
up to 11,814 descriptors, the whole node, for a peak resident memory no
higher than before: 1,489 and 1,495 MiB instead of 1,598 and 1,601 with 64
clients and 100 transactions cold. On testnet4 a full transaction opened
0.01 files instead of 4.3. The server keeps the 190 files of the node open
beside its own: 223 descriptors instead of 35. One measure is worse: a
single client that asks one transaction at a time waits 0.233 ms at its
99th centile instead of 0.216, though its median is 24 % shorter. A likely
cause, not a proven one: a request switches threads 1.4 times instead of
4.6, and the idle cores enter their deepest sleep more often, from which a
core wakes more slowly. A thread woken from an `MVar` runs only when the
thread that runs on its core stops, and a read of a kept file makes no
call that hands the core over.

**The answers that read the table of ids, since 2026-12-04.** The history
of an address takes the id of each transaction from the table of ids,
with one read for each run of numbers near each other (`idsOf` of
`Haskoin.Indexer.Settled.Txs`), and its place from the table of blocks in
memory: no transaction is read. A block with every id reads the table
once, and no longer reads the block whole. Of each
spender of an output, the id comes from the table, and the inputs are
walked in its bytes with nothing decoded and no hash. Three more changes
came with these, each timed apart and kept because it was faster: the
workers that run the reads of a question take their items from a counter
that one instruction of the processor adds to, and write each result at
its place in an array (`pooled`), where a list in a mutable reference and
a map took 373 ms for 200,000 items that do nothing, and the array 26 ms;
the search of the table of blocks for the block of a transaction reads the
numbers from the bytes, with no decoder, which took the page of 200,000
transactions from 115 to 116 ms to 99 ms; and a page of a history works
out the places of its transactions on one thread while the ids are read on
others, 73 to 76 ms against 93 to 99 ms.

Medians in milliseconds against the program before, on the index at
height 978,084, 4 cores and 8 GB, in turn A B B A, with the nodes stopped,
11 rounds warm and 5 cold, the pages of the index and of the node's files
dropped before each cold round:

| Question | Warm, before | Warm, after | Cold, before | Cold, after |
|---|---|---|---|---|
| The largest record, 3,700,928 transactions: its newest 100 transactions | 1.89 and 2.03 | 0.06 and 0.06 | 3.49 and 3.35 | 0.62 and 0.53 |
| Its newest 200,000 transactions | 1,164 and 1,156 | 77.6 and 76.0 | 1,366 and 1,355 | 194 and 194 |
| Its newest 200,000 unspent outputs | 1,352 and 1,353 | 742 and 737 | 1,573 and 1,558 | 1,360 and 1,355 |
| The busiest address, 8,298,196 transactions: its newest 100 | 0.40 and 0.42 | 0.05 and 0.05 | 1.17 and 0.97 | 0.28 and 0.85 |
| Its newest 200,000 transactions | 1,041 and 1,039 | 40.9 and 40.7 | 1,096 and 1,027 | 45.6 and 48.0 |
| The block with the most transactions, 12,239 at height 367,853, with every id | 3.27 and 3.24 | 1.40 and 1.23 | 4.38 and 4.01 | 1.94 and 1.98 |
| A payout of 2,128 outputs, 2,013 of them spent by 1,298 transactions of 56 MB, in full | 51.1 and 51.9 | 12.6 and 12.5 | 72.9 and 73.3 | 25.8 and 25.3 |

With 24 cores the page of 200,000 transactions of the largest record is
slower than with 4 (129 and 122 ms warm), as decision 8 found for the
reads of a block. What is left of that page on 4 cores, warm, timed apart:
the places of its transactions, which lie in 41,253 blocks, 39 to 51 ms on
one thread, and the reads of the table, 46,155 reads of 837,855 records,
36 ms. Of the payout, the ids of its spenders take 0.4 ms, the reads of
their 56 MB 5.3 ms and the walk of their inputs 1.8 ms; read, decoded and
hashed, they took 46 ms and 163 ms of processor time. The unspent outputs
still read each transaction, whose hash is 3% of their time, and are
faster from the change of the workers alone.

Tried and dropped: a read of the first 4 kB of each spender, then of the
rest when its inputs go on, which took 11.9 ms against 9.8 to 10.4 warm
for the payout: 873 of its 960 spenders over 4 kB have inputs past 4 kB. A
decoder for all the records of a run, where only the records asked are now
decoded: 256 ms against 133 ms for the page. A read for each id: 72 ms,
against 47 ms for runs of numbers that follow each other, and 34 to 37 ms
with gaps of 8 to 512 records.

The most live data with the page of 200,000 transactions was 539 to 540
MB before and after, of which 502 MB is the open index. The page allocates
1.8 GB instead of 9.6 GB, and the program stays at 631 to 633 MB resident
instead of 655 MB. The answers have the same bytes: the 2,355 answers of
the regtest chain (`RegtestAnswers.everyAnswer`), on the settled index and
through a tip layer of 40 blocks, before and after; and against
haskoin-store on the chain of the trial `store-compare` (`bench/trials/StoreCompare.hs`), 56,035
requests with 4,847 differences of known causes, none new.

**The walk of a spender to its input, 2026-12-05.** Until `spenders.dat`
held the index of the input (below), a full transaction read the bytes of
each spender of an output and walked its inputs for the one that spends
the output (`inputsSpending` of `Haskoin.Indexer.Settled.Txs`, now gone).
A first walk made a list of the outpoints of all the inputs, then looked
each up in a map of the bytes of the outputs asked. A second walk read the
outpoint of each input in place, looked it up in a map of the outpoints
not found yet only when one of them had its index, and stopped at the
input that spends the last one: of the spenders of 2,000 transactions at
random heights of mainnet, half end the walk by byte 184, where half have
665 bytes. With the files in memory, the walk of the spenders of one
transaction took 1.6 µs and 1.9 kB instead of 7.1 µs and 66 kB on that
sample. The payout of 1,298 spenders took 7.1 to 7.2 ms instead of 9.0 to
9.5 warm (4 cores and 8 GB). Scanning the list of the outpoints left at
each input was slower: 26 ms for a spender asked for each of 1,466 to
5,569 inputs, where the map takes 0.76 ms and the old walk 1.2.

What was left of a spender, with the files in memory, was mostly its read:
7.1 µs for the 1.6 spenders of a recent transaction, of which a read of
their first kilobyte alone took 4.4 µs, the cost of a read and not of its
bytes. `spenders.dat` holds the index of the input that spends each output
("Why the file of spenders holds the index of the input"), and an answer
reads nothing of a spender: neither its record in `txs.dat`, nor its
bytes, nor its inputs. One transaction at a time on one thread, with the
files in memory, in turn A B B A (2026-12-05):

| | Before | After |
|---|---|---|
| Mainnet, 2,000 recent transactions: the spenders | 12.2 to 13.1 µs | 1.4 to 1.7 µs |
| A full transaction | 18.3 to 19.5 µs | 7.4 to 7.6 µs |
| The whole answer with its JSON | 41.5 to 43.5 µs, 154 kB | 30.2 to 31.9 µs, 97 kB |
| Mainnet, 2,000 at random heights: the spenders | 22.1 to 22.4 µs | 1.9 to 2.5 µs |
| A full transaction | 30.8 to 31.4 µs | 9.0 to 10.9 µs |
| The whole answer with its JSON | 56.5 to 57.9 µs, 214 kB | 37.2 to 38.3 µs, 105 kB |

With the pages of the files dropped before each transaction, a full
transaction takes 147 to 155 µs instead of 256 to 273 at the median on the
recent transactions of mainnet. The transaction of testnet4 with 7,607
outputs, spent by 176 transactions of 15 MB, takes 7.7 to 8.6 ms instead of
12.3 to 12.8 for its whole answer.

On mainnet, with the benchmark `answers` inside 4 cores and 8 GB, on two
indexes at height 978,084, one of each layout, in turn A B B A: the payout
of 1,298 spenders takes 1.74 to 1.77 ms instead of 7.21 to 7.26 warm, and
5.37 to 5.39 ms instead of 24.7 to 24.9 with the pages dropped. Warm, one
client gets 23,153 single transactions a second instead of 16,038, and 949
questions of 100 transactions instead of 493; 64 clients 11,764 single
transactions instead of 10,710, and 320 questions of 100 instead of 78.
With the pages dropped before each run, one client gets 245 questions of
100 a second instead of 120 to 122, and 64 clients 139 to 142 instead of
61 to 68; single transactions stay within the noise of the drive. The
answers of 20,000 transactions at random are the same bytes on both
indexes.

Through HTTP on testnet4, the program inside 4 cores and 8 GiB, in turn
A B B A, answers a second, and the processor time of one answer:

| Requests | 1 client | 4 clients | 16 clients | Processor time |
|---|---|---|---|---|
| One transaction | 18,441 to 18,449 | 64,049 to 64,172 | 76,818 to 77,061 | 0.048 to 0.055 ms |
| 100 transactions | 762 to 773 | 960 to 961 | 874 to 877 | 3.2 to 3.6 ms |
| The sync of a wallet | 2,826 to 2,827 | 5,099 to 5,103 | 4,538 to 4,567 | 0.63 to 0.65 ms |
| The transactions of a block | 28.3 | 75.8 to 76.1 | 65.4 to 66.6 | 38.5 to 41.2 ms |

The answers have the same bytes before and after: 5,000 requests of one
transaction, 1,000 of 100, 13,130 of the sync and 1,000 of the
transactions of a block, 8.0 GB; and against haskoin-store on the chain of
the trial `store-compare` (`bench/trials/StoreCompare.hs`), 56,035 requests, none with a new
difference.

**The block answers from the table of blocks, 2026-12-24.** A block answer
read the first bytes of its block in the node's file, decoded and hashed
the coinbase, wrote its header again and hashed it, for facts that the
index can hold: the sum of the outputs of the coinbase is now in the record
of the block (`settled-files.md`), its id is in `ids.dat`, and the hash of
each block is in memory. The ids of a block go from the bytes of the table
to the answer in one call of a kernel in C (`haskoin_indexer_hex_list`),
with no value for each. Blocks of the tip layer alone, as `/block/latest`
asks, start no thread. The height of a transaction number is found in two
arrays in memory with two misses of the processor's cache, not 20.

On testnet4, workload `blocks` of the standard benchmark (the best block
and 10 heights, each with and without the ids), one server on each index:

| Clients | Answers a second | Processor time of an answer | Allocated |
|---|---|---|---|
| 1 | 19,531, now 34,795 | 70.9 µs, now 32.0 | 273 KiB, now 81 |
| 4 | 43,591, now 85,715 | 66.9 µs, now 31.9 | 238 KiB, now 80 |
| 64 | 37,547, now 77,620 | 73.4 µs, now 33.4 | 242 KiB, now 80 |

The reads of an answer fall from 13 to 5. A page of the history of an
address, which asks a height for each transaction, takes 61.2 µs and not
73.0. A block answer no longer compares the id of the coinbase in `ids.dat`
with the bytes of the block, nor finds a node's file that changed: the
answers that read transactions still do.

**The lookup of a key in one call, since 2026-12-24.** Of the 3.1 µs that
each address of a question of 100 balances took, the read of its page was
0.8. The rest was around it: the text of the address read and written
again, its script made through a list of operations, its key copied to
pinned memory three times, a buffer of 4 kB allocated, and the page walked
in Haskell. Now the script is written at once from the bytes of the
address (`keyOfAddress`), a kernel looks the key up in one call
(`Haskoin.Indexer.Kernel.Lookup`), and the text of the request is the text
of the answer (`Haskoin.Indexer.Web.AddressText`). A transaction finds its
number by the same kernel. On testnet4, through HTTP, the server on 4
cores, in turn A B B A, before and after:

| Requests | Clients | Answers a second | Processor time of one | Allocated for one |
|---|---|---|---|---|
| One balance | 4 | 253,205; 281,690 | 11.9 µs; 10.3 µs | 27.5 kB; 21.5 kB |
| One balance | 64 | 434,354; 539,213 | 8.8 µs; 7.2 µs | 25.3 kB; 19.4 kB |
| 100 balances | 4 | 10,684; 16,424 | 328 µs; 213 µs | 1,031 kB; 395 kB |
| 100 balances | 64 | 9,179; 13,774 | 362 µs; 242 µs | 1,042 kB; 395 kB |
| 100 raw transactions | 4 | 5,336; 6,174 | 651 µs; 571 µs | 1,508 kB; 1,029 kB |
| One full transaction | 4 | 116,295; 120,482 | 30.0 µs; 28.9 µs | 72 kB; 68 kB |

A request with no lookup (`/health`) takes 7.1 µs with 4 clients. Kept as
they were: the layout of the table of first keys, since the guess of the
place of a key gains with no change of format; and the reader of CashAddr,
which stays the one of haskoin-core.

**Less around each read of a raw transaction, since 2026-12-24.** The scan
of a transaction of up to 64 kB keeps the core of the runtime, where each
scan handed it over; the hex is written by a kernel in one call a buffer
(`Haskoin.Indexer.Kernel.BytesHex`); and a read of the node's files asks
the clock once, not twice. After the change above:

| Requests | Clients | Answers a second | Processor time of one |
|---|---|---|---|
| 100 raw transactions | 4 | 6,249; 7,498 | 568 µs; 481 µs |
| 100 raw transactions | 64 | 5,437; 6,515 | 615 µs; 510 µs |

Both changes together took 100 raw transactions with 4 clients from 649 to
478 µs.

Tried and not kept:

- The place of a transaction in `txs.dat` read by the lookup kernel: it
  gained 0.7 %, less than the noise.
- The size of an open file kept for a second, so that most reads ask the
  system for their bytes only. It took 8.6 % off 100 raw transactions and
  5.3 % off a full transaction. But a file deleted, or replaced by another
  of its name, was then read by its old descriptor for up to a second. The
  tests of the node's files pin that the next read sees it, and a test of a
  follower whose node's files are replaced failed.

**A transaction read by the kernel, since 2026-12-24.** A settled
transaction takes about 7 reads, each of a place that the one before gives:
its number in the file of ids, its record in `txs.dat`, its bytes in the
block file, the record of its undo group, the group in the undo file, its
spenders in `spenders.dat`, and their ids in `ids.dat`. In Haskell each read
took a buffer, a value for each record and a call. Now two calls of a
kernel (`Haskoin.Indexer.Kernel.Fetch`) make them, and write the JSON or the
raw bytes into the buffer of the answer
(`Haskoin.Indexer.Settled.CachedTxs`). Haskell opens the files of the node
between the two calls, so a file that was deleted or replaced is noticed as
before.

The kernel reads from memory only and makes every check of the path in
Haskell. It leaves to that path a page that is not in memory, damage, a
transaction that the tip layer or the mempool may hold or spend from, one
that the writer of the JSON leaves, and one of more than 16 KiB, of a group
of undo entries of more than 16 KiB, or of more than 128 outputs: 1 in 200
on testnet4. On testnet4, through HTTP, the server on 4 cores, before and
after:

| Requests | Clients | Answers a second | Processor time of one | Allocated for one |
|---|---|---|---|---|
| One transaction | 1 | 33,618; 44,444 | 23.5 µs; 16.9 µs | 50 KiB; 34 KiB |
| One transaction | 4 | 141,846; 181,407 | 23.8 µs; 17.7 µs | 50 KiB; 34 KiB |
| One transaction | 64 | 191,760; 254,356 | 20.1 µs; 14.7 µs | 48 KiB; 32 KiB |
| 100 transactions | 4 | 3,006; 4,257 | 1,150 µs; 825 µs | 3.0 MiB; 1.4 MiB |
| 100 transactions | 64 | 2,582; 3,710 | 1,213 µs; 879 µs | 3.0 MiB; 1.4 MiB |
| 100 raw transactions | 4 | 7,900; 8,832 | 452 µs; 397 µs | 945 KiB; 721 KiB |
| The sync of a wallet | 4 | 13,234; 15,561 | 238 µs; 204 µs | 675 KiB; 555 KiB |

With the pages dropped before, 100 transactions with one client take 2.0 ms
at the median instead of 2.3, and one transaction the same 0.3 ms.

Of the 825 µs of 100 transactions, 433 are the system's, for 740 reads and
the size of each file of the node: a smaller cost needs fewer reads.
