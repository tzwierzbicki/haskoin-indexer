# Following the chain

**One call.** `followChain` (`Follow`) brings the layers up to date with
the chain that the node's files hold: the new blocks, a reorganisation,
and the folds that fall due. `followTip` does the same without the folds.
The program calls `followTip` when the node says on its ZeroMQ `sequence`
channel that a block joined the chain, with the hash of that block, or
after a block left the chain, with the best block that the node's RPC
names ("The mempool and the node"). Without a hash, the best block is the
one with the most work among the blocks that have undo data. A question
runs on one value of the layers (`withLayers`), whatever the follower
does meanwhile. One call runs at a time. A call that adds blocks takes
their transactions out of the mempool layer, and the transactions that
spend what they spend, in the same value of the layers: no answer counts
a transaction in a block and in the mempool.

**The calls of the program** (`Follow.Loop`, `Follow.Node`). The
node's message wakes the loop, and no timer runs while the indexer hears
the node: each block comes with its message, and
a lost message shows in the counter of the channel, after which the
indexer reads the whole mempool again with the best block of that
moment. A slow timer as a net would only add calls that find nothing, at
0.02 to 0.04 s each on mainnet. The timer of 5 seconds comes back only
while the indexer hears nothing from the node: when its RPC does not
answer, or it publishes no `sequence` channel, or the channel cannot be
reached. A failure leaves the layers of the last call that
ended well, so the answers stay right and only get older. After a
failure that may pass, the loop logs it and tries again a minute later:
a best block or an undo record that the files do not hold yet, a read
that the system refused, a fold that could not write. After one that no
later call can mend, the program stops with its reason: a reorganisation
deeper than the tip layer, node's files that no longer hold a settled
block or that were replaced, an index that does not open after a fold,
or bytes that cannot be right. The program never deletes its index; the
message says when it must be built again. A request takes one value of
the layers and keeps its index open until its answer is encoded, so the
server answers during a fold, from the layers before it.

**Folds beside the calls.** A fold writes for 7 to 13 s on mainnet today,
and its recent files grow with each fold until the join of base and recent
("A join of base and recent" below). Made in the call, it would hold the
new blocks and the mempool that long: a block that came during the fold,
and every change of the mempool after it, would wait for its end. So the
program folds in a thread of its own (`foldBeside`). The fold takes the
lowest blocks of the tip layer under the lock of the follower, writes them
without the lock, while `followTip` adds new blocks and the mempool
changes, and takes the lock again only to open the new index and publish
it, with the tip layer and the mempool of that moment. A chain that would
leave a block that the fold writes is refused, as any chain that leaves
the settled blocks: it is more than 100 blocks deep. The start, which may
fold several times before the server listens, folds in the call. On
mainnet, with a fold of 144 blocks that wrote for 7.1 s (`follow --beside
--keep 2 --fold 144`, inside 4 cores), a new block that came 1 s into the
fold was in the layers 0.57 s later, against 0.20 s for a block alone. In
the call, that block would have waited about 6 s more. The regtest test of
`Follow.Loop` checks that the answers after such a fold are those of an
index built at once.

**What the node's files hold** (`Follow.Watch`). At the start, the
follower walks every block and undo file once, as step 1 of the first
build does. It checks on the way that each settled block and its undo
record are still at the places that `blocks.dat` gives: a node that was
reindexed is refused, and the index must be built again. It keeps the
blocks that are not settled, their undo records, and the place where the
walk of each file ended. A later call walks only from these places: the
last block file, the last undo file, the files after them, and the undo
files of the blocks that have no undo record yet. Bitcoin Core writes a
new block only at the end of its last block file, and its undo data only
in the undo file with the number of the block file. A walk stops before a
record that passes the end of its file, which the node may be writing,
and the next walk starts there. The node reserves the room of an undo
file ahead, so an undo record that it is writing ends inside its file
while its last bytes and its checksum still read as zeros: the walk
takes it, and its checksum fits no block. A walk never reads a record
twice, so each later call tries the undo records that no block has again
on the blocks that have no undo record. Without that, such a block had
no undo record until the next start, and each call failed with "The
node's files do not hold the undo data of block … yet." In a healthy
state every record has a block, and a call reads nothing again.

On mainnet the first walk takes 4 s when
the node's files are in the cache of the system. It waits for the drive
when they are not, so it reads 64 files at once on every machine
(`BlocksFolder.walksAtOnce`), as the map of the first build does: with
none of their pages in the cache, 4.0 s with 64 files at once instead of
15.7 s with 8, on 24 cores.

**The walk remembered** (`Follow.Remembered`). The node writes only its
last files, so a walk of every file at each start would repeat the work on
11,800 files of which a handful changed. A start writes what its walk
found into the file `follower/walk` of the index: for each file of the
node, its stamp (its device, its inode, its size, and the times of the
last change of its bytes and of its last change of any kind, to the
nanosecond), where its walk ended, and the blocks and undo records that it
kept; and for each of these blocks, the undo records that fit it. The next
start stamps every file, which takes 0.01 to 0.02 s, and walks again only
the files whose stamp is not the remembered one, and those that are not in
the file. It takes the records of the others from the file and sorts them
as records that it walked, with the table of blocks of this start: a block
that a fold settled since is found among them, and checked at its place. A
settled block in a file whose stamp did not change is where the walk
before found it. Three rules keep this as safe as a walk:

- A file that changed in the minute before its stamp is not
  remembered. The system takes the times of a file from a clock that
  ticks every few milliseconds, or every second or two on some file
  systems, and the node reserves the room of its files ahead, so a
  write may change neither the size nor the time that the stamp holds,
  as git's "racily clean" files. These are the last files, which the
  next start walks anyway.
- The file holds for one folder of the node, by its device and inode,
  the magic bytes of its files and the key that masks them, and
  for one table of blocks: a SHA-256 of the places of the blocks that
  the walk checked and of the hash of the last of them, which commits to
  every header below it. A table that starts with the same blocks at the
  same places, as after a fold, takes it. Another folder, a first build
  at a lower height, or another index, does not: the start walks every
  file.
- A `-reindex` of a node that is not pruned writes its undo files
  again from their start, in the order in which it connects the blocks
  (`FindUndoPos` of Bitcoin Core 32.1 starts at the undo size of the
  wiped table of files, 0), into room that the files already have: their
  size may stay, but their times change. The start walks them, and
  refuses an index whose undo records moved, as before. A pruned node
  deletes them first (`CleanupBlockRevFiles`), and is not supported.

A file that is missing, cut short, of another version or whose SHA-256
does not hold is the same as none: the start walks every file. Only a
start writes the file, after its walk: a later call would have to stamp
and write again 0.7 MB for each new block, and a restart walks only the
files that the node wrote since the last start, about two of each kind
a day. After three months, 160 files of each kind, that walk adds 0.1 s
to a restart ("Measured").

**Which chain** (`Follow.Chain`). Each block that the walk keeps links to
a settled block through its parents, which gives its height and the work
of its chain. The best block is the one that the node names, or else the
block with the most work among those whose chain above the settled blocks
has undo records; of two with the same work, the first in the files, as
in the map of the first build. The chain of the best block must leave the
settled chain at its last block. When it leaves it lower, the node
reorganised deeper than the tip layer, and the call fails with
`DeepReorganisation`: the index must be built again (decision 5). A best
block that the files do not hold yet, or that has no undo record yet,
fails with its own reason, and a later call succeeds.

**A node that is behind.** A node that was killed starts from the chain
state that it wrote last, and its RPC answers while it connects the
blocks above it again from its own files: up to a day of blocks with
Bitcoin Cash Node and with Bitcoin Core before 29, some blocks with
Bitcoin Core 32.1, which writes every hour. A `-reindex-chainstate` does
the same from the first block. (This is how the code of the nodes reads,
with a chain state written every 24 hours and a table of blocks every
hour; no node was killed here to time it.) The best block that the node names is
then a block of the index's own chain, below its best block. No block
left the chain. When the block named is in the tip layer, the blocks
above it leave the layer, as in a reorganisation with no new block, and
join again as the node names them. When it is a settled block, below the
last one, the chain above the settled blocks is empty: the whole tip
layer leaves, the settled files keep their blocks, and the answers end at
the last settled block, above the node's best block, until the node names
a block above it (`chainAbove`). The follower took such a block for a
reorganisation deeper than the tip layer before: the program stopped at
each start until the node had caught up, and told the user to build a
good index again. A real reorganisation names a block of another branch,
never a settled block, so its refusal is whole. After such a call the
loop tells its timing that the node is behind (`behind` of `Timing`,
`Follow.Loop`). The timing of a node of Bitcoin Cash then waits 5
seconds: it compares the mempools at each wake until the layers end at
the block of the node's list, which a node below the settled blocks
never names, and each comparison is a wake. Without the wait, the loop
made 78,639 calls of the RPC of a regtest node in 20 s, and 23 with it.
The timing of a node of Bitcoin Core does not wait: its next wake waits
for a message.
`/health` fails for as long as the best block of the index is more than 3
below the node's best header. A node that starts after a kill has its
best header from its table of blocks, written an hour before at most,
and the last settled block is 100 blocks or more below the best block
that the index had. The summaries of the blocks that left are deleted,
and made again when the blocks join. One case is left: while a
fold beside the calls writes, 7 to 13 s, a node that comes back below a
block that the fold writes is still refused as a reorganisation
("Folds beside the calls"). The node would have to be killed, start and
answer within those seconds.

An undo record belongs to a block whose parent its checksum names, in the
file of its number, with one transaction more than its entries. Two blocks
with one parent and one count of transactions in one file fit the same
records. The blocks of such a family take the records in the order in
which the node wrote them, the first block in the file the first record,
as the map of the first build pairs a file by order. This matters when
their records are the same bytes: the place of the record that
`blocks.dat` names is then the one that the first build names. The scan
of the summary tries each record that fits, and refuses the records that
do not hold one output for each input. When it accepts two that differ,
the follower refuses the block: the first build asks the chain in that
case (edge case 4), and the follower does not. When the only record there
is the one of a rival block of the same shape, the scan accepts it, and the
index has no transaction at the heights that it names. A damaged file of
the index looks the same, so the follower stops with a line that blames
neither, and names `--check-database`.

**A new block.** The follower reads the block and its undo records,
computes the summary of the block and adds it to the tip layer. Each input
of the block needs the number of the transaction it spends: in the tip
layer, in the `txids` files, or in a block of the same call, its own block
included, where the transaction may come after the spender on Bitcoin
Cash (edge case 8). The undo data gives the height of the block of that
transaction, so the follower looks in the one place that holds the block
(`Settled.Confirmed.txidsAt`): the tip layer in memory, or one file of
ids. The base file of ids has one record for each of the first
transactions of the chain, so its size gives the number of the first
transaction of the recent file. Blocks are summarised in batches of 16,
on all the cores, from one value of the layers, so that a start does not
sort the arrays of the tip layer once for each block. On mainnet, a call with one new block takes 0.16 to 0.18 s,
and a call with no new block 0.02 to 0.04 s.

**A reorganisation.** The follower drops from the tip layer the blocks
above the block where the new chain leaves it, and adds the summaries of
the new blocks. Nothing on disk changes. This is why there is no undo log.

**A fold** (`Follow.Fold`). When the tip layer holds 144 blocks more than
the 100 it must keep, the follower folds the oldest 144: about once a day.
The fold first compares the recent files that the manifest names with
their checksums. If one differs, it writes nothing, not even the journal:
a new recent file made of it would have a good checksum and hide the
damage. No later try can mend the file, and each would read it again, so
the program ends with a line that names the file and says to build the
index again and to keep the folder of the node, and with the exit code 78
([Messages](../messages.md)). A
file that cannot be read is a failure that may pass, tried again as after
any fold that failed. Then, in this order:

1. It writes a journal: the block that the fold ends at, and the old
   outputs whose spender the fold writes in place.
2. It adds the records of the blocks at the end of `txs.dat`,
   `ids.dat`, `spenders.dat`, `undo-groups.dat` and `blocks.dat`, after
   the counts of the manifest. The summary of each block of the tip
   layer holds its groups of undo entries and the whole id of each of
   its transactions, which the scanner gave it.
3. It writes the spenders of the old outputs in `spenders.dat`, in place.
   It first asks the system to read the pages of these writes, all at
   once (`Sediment.Drive.readAhead`): a write of 6 bytes into a page that is
   not in the cache reads the page first, and ext4 does one write into a
   file at a time, so the writes would read their pages one after the
   other.
4. It writes the new recent `txids` file and its table of first keys,
   then the new recent address file and its table, under the height of
   the fold, and takes the checksum of each for the manifest. A recent
   record is the record before the fold with the
   blocks of the fold on top (`Files.Address.Fold`). Each file is the
   one before it, read by parts of 64 MiB that start at its blocks,
   with the records of the fold put into each part
   (`Follow.Fold.writeRecent`): the new ids are merged in, and only the
   address records that the fold changes are decoded. The others are
   copied as runs of bytes. A block of the table starts at each part.
5. It replaces the manifest, in one rename.
6. It deletes the journal and the recent files before.

The follower then opens the new index, which shares the base files with
the one before, and publishes the layers with the shorter tip layer. A
question that took the layers before keeps the index before, and its
recent files, open until it ends: a file that is deleted while it is open
stays on the drive until it is closed. One fold a day, and not one for
each block, keeps the writes low. On mainnet a fold of 144 blocks adds 5.3
MB to `txs.dat`, 9.5 MB to `spenders.dat` (6 bytes for each of 1.6 million
outputs) and 0.24 MB to `undo-groups.dat` (30,592 groups, for blocks
978,085 to 978,228), and 4 times as much to `ids.dat` as to `txs.dat`
(21.2 MB for blocks 977,941 to 978,084), writes the spenders of 330,000 to
437,000 older outputs in place, one page of 4 kB for each at most, or two
for the rare record that ends in the next page, and writes the recent
files again: 33 MB after the first fold, 192 MB after the seventh. It
takes 10 to 13 s without the reads ahead of step 3, of which 4 to 8 s
write the spenders in place, and under 1 s for the spenders with them
("Measured" below). A fold reads the recent files before it part by part,
so its memory does not grow with them.

**A join of base and recent** (`Follow.Join`). When the recent files of
ids and addresses hold 2 GiB together, the follower joins base and recent
into a new base, beside the calls (`joinBeside`). The new base is the base
that a first build whose settled part ends at the same block writes: the
same bytes, with the same tables of first keys. Only the names differ:
`txids-base-978132` and `addresses-base-978132`, with the height of the
last settled block, so that a new file never takes the name of a file
that a question holds open. In this order:

1. It asks the system for the room on the drive of the index: the bytes
   of the base and recent files and of their tables, which bound the new
   files, and 1 GiB more. Without that room it writes nothing, logs it,
   and the index goes on with its recent files; the next fold tries again.
   With it, it compares the base and recent files and their tables with
   their checksums: if one differs, the join stops there, with nothing
   written, and the program ends as after a damaged file of a fold. It
   compares the files by the descriptors that it reads, and the tables as
   the follower holds them in memory: a sound file put in the place of a
   damaged one that the follower holds open does not pass. Then it creates the two new files at their size at once, so that
   the room is taken before anything is written. Bitcoin Core stops when
   its drive has less than 50 MB, and the index is often on the drive of
   the node.
2. It writes the new file of ids by the buckets of step 5 of the first
   build: their count and their first ids depend on the count of
   transactions alone, and the table of first keys starts a block at each
   bucket. The records of a bucket in base and recent merge, and the place
   of a bucket in the new file is the sum of its places in the two files,
   so the buckets merge at once, one for each thread of the join
   (`joinThreads`, "The threads of a join" below).
3. It writes the new address file by parts of 64 MiB that start at
   blocks of the base or of the recent file. A part of the base and the
   recent records of the same keys join into one part: the base records
   that the recent file does not touch, nearly all of them, are copied
   without being decoded, and a record of both files becomes the record of
   a base (`Files.Address.Join`). Of that record, only the newest block of
   the base history is decoded, which the new transactions fill: the older
   blocks and the unspent outputs that the recent blocks did not spend are
   copied as bytes (`Files.Address.Record.Parts`). The parts join at once,
   one for each thread of the join, and take their turn to add their
   entries to the table and to learn their place in the file, as the
   buckets of step 4 do.
4. It takes the checksums of the new files, and replaces the manifest,
   which names the new base files and no recent file, in one rename.
5. The follower opens the new index, publishes it, and deletes the base
   and recent files before.

The 2 GiB are a setting of the follower (`joinAt`), not an option of the
program. Each fold writes the recent files again, so the folds cost more
each day that the recent files grow, and a join costs a write of the
whole base once. With a base of B bytes and recent files that grow by g
bytes a day, a join when they hold R bytes writes B every R/g days, and
the folds write R/2 a day on average: the sum of the two is smallest
when R is the square root of 2Bg. On mainnet, B is 67 GB and g 22 MB
("Measured"), so R is 1.7 GB. 2 GiB writes 3% more than that least, a
join about every 14 weeks. The best R grows as the square root of the
base, slowly.

The flat files, `blocks.dat`, `txs.dat`, `ids.dat`, `spenders.dat` and
`undo-groups.dat`, are not touched: they have no base and no recent part. The join reads the files
of the index that the questions read, through the same open index, and
holds it open as a question does. A question that took the layers before
the join keeps them, and the files before, until it ends.

No fold runs while a join writes: a fold writes new recent files, which
the join reads. The join runs in the thread of the folds, after a fold,
so a fold that falls due during a join waits for its end, and the tip
layer holds the new blocks meanwhile. A join took under 3 minutes on
mainnet on the 4 cores of a server ("Measured"), less than a block, before
it read its files for their checksums too. Rejected: a fold during the join, whose blocks the
next join would take. The recent files of that fold would then hold
blocks that the new base holds too, and each kind of record would need a
rule for the blocks that both name.

A join that stops leaves the manifest before, or the new one: nothing
that it writes before the manifest is named by the manifest before. The
next start deletes the files that the manifest does not name, which a
join that stopped left, or the files before the join. A join that fails
deletes what it wrote, and the index goes on with its recent files. A
test stops a join after each of its steps.

**A start.** The follower reads the manifest, undoes a fold that stopped,
walks the node's files, and makes the tip layer of the blocks above the
last settled block again: 100 to 243 blocks. The first start after a
build walks every file and computes the summary of each block, about
50 ms each: on mainnet 5 to 8.5 s with 99 blocks above the settled
ones, and 10 to 15 s with 243 ("Measured" below).

It writes the summary of each block that it computes into the folder
`follower` of the index (`Follow.Summaries`), as every later call does,
and its walk (above). A later start takes both. It walks only the files
that changed, and reads the summary of each block from its file, which
holds the summary with what it is made from: the hash of the block,
which names the chain below it and so the numbers of its transactions,
of its outputs and of the outputs that it spends; its place, which holds
the bytes that this hash names; and the places of the undo records that
fit it, in their order; and the count of undo entries of a group, as a
summary holds the groups of its block for the fold. The node writes its
undo files again only at a
`-reindex`, with the undo data of the blocks of its chain, which is the
same for the same block. A summary is read only for a block of the chain
whose key it holds, and whose first transaction, first output and work
follow those of the block below it. Any other block is summarised again,
and its file written again. The summaries are read only while the
mempool layer is empty, as at a start: a block that joins the chain
then takes its transactions out of the mempool, which needs the bytes
of the block. A restart then takes 0.8 to 1.6 s on mainnet, of which
about 0.6 s opens the index, and 1.2 to 1.8 s with 3 new blocks to
summarise.

A summary file holds 0.72 MB on average and 1.32 MB at most (blocks
978,085 to 978,184, with the whole id of each transaction, 32 bytes each),
so the folder holds 64 to 154 MB. A fold deletes the files of
the blocks that it settles, a call the files of the blocks that left the
chain, and a start the files of the blocks outside its tip layer, which a
stop may have left. Rejected: one file for all the summaries, which each
new block would write again whole, and a file that only grows, which a fold
would have to cut. A file for each block is written once, and deleted once.

Since each spend reads only the one file of ids that holds the block it
spends (see "A new block"), a start with 201 blocks above the settled ones
takes 11.7 s on 24 cores and 10.0 s on 4 cores, instead of 12.8 s and
13.1 s.

**A crash.** The manifest is the only commit point. Before the rename, the
old manifest names complete files, and the records added at the end of the
flat files are past the counts it holds, so they are ignored. A spender
written in place for a fold that did not complete has a number at or above
the count of settled transactions of that manifest, which is read as
"none", and the tip layer gives the true spender. This also holds for a
read that sees part of a write: the 4 bytes were `ffffffff`, and any mix of
them with the bytes of the new number is at least that number. The next
start, and a fold after a fold that failed, undo what the journal names:
the spenders go back to "none", the flat files are cut to the counts of the
manifest, and the recent files that the manifest does not name are
deleted. To write the same values again at the next fold is not enough:
that fold can take other blocks, after a reorganisation, and a spender that
it does not write would stay, and become a true spender once the count of
transactions passes it. A test stops a fold after each of its steps, and
checks that the next start gives the answers of an index built at once.

**A stop.** A signal stops the program anywhere, during a start too: the
start of the follower lets a stop end its walks and its folds, and
closes the index, since the next start repairs what a fold left.
Otherwise a stop waits for the end of the start, the threads of its
walks included: it took 16 s after the signal in a fold of a start, and
82 s in a walk on a machine at a load of 44. With it, a stop 5 s into a
start ended the program in 0.08 s. On mainnet:

- A start stopped 3 s into its fold: the next start repaired the index,
  folded and served at 978,217, and `txs.dat`, `spenders.dat` and
  `blocks.dat` were the same bytes as those of the index built at
  978,084.
- A program that served, stopped 3 s into a fold, ended 0.16 s after the
  signal. A request during that fold got its answer in 2 ms, from the
  layers before it. The next start repaired the index and served in 36 s,
  with answers to 4,179 questions, with the tip layer, that were those of
  a follower of another index at the same block.

**A reorganisation deeper than the tip layer** (more than 100 blocks) has
never happened on Bitcoin. The program then stops, and says that the
index must be built again: the user deletes its files, not the folder
`node` beside them, and the next start builds everything again. On a test
network, where it does happen, a build takes seconds to minutes.

## Measured

`bench/Follow.hs` measured the follower on mainnet, built for release, on
the machine of "The cost of each question" (24 cores, or the scope of 4
cores and 8 GB), while the user's node ran and took about one core. Index
A is the first build at height 978,084, index B the first build at
977,940, 144 blocks lower, and index C the first build at 977,076, 1,008
blocks lower. Each follower went to block 978,184, so B folds once and C
folds 7 times, and both then settle 978,084, as A does.

| Measure | 24 cores | 4 cores, 8 GB |
|---|---|---|
| Open the index | 0.6 to 1.0 s | 0.7 to 0.9 s |
| Walk all the node's files once, alone | 4 s from the cache, 16 to 19 s | 10 to 14 s |
| First start of A: 99 blocks above the settled ones | 8.1 s | 19.0 s |
| First start of B: 243 blocks above the settled ones | 28.6 s | 25.9 s |
| A call with one new block | 0.18 s | 0.16 s |
| A call with no new block | 0.04 s | 0.02 s |
| The call with the new block of B that folds 144 blocks | 13.3 s | 10.4 s |
| That fold: the journal, then the end of the flat files | 1.1 s, 0.9 s | 0.8 s, 0.4 s |
| The spenders of the older outputs, in place | 8.1 s | 7.0 s |
| The recent file of ids, then the recent address file | 0.2 s, 2.2 s | 0.1 s, 1.6 s |
| Live data of the open index alone | 498 MB | 498 MB |
| Live data that the tip layer and the walk add: 100 blocks | 62 to 68 MB | 62 to 68 MB |
| The same with 243 blocks | 160 MB | 160 MB |
| Largest resident memory of the program | 2.1 GB | 2.0 to 2.4 GB |

The start of A on 24 cores walked the node's files from the cache: the
start is mostly that walk. The largest resident memory comes from the
walk, which reads the start of every record of the node's files: its live
data stays under 1.05 GB. The starts of the first rows walk every file,
and drift from one round of runs to the next, as the drive does.

**The file of undo groups in a fold** (2026-12-02, 4 cores and 8 GB, a
start at 978,285 with `--keep 57` that folds the 144 blocks 978,085 to
978,228, with the pages dropped first) changed nothing that shows: the
fold took 2.9 s with and without the groups, the end of the flat files
0.22 s, the start 17.3 s. The open index holds 502.2 MB of live data
instead of 498.2 MB, and the largest resident memory stays 2.3 GB.

**The start remembered** ("A start" above) was measured on 2026-12-02,
with the node stopped, on a copy of index A, with 99 blocks above the
settled ones and with 243. Before each cold run, the node's files and the
folder `follower` were dropped from the cache. The first start of the new
program, with no folder `follower`, takes as long as the program before;
its restart, with the folder of the start before, takes:

| Restart | 24 cores | 4 cores, 8 GB |
|---|---|---|
| 99 blocks, warm | 1.04 s | 0.83 s |
| 99 blocks, cold | 1.10 s | 0.88 s |
| 243 blocks, warm | 1.34 s | 1.09 s |
| 243 blocks, cold | 1.49 s | 1.24 s |

The program before, and the first start, took 5.1 to 6.1 s warm and 7.8
to 8.2 s cold with 99 blocks, and 10.2 to 12.7 s warm and 13.2 to 14.7 s
cold with 243. The largest resident memory of a restart is 0.82 to 1.14
GB, a third to a half less than the 1.5 to 2.0 GB of a start that walks
every file. On 4 cores the restart is faster than on 24: a collection of
the runtime stops every core.

Each part alone, by deleting the files of the other part before the
start (243 blocks, 24 cores, warm): the walk remembered alone, which
summarises every block, takes 10.9 s; the summaries alone, which walk
every file, 2.6 s; both together 1.3 s. A restart after the node wrote 3
new blocks takes 1.2 to 1.8 s. A restart after the node wrote new files,
the last files of each kind dropped from the remembered walk, takes 1.4 s
with 2 files of each kind walked again (a day of blocks), 1.4 s with 13 (a
week) and 1.5 s with 160 (about three months, 13,166 blocks), on 24 cores,
warm. So the walk is written at a start only: a restart after three
months of service walks 0.1 s more. The answers of a restart at 978,327,
which read every summary and walked no file, were those of a start of
another copy of the index with no folder `follower`, to all 4,295
questions of `follow --compare`, with the tip layer and on the settled
files alone. On mainnet `walk` holds 0.7 MB, and a summary 0.63 MB on
average and 1.07 MB at most: 154 MB for the folder with 243 blocks.

**The growth of the recent files.** Index D, the first build at 968,148,
9,936 blocks lower than A, folded 69 times at its start to settle 978,084:
69 days of blocks, on 24 cores. Its recent files grew by 22.3 MB a day on
average: the ids by 7.7 MB, and the addresses by 20 MB a day at first and
14 MB at the end, as addresses come back. Their writing takes about 17 ms
for each MB of either file, record by record:

| Fold, settled height | Recent ids | Recent addresses | Their writing |
|---|---|---|---|
| 1, 968,292 | 7.6 MB | 29.9 MB | 2.5 s |
| 20, 971,028 | 162.2 MB | 331.4 MB | 9.8 s |
| 40, 973,908 | 324.4 MB | 601.7 MB | 15.8 s |
| 69, 978,084 | 531.5 MB | 1,010.0 MB | 26.5 s |

A fold now writes them part by part, and decodes only the address records
that it changes (step 4 of "A fold" above). On copies of index D, the fold
of 144 blocks after its 69 folds was timed with each way in turn, A B B A,
on 2026-12-01, with the pages of the index dropped before each run:

| Measure | Record by record | Part by part |
|---|---|---|
| 24 cores: the recent file of ids | 9.8 and 10.2 s | 1.0 and 1.0 s |
| 24 cores: the recent address file | 11.1 and 12.2 s | 4.9 and 5.2 s |
| 24 cores: bytes allocated by the run | 182 GB | 118 GB |
| 24 cores: the collector, of the time of the run | 11.5 and 12.3 s | 5.5 and 5.8 s |
| 4 cores and 8 GB: the recent file of ids | 4.3 and 3.6 s | 1.0 and 0.9 s |
| 4 cores and 8 GB: the recent address file | 7.0 and 7.2 s | 3.9 and 4.1 s |
| 4 cores and 8 GB: largest resident memory | 3.6 GB | 2.5 GB |

Both ways wrote the same records (`cmp`). The tables of first keys
differ: a block of the table now starts at each part of 64 MiB, as one
starts at each bucket in the base files. The fold changed 757,000 of the
24.9 million records of the recent address file, and decodes and writes
each of these whole: most of the time of that file goes there.

At the rate of index D, the recent files reach the 2 GiB of a join after
about 14 weeks. Part by part, at about 4 ms for each MB on 24 cores,
their writing then takes about 8 s. The join empties them. Without the
join they would hold about 5 GB after 8 months, and take about 20 s to
write at each fold.

**The reads ahead of the spenders in place** (2026-12-01, copies of index
D, the same fold of 144 blocks, which writes 498,521 spenders in place, in
turn A B B A, the pages of the index dropped before each run):

| Measure | Each write reads its page | Pages read ahead |
|---|---|---|
| 24 cores: the spenders in place | 7.3 and 8.2 s | 0.9 and 0.9 s |
| 24 cores: the whole run of `follow` | 31.9 and 31.6 s | 24.0 and 24.3 s |
| 4 cores and 8 GB: the spenders in place | 4.6 and 4.6 s | 0.8 and 0.8 s |
| 4 cores and 8 GB: the whole run of `follow` | 25.9 and 26.1 s | 22.4 and 22.2 s |

Both ways wrote the same bytes into the flat files, the recent files and
the manifest (`cmp`). Each write waited for the drive in turn: 24 threads
did not write faster than 4.

**A join of base and recent.** `bench/Follow.hs --join` joined copies of
index A after 4 folds of 12 blocks had taken it to 978,132: 14.8 MB of
recent files beside 66.7 GB of base files. Each copy then held the same
bytes as the first build at 978,132, file by file (`cmp`), and the same
manifest but for the names of the base files. `bench/check/totals_check.c`
found the totals of the node at 978,132 in one of them. The pages of the
index were dropped from the cache of the system before each run:

| Measure | 24 cores | 4 cores, 8 GB |
|---|---|---|
| The room asked and reserved | 0.05 s | 0.03 s |
| The file of ids and its table | 9.6 s | 14.8 s |
| The address file and its table | 50.0 s | 55.9 s |
| The manifest | 0.02 s | 0.02 s |
| The new index published, the files before deleted | 0.6 s | 0.6 s |
| The whole join | 60.9 s | 71.6 s |
| Largest resident memory during the join | 3.0 GB | 2.6 GB |
| Resident memory before the join | 2.1 GB | 2.0 GB |
| Room on the drive above the start, at most | 66.97 GB | 66.97 GB |

The join reads and writes 67 GB in a minute: the drive bounds it more
than the processors, and 4 cores take 18% longer. The most room is the
new files, 66.96 GB with their tables; the check before the join asks
68.0 GB, with the margin of 1 GiB.

`bench/Answers.hs --follow --join` asked the questions of the sync of a
wallet of 5,000 addresses, 500 of them paid, before a join on 24 cores,
9 times during it, and after it. The answers kept their speed:

| By 100 addresses | Before | During the join | After |
|---|---|---|---|
| Balances | 39 ms | 23 to 64 ms | 28 ms |
| The newest 100 transactions of each paid address | 33 ms | 16 to 49 ms | 17 ms |
| Those transactions whole, by 100 | 119 ms | 85 to 230 ms | 94 ms |
| Unspent outputs | 38 ms | 27 to 69 ms | 27 ms |

Copies of index D after its 69 folds joined 1.54 GB of recent files into a
base of 65.6 GB, and held the same bytes as index A (`cmp`). The records
that both files hold are joined, which makes this join longer. A join
decodes only the newest block of the base history of such a record, and
copies the older blocks and the unspent outputs as bytes
(`Files.Address.Record.Parts`). Decoding each record whole and writing it
again number by number was rejected. On 2026-12-01 the two were timed in
turn, A B B A, with the pages of the index dropped before each run (on 24
cores the join has 4 threads; inside 4 cores and 8 GB it has 1):

| Measure | Records decoded whole | Bytes copied |
|---|---|---|
| 24 cores: the whole join | 100.5 and 115.0 s | 72.9 and 70.0 s |
| 24 cores: bytes allocated | 730 GB | 278 GB |
| 24 cores: the collector, of the time of the run | 32 s | 10 s |
| 4 cores and 8 GB: the whole join | 199 and 198 s | 156 and 164 s |
| 4 cores and 8 GB: the whole wallet during the join, median | 0.49 and 0.48 s | 0.45 and 0.41 s |
| 4 cores and 8 GB: the whole wallet during the join, most | 0.67 and 0.62 s | 0.54 and 0.53 s |

Each collection of the runtime stops all the cores of the program, and
decoding allocated a value of the heap for each number of a record: each
byte of these records cost about 500 bytes of the heap. What the join
still allocates is mostly the buffers of the bytes that it reads and
writes. With 1 thread, the join reads a part, joins it, then writes it:
it does not read the next part while it joins one. Since the fold puts its
changes into the recent address file with the same walk of a part
(`Sediment.Run.editPart`), a join allocates 284 GB, for the same time. The
most room on the drive for this join was 67.39 GB on 24 cores: the address
file is created at the size of base and recent, 0.42 GB more than it ends
with, and the check asked 68.5 GB.

From the joins of index A and of index D on 24 cores, a join takes about
61 s and 7 s more for each GB of recent files: about 76 s at the 2 GiB
of a join, and about 100 s after 8 months without one, with about 5 GB of
recent files. The two were measured on two days, and a drive that works
for a long time slows down: this is an estimate.

**The threads of a join** (`Follow.Join.joinThreads`). A join with 4
threads took the 4 cores from the questions. On 2026-12-01, inside 4
cores and 8 GB, copies of an index made as index D was (a first build to
968,148, then 9 folds of 1,104 blocks to 978,084: 1.54 GB of recent
files) joined while the same wallet asked its questions again and again,
with the pages of the index dropped first. These joins decoded the
records of both files whole:

| Threads of the join | The whole join | The whole wallet during the join: median | The whole wallet during the join: most |
|---|---|---|---|
| 4 | 104 and 126 s | 1.05 and 1.07 s | 1.7 and 2.4 s |
| 2 | 143 and 163 s | 0.54 and 0.55 s | 0.82 and 2.0 s |
| 1 | 213 and 213 s | 0.46 and 0.46 s | 0.61 and 0.67 s |

The wallet took 0.40 to 0.46 s before the join, and 0.33 s after it. A
join comes once in about 3 months, and questions come all day: so a join
takes one thread for each 4 cores of the program, at least 1 and at most
4. Since the join copies bytes, 1 thread takes 156 and 164 s in place of
213. On the 4 cores of a server by default, the join takes 1 thread and
under 3 minutes, and the questions stay within 0.15 s of their time
before the join.

What a join of 1 thread waits for was measured on 2026-12-02, inside 4
cores and 8 GB, with the pages of the index dropped first: the join took
139.5 s. The collector took 8.5 s of the 157 s of the run (`+RTS -s`), and
the program used 0.76 of one core on average: the join waits for the
drive, not for the collector. Buffers reused, in place of those that each
part allocates, could save at most those 8.5 s, so they were not written.
A join that reads the next part while it joins one would be faster, but it
would take more of the drive and of the cores from the questions, for a
run that comes once in about 3 months.
